import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/bridge/generated/api.dart' as api;
import '../../core/bridge/generated/api/auth.dart' as auth;
import '../../core/bridge/generated/api/content.dart' as content;
import '../../core/bridge/generated/api/offline.dart' as offline;
import '../../core/state/backend_controller.dart';

// Rust owns the actual downloads. Remember only their IDs so another opening
// of the same track's dialog can attach to the active job.
typedef _JobKey = (api.Session, String, String);

class _Job {
  _Job(this.id);
  final String id;
  Future<offline.Download>? starting;
  bool cancelRequested = false;
}

final _activeJobs = Expando<Map<_JobKey, _Job>>();

Future<void> showTrackOffline(
  BuildContext context,
  BackendController backend,
  api.Track track,
) async {
  final session = backend.session;
  if (session == null || backend.switchingProfile) return;
  final jobs = _activeJobs[backend] ??= {};
  jobs.removeWhere((key, _) => key.$1 != session);
  Widget panel() => _TrackOfflinePanel(
    backend: backend,
    session: session,
    track: track,
    jobs: jobs,
  );
  if (MediaQuery.sizeOf(context).width < 700) {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => SafeArea(top: false, child: panel()),
    );
  } else {
    await showDialog<void>(
      context: context,
      builder: (_) => Dialog(child: SizedBox(width: 440, child: panel())),
    );
  }
}

class _TrackOfflinePanel extends StatefulWidget {
  const _TrackOfflinePanel({
    required this.backend,
    required this.session,
    required this.track,
    required this.jobs,
  });

  final BackendController backend;
  final api.Session session;
  final api.Track track;
  final Map<_JobKey, _Job> jobs;

  @override
  State<_TrackOfflinePanel> createState() => _TrackOfflinePanelState();
}

