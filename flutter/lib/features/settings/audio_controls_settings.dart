import 'dart:async';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../../core/bridge/generated/api.dart' as api;
import '../../core/bridge/generated/api/audio_controls.dart' as audio;
import '../../core/state/backend_controller.dart';
import '../../core/theme/kiyora_theme.dart';

/// Edits are local until Apply; dragging never sends a command per frame.
class AudioControlsSettings extends StatefulWidget {
  const AudioControlsSettings({super.key, required this.backend});
  final BackendController backend;

  @override
  State<AudioControlsSettings> createState() => _AudioControlsSettingsState();
}

class _AudioControlsSettingsState extends State<AudioControlsSettings>
    with WidgetsBindingObserver {
  (String, String)? _session;
  int _epoch = 0;
  int _timerRead = 0;
  List<int>? _frequencies;
  audio.EqualizerConfig? _draft;
  audio.EqualizerStatus? _status;
  audio.SleepTimerState? _sleep;
  Timer? _poll;
  bool _loading = false;
  bool _saving = false;
  bool _presetBusy = false;
  bool _readingTimer = false;
  bool _timerBusy = false;
  bool _readingEq = false;
  bool _visible = false;
  bool _routeVisible = false;
  bool _appVisible = true;
  bool _switching = false;
  bool _playbackAvailable = false;
  bool? _timerExpected;
  bool _timerExpectedEndOfTrack = false;
  int _confirmationReads = 0;
  String? _eqError;
  String? _timerError;

  bool get _canStartTimer => switch (widget.backend.playback.value) {
    api.Playback_Playing() ||
    api.Playback_Paused() ||
    api.Playback_Buffering() => true,
    _ => false,
  };

  bool get _editable =>
      _session != null &&
      widget.backend.session?.sessionId == _session?.$2 &&
      widget.backend.session?.profileId == _session?.$1 &&
      !widget.backend.switchingProfile &&
      !_loading &&
      !_saving &&
      !_presetBusy &&
      _draft != null;
  bool get _dirty => _draft != null && !_same(_draft!, _status?.configured);
  bool get _timerAvailable =>
      _session != null &&
      widget.backend.session?.sessionId == _session?.$2 &&
      widget.backend.session?.profileId == _session?.$1 &&
      !widget.backend.switchingProfile &&
      !_timerBusy &&
      _timerExpected == null &&
      _sleep != null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _appVisible = _isAppVisible(WidgetsBinding.instance.lifecycleState);
    widget.backend.addListener(_backendChanged);
    widget.backend.playback.addListener(_playbackChanged);
    _playbackAvailable = _canStartTimer;
    _backendChanged();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _routeVisible =
        TickerMode.valuesOf(context).enabled &&
        (ModalRoute.of(context)?.isCurrent ?? true);
    _updateVisibility();
  }

  static bool _isAppVisible(AppLifecycleState? state) =>
      state == null ||
      state == AppLifecycleState.resumed ||
      state == AppLifecycleState.inactive;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appVisible = _isAppVisible(state);
    _updateVisibility();
  }

  void _updateVisibility() {
    final visible = _routeVisible && _appVisible;
    if (_visible != visible) {
      _visible = visible;
      _restartPoll();
      if (visible) unawaited(_refreshTimer());
    } else if (_poll == null) {
      _restartPoll();
    }
  }

  @override
  void didUpdateWidget(covariant AudioControlsSettings oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.backend != widget.backend) {
      oldWidget.backend.removeListener(_backendChanged);
      oldWidget.backend.playback.removeListener(_playbackChanged);
      widget.backend.addListener(_backendChanged);
      widget.backend.playback.addListener(_playbackChanged);
      _playbackAvailable = _canStartTimer;
      _session = null;
      _epoch++;
      _backendChanged(force: true);
    }
  }

  @override
  void dispose() {
    _epoch++;
    _poll?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    widget.backend.removeListener(_backendChanged);
    widget.backend.playback.removeListener(_playbackChanged);
    super.dispose();
  }

  bool _current(int epoch, (String, String) session) =>
      mounted &&
      _epoch == epoch &&
      _session == session &&
      widget.backend.session?.sessionId == session.$2 &&
      widget.backend.session?.profileId == session.$1;

  void _backendChanged({bool force = false}) {
    if (!mounted) return;
    final session = widget.backend.session;
    final key = session == null ? null : (session.profileId, session.sessionId);
    final switching = widget.backend.switchingProfile;
    if (!force && _session == key) {
      if (_switching != switching) setState(() => _switching = switching);
      return;
    }
    setState(() {
      _switching = switching;
      _session = key;
      _epoch++;
      _frequencies = null;
      _draft = null;
      _status = null;
      _sleep = null;
      _loading = key != null;
      _saving = _presetBusy = _readingTimer = _timerBusy = _readingEq = false;
      _timerExpected = null;
      _timerExpectedEndOfTrack = false;
      _confirmationReads = 0;
      _eqError = _timerError = null;
    });
    _restartPoll();
    if (key != null) {
      unawaited(_loadEq());
      unawaited(_refreshTimer());
    }
  }

  void _playbackChanged() {
    if (!mounted) return;
    final available = _canStartTimer;
    if (available == _playbackAvailable) return;
    _playbackAvailable = available;
    setState(() {});
    if (_visible) unawaited(_refreshTimer());
  }

  void _restartPoll() {
    _poll?.cancel();
    _poll = null;
    if (!_visible || _session == null) return;
    _poll = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || !_visible) return;
      // Backend's switch future clears its flag after the last notification.
      // Reconcile that flag without rebuilding for unrelated backend events.
      final switching = widget.backend.switchingProfile;
      if (_switching != switching) setState(() => _switching = switching);
      if (_canStartTimer ||
          _sleep?.active == true ||
          _timerExpected != null ||
          (_sleep == null && _timerError == null)) {
        unawaited(_refreshTimer());
      }
      if (_canStartTimer || _status?.applied != null) {
        unawaited(_refreshApplied());
      }
    });
  }

  Future<void> _loadEq() async {
    final session = _session;
    if (session == null) return;
    final epoch = _epoch;
    setState(() {
      _loading = true;
      _eqError = null;
    });
    try {
      final frequencies = await audio.equalizerFrequenciesHz();
      if (!_current(epoch, session)) return;
      final status = await audio.equalizer(sessionId: session.$2);
      if (!_current(epoch, session)) return;
      if (frequencies.length != 10 || status.configured.bandsDb.length != 10) {
        throw StateError('Invalid equalizer layout');
      }
      setState(() {
        _frequencies = frequencies.toList(growable: false);
        _status = status;
        _draft = _copy(status.configured);
      });
    } catch (_) {
      if (_current(epoch, session))
        setState(() => _eqError = 'Не удалось загрузить эквалайзер.');
    } finally {
      if (_current(epoch, session)) setState(() => _loading = false);
    }
  }

  static audio.EqualizerConfig _copy(
    audio.EqualizerConfig source, {
    bool? enabled,
    double? preampDb,
    List<double>? bandsDb,
    bool? antiClipping,
  }) => audio.EqualizerConfig(
    enabled: enabled ?? source.enabled,
    preampDb: preampDb ?? source.preampDb,
    bandsDb: Float32List.fromList(bandsDb ?? source.bandsDb),
    antiClipping: antiClipping ?? source.antiClipping,
  );

  static bool _same(audio.EqualizerConfig a, audio.EqualizerConfig? b) {
    if (b == null ||
        a.enabled != b.enabled ||
        a.preampDb != b.preampDb ||
        a.antiClipping != b.antiClipping ||
        a.bandsDb.length != b.bandsDb.length)
      return false;
    for (var i = 0; i < a.bandsDb.length; i++) {
      if (a.bandsDb[i] != b.bandsDb[i]) return false;
    }
    return true;
  }

  void _edit(audio.EqualizerConfig next) {
    if (!_editable) return;
    setState(() {
      _draft = next;
      _eqError = null;
    });
  }

  void _adjust({
    bool? enabled,
    bool? antiClipping,
    double? preampDb,
    int? band,
    double? gain,
  }) {
    final draft = _draft;
    if (!_editable || draft == null) return;
    final bands = List<double>.of(draft.bandsDb);
    if (band != null && gain != null) bands[band] = gain;
    _edit(
      _copy(
        draft,
        enabled: enabled,
        antiClipping: antiClipping,
        preampDb: preampDb,
        bandsDb: bands,
      ),
    );
  }

  Future<void> _preset(audio.EqualizerPreset preset) async {
    final session = _session;
    if (!_editable || session == null) return;
    final epoch = _epoch;
    setState(() {
      _presetBusy = true;
      _eqError = null;
    });
    try {
      final config = await audio.equalizerPreset(preset: preset);
      if (!_current(epoch, session)) return;
      if (config.bandsDb.length != 10) throw StateError('Invalid preset');
      setState(() => _draft = _copy(config));
    } catch (_) {
      if (_current(epoch, session))
        setState(() => _eqError = 'Не удалось загрузить пресет.');
    } finally {
      if (_current(epoch, session)) setState(() => _presetBusy = false);
    }
  }

  Future<void> _apply() async {
    final session = _session;
    final draft = _draft;
    if (!_editable || session == null || draft == null) return;
    final epoch = _epoch;
    setState(() {
      _saving = true;
      _eqError = null;
    });
    try {
      final status = await audio.setEqualizer(
        sessionId: session.$2,
        config: _copy(draft),
      );
      if (!_current(epoch, session)) return;
      setState(() {
        _status = status;
        _draft = _copy(status.configured);
      });
    } catch (_) {
      if (_current(epoch, session))
        setState(
          () => _eqError = 'Не удалось сохранить эквалайзер. Изменения не подтверждены; попробуйте снова.',
        );
    } finally {
      if (_current(epoch, session)) setState(() => _saving = false);
    }
  }

  Future<void> _refreshApplied() async {
    final session = _session;
    if (session == null ||
        _status == null ||
        _readingEq ||
        _saving ||
        _loading ||
        widget.backend.switchingProfile)
      return;
    final epoch = _epoch;
    final before = _status;
    _readingEq = true;
    try {
      final status = await audio.equalizer(sessionId: session.$2);
      // A read started before Apply must never replace its response.
      if (!_current(epoch, session) || _saving || !identical(before, _status))
        return;
      if (before != null &&
          _same(before.configured, status.configured) &&
          ((before.applied == null && status.applied == null) ||
              (before.applied != null &&
                  _same(before.applied!, status.applied))) &&
          (before.runtimeUpdateAccepted == null ||
              !_same(status.configured, status.applied)))
        return;
      setState(() {
        final hadEdits = _dirty;
        _status = audio.EqualizerStatus(
          configured: status.configured,
          applied: status.applied,
          runtimeUpdateAccepted: _same(status.configured, status.applied)
              ? null
              : before?.runtimeUpdateAccepted,
        );
        if (!hadEdits) _draft = _copy(status.configured);
      });
    } catch (_) {
      // Don't discard the saved config on a transient runtime status failure.
    } finally {
      if (_current(epoch, session)) _readingEq = false;
    }
  }

  Future<void> _refreshTimer() async {
    final session = _session;
    if (session == null ||
        _readingTimer ||
        _timerBusy ||
        !_visible ||
        widget.backend.switchingProfile)
      return;
    final epoch = _epoch;
    final read = ++_timerRead;
    _readingTimer = true;
    try {
      final state = await audio.sleepTimer(sessionId: session.$2);
      if (!_current(epoch, session) || read != _timerRead) return;
      final recovered =
          _timerError?.startsWith('Не удалось получить состояние') == true;
      if (state == _sleep && _timerExpected == null && !recovered) return;
      setState(() {
        _sleep = state;
        if (recovered) _timerError = null;
        if (_timerExpected case final expected?) {
          if (state.active == expected &&
              (!expected || state.endOfTrack == _timerExpectedEndOfTrack)) {
            _timerExpected = null;
            _timerError = null;
          } else if (++_confirmationReads >= 5) {
            _timerExpected = null;
            _timerError =
                'Команда отправлена, но состояние таймера не подтвердилось.';
          }
        }
      });
    } catch (_) {
      if (_current(epoch, session) && read == _timerRead) {
        setState(() {
          _sleep = null;
          _timerExpected = null;
          _timerError =
              'Не удалось получить состояние таймера. Повторите обновление.';
        });
      }
    } finally {
      if (_current(epoch, session)) _readingTimer = false;
    }
  }

  Future<void> _changeTimer(int? minutes, {bool endOfTrack = false}) async {
    final session = _session;
    if (!_timerAvailable ||
        session == null ||
        ((minutes != null || endOfTrack) &&
            (!_canStartTimer || _sleep?.active == true)))
      return;
    final epoch = _epoch;
    setState(() {
      _timerBusy = true;
      _timerError = null;
      _timerRead++;
    });
    try {
      if (minutes == null) {
        if (endOfTrack) {
          await audio.setSleepTimerEndOfTrack(sessionId: session.$2);
        } else {
          await audio.cancelSleepTimer(sessionId: session.$2);
        }
      } else {
        await audio.setSleepTimer(
          sessionId: session.$2,
          durationMs: BigInt.from(minutes * 60000),
        );
      }
      if (!_current(epoch, session)) return;
      setState(() {
        _timerExpected = minutes != null || endOfTrack;
        _timerExpectedEndOfTrack = endOfTrack;
        _confirmationReads = 0;
      });
    } catch (_) {
      if (_current(epoch, session)) {
        setState(
          () => _timerError = minutes == null && !endOfTrack
              ? 'Не удалось отменить таймер.'
              : 'Не удалось запустить таймер. Убедитесь, что трек воспроизводится или на паузе.',
        );
      }
    } finally {
      if (_current(epoch, session)) {
        setState(() => _timerBusy = false);
        unawaited(_refreshTimer());
      }
    }
  }

  static String _presetLabel(audio.EqualizerPreset preset) => switch (preset) {
    audio.EqualizerPreset.flat => 'Ровный',
    audio.EqualizerPreset.bassBoost => 'Больше баса',
    audio.EqualizerPreset.trebleBoost => 'Больше высоких',
    audio.EqualizerPreset.vocal => 'Вокал',
    audio.EqualizerPreset.rock => 'Рок',
    audio.EqualizerPreset.pop => 'Поп',
    audio.EqualizerPreset.jazz => 'Джаз',
    audio.EqualizerPreset.classical => 'Классика',
  };

  static String _frequency(int hz) =>
      hz >= 1000 && hz % 1000 == 0 ? '${hz ~/ 1000} кГц' : '$hz Гц';
  static String _db(double value) =>
      '${value > 0 ? '+' : ''}${value.toStringAsFixed(1)} дБ';

  Widget _configSummary(
    String label,
    audio.EqualizerConfig config,
    List<int> frequencies,
  ) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text(label, style: Theme.of(context).textTheme.titleSmall),
      Text(
        '${config.enabled ? 'Включён' : 'Обход'} · предусиление ${_db(config.preampDb)} · защита ${config.antiClipping ? 'вкл.' : 'выкл.'}',
      ),
      Wrap(
        spacing: 12,
        runSpacing: 4,
        children: [
          for (
            var i = 0;
            i < frequencies.length && i < config.bandsDb.length;
            i++
          )
            Text('${_frequency(frequencies[i])}: ${_db(config.bandsDb[i])}'),
        ],
      ),
    ],
  );
  static String _remaining(BigInt ms) {
    final seconds = ((ms + BigInt.from(999)) ~/ BigInt.from(1000)).toInt();
    final minutes = seconds ~/ 60;
    return '${minutes.toString().padLeft(2, '0')}:${(seconds % 60).toString().padLeft(2, '0')}';
  }

  Widget _slider(String label, double value, ValueChanged<double>? onChanged) =>
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            children: [Text(label), Text(_db(value))],
          ),
          Semantics(
            label: label,
            child: Slider(
              value: value.clamp(-12, 12).toDouble(),
              min: -12,
              max: 12,
              divisions: 48,
              label: _db(value),
              semanticFormatterCallback: _db,
              onChanged: onChanged,
            ),
          ),
        ],
      );

  Widget _notice(String message, {bool error = false}) => Semantics(
    liveRegion: true,
    child: Text(
      message,
      style: Theme.of(context).textTheme.bodySmall?.copyWith(
        color: error
            ? Theme.of(context).colorScheme.error
            : KiyoraColors.of(context).secondary,
      ),
    ),
  );

  Widget _section(String title, List<Widget> children) => Material(
    color: KiyoraColors.of(context).panel,
    shape: RoundedRectangleBorder(
      side: BorderSide(color: KiyoraColors.of(context).border),
      borderRadius: BorderRadius.circular(KiyoraMetrics.surfaceRadius),
    ),
    child: Padding(
      padding: const EdgeInsets.all(KiyoraMetrics.space16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            header: true,
            child: Text(title, style: Theme.of(context).textTheme.titleLarge),
          ),
          const SizedBox(height: KiyoraMetrics.space12),
          ...children,
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final draft = _draft;
    final status = _status;
    final frequencies = _frequencies;
    final sleep = _sleep;
    final editable = _editable;
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _section('Эквалайзер', [
          const Text(
            '10 полос · настройки сохраняются отдельно для каждого профиля.',
          ),
          if (_loading) ...[
            if (!reducedMotion) const LinearProgressIndicator(),
            _notice('Загружаем эквалайзер…'),
          ],
          if (_eqError != null) _notice(_eqError!, error: true),
          if (draft == null || frequencies == null) ...[
            if (!_loading)
              TextButton(
                onPressed: _session == null ? null : _loadEq,
                child: Text(
                  _session == null ? 'Выберите профиль' : 'Повторить загрузку',
                ),
              ),
          ] else ...[
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              title: const Text('Включить эквалайзер'),
              subtitle: const Text('Выключение обходит обработку сигнала.'),
              value: draft.enabled,
              onChanged: editable ? (v) => _adjust(enabled: v) : null,
            ),
            const SizedBox(height: 8),
            Text('Пресеты', style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                for (final preset in audio.EqualizerPreset.values)
                  OutlinedButton(
                    onPressed: editable ? () => _preset(preset) : null,
                    child: Text(_presetLabel(preset)),
                  ),
              ],
            ),
            const SizedBox(height: 16),
            _slider(
              'Предусиление',
              draft.preampDb,
              editable ? (v) => _adjust(preampDb: v) : null,
            ),
            LayoutBuilder(
              builder: (context, constraints) {
                final columns = constraints.maxWidth >= 680 ? 2 : 1;
                final width =
                    (constraints.maxWidth - (columns - 1) * 16) / columns;
                return Wrap(
                  spacing: 16,
                  runSpacing: 8,
                  children: [
                    for (var i = 0; i < frequencies.length; i++)
                      SizedBox(
                        width: width,
                        child: _slider(
                          _frequency(frequencies[i]),
                          draft.bandsDb[i],
                          editable ? (v) => _adjust(band: i, gain: v) : null,
                        ),
                      ),
                  ],
                );
              },
            ),
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              title: const Text('Защита от клиппинга'),
              subtitle: const Text(
                'Снижает риск перегрузки при усилении частот.',
              ),
              value: draft.antiClipping,
              onChanged: editable ? (v) => _adjust(antiClipping: v) : null,
            ),
            if (_dirty) _notice('Есть несохранённые изменения.'),
            if (status != null && status.applied == null)
              _notice(
                'Настройки сохранённого профиля; аудиодвижок ещё не активен.',
              )
            else if (status != null &&
                !_same(status.configured, status.applied)) ...[
              _notice(
                status.runtimeUpdateAccepted == false
                    ? 'Настройки сохранены, но движок не принял обновление. Повторите применение.'
                    : 'Сохранённые настройки пока отличаются от применённых.',
              ),
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: const Text('Сохранённые и применённые значения'),
                children: [
                  _configSummary('Сохранено', status.configured, frequencies),
                  const SizedBox(height: 8),
                  _configSummary(
                    'Применено движком',
                    status.applied!,
                    frequencies,
                  ),
                ],
              ),
            ],
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton(
                  onPressed:
                      editable &&
                          (_dirty ||
                              (status?.applied != null &&
                                  !_same(status!.configured, status.applied)))
                      ? _apply
                      : null,
                  child: Text(_saving ? 'Сохраняем…' : 'Применить'),
                ),
                OutlinedButton(
                  onPressed: editable
                      ? () => _preset(audio.EqualizerPreset.flat)
                      : null,
                  child: const Text('Сбросить в ровный'),
                ),
                if (_dirty)
                  TextButton(
                    onPressed: editable && status != null
                        ? () => _edit(_copy(status.configured))
                        : null,
                    child: const Text('Отменить изменения'),
                  ),
              ],
            ),
          ],
        ]),
        const SizedBox(height: KiyoraMetrics.space16),
        _section('Таймер сна', [
          const Text(
            'Ставит воспроизведение на паузу по истечении времени или в конце текущей композиции.',
          ),
          const SizedBox(height: 12),
          if (sleep == null)
            _notice('Состояние таймера неизвестно.')
          else if (sleep.active && sleep.endOfTrack)
            Text(
              'До конца текущей композиции',
              style: Theme.of(context).textTheme.headlineSmall,
            )
          else if (sleep.active)
            Semantics(
              label: 'Осталось ${_remaining(sleep.remainingMs)}',
              excludeSemantics: true,
              child: Text(
                'Осталось ${_remaining(sleep.remainingMs)}',
                style: Theme.of(context).textTheme.headlineSmall,
              ),
            )
          else if (sleep.expired)
            Text(sleep.endOfTrack ? 'Композиция завершена.' : 'Время истекло.')
          else
            const Text('Таймер выключен.'),
          if (_timerBusy || _timerExpected != null)
            _notice('Подтверждаем состояние таймера…'),
          if (_timerError != null) _notice(_timerError!, error: true),
          if (!_canStartTimer)
            _notice('Для запуска таймера включите воспроизведение.'),
          if (sleep?.active == true)
            _notice('Чтобы выбрать другое время, сначала отмените таймер.'),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final minutes in [5, 15, 30, 45, 60, 90])
                OutlinedButton(
                  onPressed:
                      _timerAvailable && _canStartTimer && sleep?.active != true
                      ? () => _changeTimer(minutes)
                      : null,
                  child: Text('$minutes мин'),
                ),
              OutlinedButton(
                onPressed:
                    _timerAvailable && _canStartTimer && sleep?.active != true
                    ? () => _changeTimer(null, endOfTrack: true)
                    : null,
                child: const Text('В конце текущего трека'),
              ),
              if (sleep?.active == true)
                TextButton(
                  onPressed: _timerAvailable ? () => _changeTimer(null) : null,
                  child: const Text('Отменить таймер'),
                ),
              TextButton(
                onPressed: _session != null && !_timerBusy
                    ? _refreshTimer
                    : null,
                child: const Text('Обновить состояние'),
              ),
            ],
          ),
        ]),
      ],
    );
  }
}
