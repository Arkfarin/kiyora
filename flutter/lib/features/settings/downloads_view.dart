import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/bridge/generated/api.dart' as api;
import '../../core/bridge/generated/api/auth.dart' as auth;
import '../../core/bridge/generated/api/offline.dart' as offline;
import '../../core/notifications/user_error.dart';
import '../../core/state/backend_controller.dart';

class DownloadsView extends StatefulWidget {
  const DownloadsView({super.key, required this.backend});

  final BackendController backend;

  @override
  State<DownloadsView> createState() => _DownloadsViewState();
}

class _DownloadsViewState extends State<DownloadsView>
    with WidgetsBindingObserver {
  late final api.Session? _session = widget.backend.session;
  late final BackendController _backend = widget.backend;
  offline.DownloadList? _snapshot;
  Object? _readError;
  final _cancelErrors = <String, Object>{};
  final _cancelling = <String>{};
  final _cancelInFlight = <String>{};
  final _changing = <String>{};
  final _changeErrors = <String, Object>{};
  bool _loading = false;
  bool _invalid = false;
  bool _foreground = true;
  Timer? _timer;
  int _revision = 0;

  bool get _valid =>
      mounted &&
      !_invalid &&
      _session != null &&
      identical(widget.backend, _backend) &&
      widget.backend.session == _session;

  static bool _active(offline.Download d) =>
      d.state == offline.Availability.queued ||
      d.state == offline.Availability.downloading ||
      d.state == offline.Availability.paused;

  static bool _canPause(offline.Download d) =>
      d.pinned &&
      (d.state == offline.Availability.queued ||
          d.state == offline.Availability.downloading);

  static bool _canResume(offline.Download d) =>
      d.pinned &&
      (d.state == offline.Availability.paused ||
          d.state == offline.Availability.failedRetryable);

  @override
  void initState() {
    super.initState();
    // Capture the profile before any asynchronous bridge call.
    final session = _session;
    _backend.addListener(_profileChanged);
    WidgetsBinding.instance.addObserver(this);
    if (session != null) unawaited(_refresh());
  }

  void _profileChanged() {
    if (_invalid ||
        (identical(widget.backend, _backend) && _backend.session == _session))
      return;
    _timer?.cancel();
    _revision++;
    setState(() {
      _invalid = true;
      _snapshot = null;
      _readError = null;
      _cancelErrors.clear();
      _cancelling.clear();
      _cancelInFlight.clear();
      _changing.clear();
      _changeErrors.clear();
    });
  }

  @override
  void didUpdateWidget(covariant DownloadsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.backend, _backend)) _profileChanged();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (_foreground) {
      unawaited(_refresh());
    } else {
      _timer?.cancel();
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _revision++;
    WidgetsBinding.instance.removeObserver(this);
    _backend.removeListener(_profileChanged);
    super.dispose();
  }

  void _schedule() {
    _timer?.cancel();
    if (!_valid || !_foreground) return;
    _timer = Timer(const Duration(seconds: 2), () {
      if (!_valid || !_foreground) return;
      if (ModalRoute.of(context)?.isCurrent == false) {
        _schedule();
      } else {
        unawaited(_refresh());
      }
    });
  }

  Future<void> _refresh() async {
    if (!_valid || _loading || !_foreground) return;
    _timer?.cancel();
    final revision = ++_revision;
    setState(() => _loading = true);
    try {
      final result = await offline.downloads(sessionId: _session!.sessionId);
      if (!_valid || revision != _revision) return;
      final active = result.rows
          .where((r) => _active(r.download))
          .map((r) => r.download.id)
          .toSet();
      setState(() {
        _snapshot = result;
        _readError = null;
        _cancelling.removeWhere(
          (id) => !active.contains(id) && !_cancelInFlight.contains(id),
        );
        _cancelErrors.removeWhere((id, _) => !active.contains(id));
      });
    } catch (error) {
      if (_valid && revision == _revision) setState(() => _readError = error);
    } finally {
      if (_valid && revision == _revision) {
        setState(() => _loading = false);
        _schedule();
      }
    }
  }

  Future<void> _cancel(offline.Download download) async {
    final id = download.id;
    if (!_valid ||
        widget.backend.switchingProfile ||
        !_active(download) ||
        _cancelling.contains(id) ||
        _changing.contains(id))
      return;
    setState(() {
      _cancelling.add(id);
      _cancelInFlight.add(id);
      _cancelErrors.remove(id);
    });
    var accepted = false;
    try {
      final operation = await auth.Operation.newInstance();
      try {
        if (!_valid || widget.backend.switchingProfile) return;
        await offline.cancel(
          sessionId: _session!.sessionId,
          downloadId: id,
          operation: operation,
        );
        accepted = true;
      } finally {
        await operation.cancel();
      }
    } catch (error) {
      if (_valid)
        setState(() {
          _cancelling.remove(id);
          _cancelErrors[id] = error;
        });
    } finally {
      if (_valid) {
        setState(() {
          _cancelInFlight.remove(id);
          if (!accepted) _cancelling.remove(id);
        });
        await _refresh();
      }
    }
  }

  Future<void> _change(offline.Download download, {required bool pause}) async {
    final id = download.id;
    if (!_valid ||
        widget.backend.switchingProfile ||
        _cancelling.contains(id) ||
        _changing.contains(id) ||
        (pause ? !_canPause(download) : !_canResume(download))) {
      return;
    }
    setState(() {
      _changing.add(id);
      _changeErrors.remove(id);
    });
    try {
      final operation = await auth.Operation.newInstance();
      try {
        if (!_valid || widget.backend.switchingProfile) return;
        final updated = pause
            ? await offline.pause(
                sessionId: _session!.sessionId,
                downloadId: id,
                operation: operation,
              )
            : await offline.resume(
                sessionId: _session!.sessionId,
                downloadId: id,
                operation: operation,
              );
        if (_valid && _snapshot != null) {
          final previous = _snapshot!;
          // The backend commits this transition before returning. Show the
          // confirmed state immediately; a later poll may advance Queued to
          // Downloading without changing the user's command result.
          setState(
            () => _snapshot = offline.DownloadList(
              rows: [
                for (final row in previous.rows)
                  row.download.id == id
                      ? offline.DownloadRow(
                          download: updated,
                          title: row.title,
                          artist: row.artist,
                        )
                      : row,
              ],
              omittedHistory: previous.omittedHistory,
            ),
          );
        }
      } finally {
        await operation.cancel();
      }
    } catch (error) {
      if (_valid) setState(() => _changeErrors[id] = error);
    } finally {
      if (_valid) {
        setState(() => _changing.remove(id));
        await _refresh();
      }
    }
  }

  String _description(offline.Download d) => switch (d.state) {
    offline.Availability.queued => 'В очереди на загрузку',
    offline.Availability.downloading => 'Загрузка…',
    offline.Availability.paused => 'Загрузка приостановлена',
    offline.Availability.fullyCached => 'Загрузка завершена',
    offline.Availability.cancelled => 'Загрузка отменена',
    offline.Availability.failedRetryable => 'Не удалось скачать',
    offline.Availability.failedPermanent => 'Источник не удалось скачать',
    offline.Availability.partiallyCached => 'Скачано частично',
    offline.Availability.remoteOnly => 'Не скачано',
    offline.Availability.unavailable => 'Источник недоступен',
  };

  String _size(BigInt bytes) => bytes < BigInt.from(1024)
      ? '$bytes Б'
      : bytes < BigInt.from(1048576)
      ? '${(bytes.toDouble() / 1024).toStringAsFixed(1)} КиБ'
      : '${(bytes.toDouble() / 1048576).toStringAsFixed(1)} МиБ';

  Widget _row(offline.DownloadRow row) {
    final d = row.download;
    final active = _active(d);
    final cancelling = _cancelling.contains(d.id);
    final changing = _changing.contains(d.id);
    final canPause = _canPause(d);
    final canResume = _canResume(d);
    final total = d.totalBytes;
    final progress = total != null && total > BigInt.zero
        ? (d.bytesDownloaded.toDouble() / total.toDouble()).clamp(0.0, 1.0)
        : null;
    return Padding(
      key: ValueKey(d.id),
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(
              row.title?.isNotEmpty == true
                  ? row.title!
                  : 'Композиция ${d.trackId}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Text(
              [
                if (row.artist?.isNotEmpty == true) row.artist!,
                cancelling && active
                    ? 'Отмена загрузки…'
                    : changing
                    ? 'Изменение загрузки…'
                    : _description(d),
                if (active)
                  d.pinned ? 'Для офлайн-доступа' : 'Автоматический кэш',
              ].join(' · '),
            ),
            trailing: active || canResume
                ? Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (canPause || canResume)
                        IconButton(
                          tooltip: canPause
                              ? 'Приостановить загрузку'
                              : d.state == offline.Availability.failedRetryable
                              ? 'Повторить загрузку'
                              : 'Продолжить загрузку',
                          onPressed:
                              cancelling ||
                                  changing ||
                                  widget.backend.switchingProfile
                              ? null
                              : () => _change(d, pause: canPause),
                          icon: Icon(canPause ? Icons.pause : Icons.play_arrow),
                        ),
                      if (active)
                        IconButton(
                          tooltip: 'Отменить загрузку',
                          onPressed:
                              cancelling ||
                                  changing ||
                                  widget.backend.switchingProfile
                              ? null
                              : () => _cancel(d),
                          icon: const Icon(Icons.close),
                        ),
                    ],
                  )
                : null,
          ),
          if (d.state == offline.Availability.downloading ||
              d.state == offline.Availability.paused) ...[
            LinearProgressIndicator(value: progress),
            const SizedBox(height: 4),
            Text(
              '${_size(d.bytesDownloaded)}${total == null ? '' : ' / ${_size(total)}'}',
            ),
          ],
          if (_cancelErrors[d.id] case final Object error)
            Text(userErrorMessage(error)),
          if (_changeErrors[d.id] case final Object error)
            Text(userErrorMessage(error)),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final rows = _snapshot?.rows ?? const <offline.DownloadRow>[];
    final active = rows.where((r) => _active(r.download)).toList();
    final history = rows.where((r) => !_active(r.download)).toList();
    return Scaffold(
      appBar: AppBar(
        title: const Text('Загрузки'),
        actions: [
          IconButton(
            tooltip: 'Обновить загрузки',
            onPressed: _valid && !_loading ? _refresh : null,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: _invalid || _session == null
              ? const Padding(
                  padding: EdgeInsets.all(24),
                  child: Text(
                    'Активный профиль изменился. Откройте загрузки заново.',
                  ),
                )
              : ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    if (_loading && _snapshot == null)
                      const LinearProgressIndicator(),
                    if (_readError != null) ...[
                      Text(
                        'Не удалось обновить загрузки: ${userErrorMessage(_readError!)}',
                      ),
                      if (_snapshot != null)
                        const Text('Показано последнее полученное состояние.'),
                      TextButton(
                        onPressed: _loading ? null : _refresh,
                        child: const Text('Повторить'),
                      ),
                    ],
                    if (_snapshot != null && rows.isEmpty)
                      const Text('Загрузок пока нет.'),
                    if (active.isNotEmpty) ...[
                      Text(
                        'Активные и ожидающие (${active.length})',
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                      for (final row in active) _row(row),
                    ],
                    if (history.isNotEmpty) ...[
                      const SizedBox(height: 16),
                      Text(
                        'История загрузок',
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                      const Text(
                        'Завершённая загрузка не гарантирует, что файл всё ещё в кэше.',
                      ),
                      for (final row in history) _row(row),
                    ],
                    if ((_snapshot?.omittedHistory ?? 0) > 0)
                      Text(
                        'Скрыто старых записей: ${_snapshot!.omittedHistory}',
                      ),
                  ],
                ),
        ),
      ),
    );
  }
}