class _TrackOfflinePanelState extends State<_TrackOfflinePanel>
    with WidgetsBindingObserver {
  String? _source;
  offline.Download? _status;
  Object? _error;
  String? _notice;
  bool _busy = true;
  bool _sessionChanged = false;
  int _version = 0;
  Timer? _poll;
  bool _appVisible = true;
  bool _routeVisible = true;
  bool _pollInFlight = false;
  bool _refreshOnVisible = false;

  bool get _valid =>
      mounted && !_sessionChanged && widget.backend.session == widget.session;
  bool get _visible => _appVisible && _routeVisible;
  _JobKey get _key => (widget.session, widget.track.id, _source!);
  _Job? get _displayedJob {
    if (_source == null) return null;
    final job = widget.jobs[_key];
    return job?.id == _status?.id ? job : null;
  }

  bool get _cancelRequested => _displayedJob?.cancelRequested ?? false;
  static bool _isActive(offline.Availability? state) =>
      state == offline.Availability.queued ||
      state == offline.Availability.downloading ||
      state == offline.Availability.paused;
  bool get _active => _isActive(_status?.state);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _appVisible = _isAppVisible(WidgetsBinding.instance.lifecycleState);
    widget.backend.addListener(_sessionChangedListener);
    unawaited(_load());
  }

  static bool _isAppVisible(AppLifecycleState? state) =>
      state == null ||
      state == AppLifecycleState.resumed ||
      state == AppLifecycleState.inactive;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final wasVisible = _visible;
    _routeVisible =
        TickerMode.valuesOf(context).enabled &&
        (ModalRoute.isCurrentOf(context) ?? true);
    _visibilityChanged(wasVisible);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final wasVisible = _visible;
    _appVisible = _isAppVisible(state);
    _visibilityChanged(wasVisible);
  }

  void _visibilityChanged(bool wasVisible) {
    if (wasVisible == _visible) return;
    if (!_visible) {
      _poll?.cancel();
      _poll = null;
      return;
    }
    // Rust continues downloads while the UI is hidden. Read the latest state
    // once on return, after any already dispatched status read or command.
    _refreshOnVisible = true;
    _schedulePoll();
  }

  void _sessionChangedListener() {
    if (_sessionChanged || widget.backend.session == widget.session) {
      return;
    }
    _poll?.cancel();
    _version++;
    setState(() => _sessionChanged = true);
  }

  @override
  void dispose() {
    _poll?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    widget.backend.removeListener(_sessionChangedListener);
    super.dispose();
  }

  // Separate operations from BackendController.operate: downloads must not
  // hold its busy flag and prevent transport controls from working.
  Future<T> _operation<T>(
    Future<T> Function(auth.Operation) call, {
    bool mutation = false,
  }) async {
    bool allowed() => _valid && (!mutation || !widget.backend.switchingProfile);
    if (!allowed()) throw StateError('Профиль изменился');
    final op = await auth.Operation.newInstance();
    try {
      if (!allowed()) throw StateError('Профиль изменился');
      return await call(op);
    } finally {
      await op.cancel();
    }
  }

  Future<void> _load() async {
    _poll?.cancel();
    final version = ++_version;
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
      _status = null;
      _source = null;
    });
    try {
      final detail = await content.track(
        sessionId: widget.session.sessionId,
        trackId: widget.track.id,
      );
      if (!_valid || version != _version) return;
      _source = _preferredSource(detail);
      if (_source != null) await _readStatus(version);
    } catch (error) {
      if (_valid && version == _version) setState(() => _error = error);
    } finally {
      if (_valid && version == _version) {
        setState(() => _busy = false);
        _schedulePoll();
      }
    }
  }

  String? _preferredSource(content.TrackDetail? detail) {
    final preferred = detail?.preferredSourceId;
    final sources = detail?.sources ?? const <content.Source>[];
    return sources.any((source) => source.id == preferred)
        ? preferred
        : sources.firstOrNull?.id;
  }

  Future<bool> _verifySource(_JobKey key, int version) async {
    final detail = await content.track(
      sessionId: key.$1.sessionId,
      trackId: key.$2,
    );
    if (!_valid || version != _version) return false;
    final source = _preferredSource(detail);
    if (source == key.$3) return true;
    // The action was offered for a different source. Refresh the panel and
    // let the user decide what to do with the replacement source.
    setState(() {
      _source = source;
      _status = null;
      _notice = 'Источник аудио изменился. Проверьте новое состояние.';
    });
    if (source != null) await _readStatus(version);
    return false;
  }

  Future<offline.Download> _statusFor(String id, _JobKey key) => _operation(
    (op) => offline.status(
      sessionId: key.$1.sessionId,
      downloadId: id,
      trackId: key.$2,
      sourceId: key.$3,
      operation: op,
    ),
  );

  Future<void> _readStatus(int version) async {
    final key = _key;
    final job = widget.jobs[key];
    if (job?.starting case final Future<offline.Download> pending) {
      try {
        await pending;
      } catch (_) {
        // A failed start can still have a terminal record in Rust.
      }
    }
    if (!_valid || version != _version) return;
    var status = await _statusFor(job?.id ?? await api.newOperationId(), key);
    if (!_valid || version != _version) return;
    if (job != null && !_isActive(status.state)) {
      // A terminal receipt can hide a new active job for the same source.
      // A fresh ID also reads the actual cache pin/eviction state.
      final live = await _statusFor(await api.newOperationId(), key);
      if (status.state == offline.Availability.fullyCached ||
          _isActive(live.state) ||
          live.state == offline.Availability.fullyCached) {
        status = live;
      }
    }
    if (!_valid || version != _version) return;
    final current = widget.jobs[key];
    if (current != null &&
        !identical(current, job) &&
        current.id != status.id) {
      // Another panel registered a newer job while this read was pending.
      return;
    }
    if (_isActive(status.state)) {
      if (current?.id != status.id) widget.jobs[key] = _Job(status.id);
    } else if (identical(current, job)) {
      widget.jobs.remove(key);
    }
    setState(() {
      _status = status;
      _error = null;
    });
  }

  void _schedulePoll() {
    _poll?.cancel();
    _poll = null;
    if (!_valid || !_visible || _busy || _pollInFlight || _status == null)
      return;
    // Keep a failed manual action visible until the user retries or refreshes.
    if (!_active && _error != null) {
      _refreshOnVisible = false;
      return;
    }
    // Download events are not forwarded through FRB. Poll uncached sources
    // less often to discover automatic downloads started while the panel is
    // open. Do not repeatedly hash/touch a complete cached file.
    if (!_refreshOnVisible &&
        !_active &&
        _status!.state != offline.Availability.remoteOnly &&
        _status!.state != offline.Availability.partiallyCached)
      return;
    final delay = _refreshOnVisible
        ? Duration.zero
        : Duration(milliseconds: _active ? 500 : 2000);
    _poll = Timer(delay, () async {
      _poll = null;
      if (!_valid || !_visible || _busy || _pollInFlight) return;
      _refreshOnVisible = false;
      _pollInFlight = true;
      final version = _version;
      try {
        await _readStatus(version);
      } catch (error) {
        if (_valid && version == _version) setState(() => _error = error);
      } finally {
        _pollInFlight = false;
        // A user command may have superseded this read. Re-arm against the
        // current version once it finishes, rather than losing polling.
        if (_valid) _schedulePoll();
      }
    });
  }

  Future<void> _run(Future<void> Function(_JobKey, int) command) async {
    if (!_valid || widget.backend.switchingProfile || _busy || _source == null)
      return;
    _poll?.cancel();
    final version = ++_version;
    final key = _key;
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      await command(key, version);
    } catch (error) {
      if (_valid && version == _version) setState(() => _error = error);
    } finally {
      if (_valid && version == _version) {
        setState(() => _busy = false);
        _schedulePoll();
      }
    }
  }

  Future<void> _download() => _run((key, version) async {
    if (!await _verifySource(key, version)) return;
    // The displayed state may predate automatic caching or another panel.
    await _readStatus(version);
    if (!_valid || version != _version || _active) return;
    if (_status?.state == offline.Availability.fullyCached) {
      if (!_status!.pinned) await _setPin(key, version, true);
      return;
    }
    if (_status?.state == offline.Availability.unavailable ||
        _status?.state == offline.Availability.failedPermanent)
      return;
    final id = await api.newOperationId();
    if (!_valid || version != _version) return;
    if (widget.jobs.containsKey(key)) {
      await _readStatus(version);
      return;
    }
    final job = _Job(id);
    widget.jobs[key] = job;
    final pending = _operation(
      (op) => offline.download(
        sessionId: key.$1.sessionId,
        downloadId: id,
        trackId: key.$2,
        sourceId: key.$3,
        pinned: true,
        operation: op,
      ),
      mutation: true,
    );
    job.starting = pending;
    try {
      final status = await pending;
      if (_valid && version == _version) {
        setState(() => _status = status);
      }
    } catch (error) {
      job.starting = null;
      // Rust may already have registered the job before an error reached
      // Flutter. Reconcile it before allowing a second download.
      if (_valid && version == _version) {
        await _readStatus(version);
        if (!_active) rethrow;
      }
      return;
    } finally {
      job.starting = null;
    }
    await _readStatus(version);
  });

  Future<void> _resume() => _run((key, version) async {
    if (!await _verifySource(key, version)) return;
    await _readStatus(version);
    if (!_valid ||
        version != _version ||
        _status?.state != offline.Availability.paused)
      return;
    final paused = _status!;
    final resumed = await _operation(
      (op) => offline.resume(
        sessionId: key.$1.sessionId,
        downloadId: paused.id,
        operation: op,
      ),
      mutation: true,
    );
    if (_valid && version == _version) {
      widget.jobs[key] = _Job(resumed.id);
      setState(() => _status = resumed);
      await _readStatus(version);
    }
  });

  Future<void> _pin(bool pinned) => _run((key, version) async {
    if (!await _verifySource(key, version)) return;
    await _setPin(key, version, pinned);
  });

  Future<void> _setPin(_JobKey key, int version, bool pinned) async {
    try {
      await _operation(
        (op) => offline.pin(
          sessionId: key.$1.sessionId,
          trackId: key.$2,
          sourceId: key.$3,
          pinned: pinned,
          operation: op,
        ),
        mutation: true,
      );
    } catch (_) {
      // An unpinned file could have been evicted while this dialog was open.
      // Reconcile availability so the next action is a download, not a pin.
      if (_valid && version == _version) {
        try {
          await _readStatus(version);
        } catch (_) {
          // Keep the original mutation error.
        }
      }
      rethrow;
    }
    await _readStatus(version);
  }

  Future<void> _cancel() => _run((key, version) async {
    final job = widget.jobs[key];
    if (job == null || job.id != _status?.id || job.cancelRequested) return;
    setState(() => job.cancelRequested = true);
    try {
      await _operation(
        (op) => offline.cancel(
          sessionId: key.$1.sessionId,
          downloadId: job.id,
          operation: op,
        ),
        mutation: true,
      );
    } catch (_) {
      job.cancelRequested = false;
      if (_valid && version == _version) {
        // Completion can win the race with cancellation. Read the actual
        // result instead of claiming the download was cancelled.
        await _readStatus(version);
        if (_active) rethrow;
      }
      return;
    }
    // A status read failure after an accepted cancel must not re-enable it.
    await _readStatus(version);
  });

  String _description(offline.Download status) => switch (status.state) {
    offline.Availability.unavailable => 'Источник недоступен',
    offline.Availability.remoteOnly => 'Не скачано',
    offline.Availability.queued =>
      _cancelRequested ? 'Отмена загрузки…' : 'В очереди на загрузку',
    offline.Availability.downloading =>
      _cancelRequested ? 'Отмена загрузки…' : 'Загрузка…',
    offline.Availability.paused => 'Загрузка приостановлена',
    offline.Availability.partiallyCached => 'Скачано частично',
    offline.Availability.fullyCached =>
      status.pinned
          ? 'Сохранено для офлайн-доступа'
          : 'В кэше, может быть удалено автоматически',
    offline.Availability.failedRetryable => 'Не удалось скачать',
    offline.Availability.failedPermanent => 'Источник не удалось скачать',
    offline.Availability.cancelled => 'Загрузка отменена',
  };

  String _bytes(BigInt value) {
    final bytes = value.toDouble();
    return bytes >= 1048576
        ? '${(bytes / 1048576).toStringAsFixed(1)} МБ'
        : '${(bytes / 1024).toStringAsFixed(1)} КБ';
  }

  @override
  Widget build(BuildContext context) {
    final status = _status;
    final total = status?.totalBytes;
    final progress = total != null && total > BigInt.zero
        ? (status!.bytesDownloaded.toDouble() / total.toDouble()).clamp(
            0.0,
            1.0,
          )
        : null;
    final showTransfer =
        status?.state == offline.Availability.downloading ||
        status?.state == offline.Availability.paused ||
        status?.state == offline.Availability.partiallyCached;
    final showTransferBar =
        status?.state == offline.Availability.downloading ||
        (showTransfer && progress != null);
    final actionDisabled = _busy || widget.backend.switchingProfile;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(24, 12, 24, 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Офлайн-доступ', style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 8),
          Text(
            widget.track.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 16),
          if (_sessionChanged)
            const Text('Активный профиль изменился. Откройте трек заново.')
          else ...[
            if (_busy && status == null) const LinearProgressIndicator(),
            if (status != null) ...[
              Text(_description(status)),
              if (showTransfer) ...[
                const SizedBox(height: 12),
                if (showTransferBar) LinearProgressIndicator(value: progress),
                const SizedBox(height: 8),
                Text(
                  '${_bytes(status.bytesDownloaded)}${total == null ? '' : ' / ${_bytes(total)}'}',
                ),
              ],
              const SizedBox(height: 16),
              if (_active) ...[
                if (status.state == offline.Availability.paused)
                  FilledButton.icon(
                    onPressed: actionDisabled ? null : _resume,
                    icon: const Icon(Icons.play_arrow),
                    label: const Text('Продолжить загрузку'),
                  ),
                TextButton.icon(
                  onPressed:
                      actionDisabled ||
                          _cancelRequested ||
                          _displayedJob == null
                      ? null
                      : _cancel,
                  icon: const Icon(Icons.close),
                  label: const Text('Отменить загрузку'),
                ),
                Text(
                  _cancelRequested
                      ? 'Можно закрыть окно: отмена продолжится в фоне.'
                      : status.state == offline.Availability.paused
                      ? 'Загрузка останется приостановленной после закрытия окна и перезапуска.'
                      : 'Можно закрыть окно: загрузка продолжится в фоне.',
                ),
                if (!status.pinned && !_cancelRequested)
                  const Text(
                    'Файл загружается в обычный кэш. После загрузки его можно сохранить для офлайн-доступа.',
                  ),
              ] else if (status.state == offline.Availability.fullyCached) ...[
                FilledButton.icon(
                  onPressed: actionDisabled ? null : () => _pin(!status.pinned),
                  icon: Icon(
                    status.pinned
                        ? Icons.download_done
                        : Icons.push_pin_outlined,
                  ),
                  label: Text(
                    status.pinned
                        ? 'Убрать из офлайн-доступа'
                        : 'Сохранить для офлайн-доступа',
                  ),
                ),
                if (status.pinned)
                  const Text(
                    'После снятия закрепления файл останется в кэше до очистки.',
                  ),
              ] else if (status.state != offline.Availability.unavailable &&
                  status.state != offline.Availability.failedPermanent)
                FilledButton.icon(
                  onPressed: actionDisabled ? null : _download,
                  icon: const Icon(Icons.download),
                  label: Text(
                    status.state == offline.Availability.remoteOnly
                        ? 'Скачать'
                        : 'Продолжить загрузку',
                  ),
                ),
            ] else if (!_busy && _error == null)
              const Text('Для этой композиции нет доступного источника аудио.'),
            if (_notice != null) ...[const SizedBox(height: 8), Text(_notice!)],
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text('Не удалось обновить офлайн-доступ: $_error'),
            ],
            if (_error != null ||
                (!_busy &&
                    (status == null ||
                        status.state == offline.Availability.unavailable ||
                        status.state == offline.Availability.failedPermanent)))
              TextButton(
                onPressed: actionDisabled ? null : _load,
                child: const Text('Обновить состояние'),
              ),
            if (_busy && status != null && !showTransferBar)
              const LinearProgressIndicator(),
          ],
          const SizedBox(height: 12),
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Закрыть'),
          ),
        ],
      ),
    );
  }
}
