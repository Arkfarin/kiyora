import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora_ui/kiyora_ui.dart' show ObsidianButton;
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/api/audio_controls.dart' as audio;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/core/theme/kiyora_theme.dart';
import 'package:kiyora/features/settings/audio_controls_settings.dart';

import 'backend_controller_test.dart' show TestApi;

audio.EqualizerConfig config({
  bool enabled = false,
  double preamp = 0,
  double gain = 0,
}) => audio.EqualizerConfig(
  enabled: enabled,
  preampDb: preamp,
  bandsDb: Float32List.fromList(List.filled(10, gain)),
  antiClipping: true,
);
audio.SleepTimerState timer({
  int remaining = 0,
  bool active = false,
  bool endOfTrack = false,
}) => audio.SleepTimerState(
  remainingMs: BigInt.from(remaining),
  active: active,
  expired: false,
  endOfTrack: endOfTrack,
);

class _Native extends TestApi {
  audio.EqualizerConfig current = config();
  audio.EqualizerConfig? applied;
  final saves = <(String, audio.EqualizerConfig)>[];
  final presets = <audio.EqualizerPreset>[];
  final timerSets = <(String, BigInt)>[];
  final endOfTrackSets = <String>[];
  final cancellations = <String>[];
  final eqReads = <String>[];
  final timerReads = <String>[];
  final eqGates = <String, Completer<audio.EqualizerStatus>>{};
  final timerGates = <String, Completer<audio.SleepTimerState>>{};
  Completer<audio.EqualizerStatus>? saveGate;
  audio.SleepTimerState sleep = timer();
  bool failSave = false;
  bool failTimer = false;
  bool rejectRuntime = false;

  @override
  Future<Uint32List> crateApiAudioControlsEqualizerFrequenciesHz() async =>
      Uint32List.fromList([
        31,
        62,
        125,
        250,
        500,
        1000,
        2000,
        4000,
        8000,
        16000,
      ]);

  @override
  Future<audio.EqualizerStatus> crateApiAudioControlsEqualizer({
    required String sessionId,
  }) async {
    eqReads.add(sessionId);
    return eqGates[sessionId]?.future ??
        audio.EqualizerStatus(configured: current, applied: applied);
  }

  @override
  Future<audio.EqualizerConfig> crateApiAudioControlsEqualizerPreset({
    required audio.EqualizerPreset preset,
  }) async {
    presets.add(preset);
    return config(
      enabled: true,
      gain: preset == audio.EqualizerPreset.flat ? 0 : 4,
    );
  }

  @override
  Future<audio.EqualizerStatus> crateApiAudioControlsSetEqualizer({
    required String sessionId,
    required audio.EqualizerConfig config,
  }) async {
    saves.add((sessionId, config));
    if (failSave) throw StateError('mock save failure');
    if (saveGate != null) return saveGate!.future;
    final previous = current;
    current = config;
    applied = rejectRuntime ? previous : current;
    return audio.EqualizerStatus(
      configured: current,
      applied: applied,
      runtimeUpdateAccepted: !rejectRuntime,
    );
  }

  @override
  Future<audio.SleepTimerState> crateApiAudioControlsSleepTimer({
    required String sessionId,
  }) async {
    timerReads.add(sessionId);
    return timerGates[sessionId]?.future ?? sleep;
  }

  @override
  Future<void> crateApiAudioControlsSetSleepTimer({
    required String sessionId,
    required BigInt durationMs,
  }) async {
    timerSets.add((sessionId, durationMs));
    if (failTimer) throw StateError('mock unavailable');
    // Admitted command does not instantly change runtime status.
  }

  @override
  Future<void> crateApiAudioControlsSetSleepTimerEndOfTrack({
    required String sessionId,
  }) async {
    endOfTrackSets.add(sessionId);
    if (failTimer) throw StateError('mock unavailable');
  }

  @override
  Future<void> crateApiAudioControlsCancelSleepTimer({
    required String sessionId,
  }) async {
    cancellations.add(sessionId);
    sleep = timer();
  }
}

const first = api.Session(profileId: 'a', sessionId: 'first');
const second = api.Session(profileId: 'b', sessionId: 'second');

void main() {
  late _Native native;
  late BackendController backend;

  setUp(() {
    native = _Native();
    RustLib.initMock(api: native);
    backend = BackendController()..session = first;
  });

  tearDown(() async {
    await backend.close();
    RustLib.dispose();
  });

  Widget page({bool visible = true, double scale = 1}) => MaterialApp(
    theme: kiyoraTheme(Brightness.dark),
    home: Scaffold(
      body: TickerMode(
        enabled: visible,
        child: MediaQuery(
          data: MediaQueryData(
            textScaler: TextScaler.linear(scale),
            disableAnimations: true,
          ),
          child: SingleChildScrollView(
            child: AudioControlsSettings(backend: backend),
          ),
        ),
      ),
    ),
  );

  Future<void> mount(WidgetTester tester) async {
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String label) async {
    final target = find.text(label);
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  void play() => backend.playback.value = api.Playback.playing(
    trackId: 'track',
    positionMs: BigInt.zero,
    durationMs: BigInt.from(200000),
  );

  Future<void> unmount(WidgetTester tester) async =>
      tester.pumpWidget(const SizedBox.shrink());

  testWidgets('rapid edits coalesce into one explicit per-profile Apply', (
    tester,
  ) async {
    await mount(tester);
    expect(find.byType(Slider), findsNWidgets(11));
    expect(find.text('31 Гц'), findsOneWidget);
    expect(find.text('16 кГц'), findsOneWidget);
    final sliders = tester.widgetList<Slider>(find.byType(Slider)).toList();
    expect(sliders.every((s) => s.min == -12 && s.max == 12), isTrue);
    // Several callbacks before a frame must preserve all distinct values.
    sliders[0].onChanged!(2);
    sliders[1].onChanged!(4);
    sliders[2].onChanged!(-3);
    await tester.pump();
    expect(native.saves, isEmpty);
    expect(find.text('Есть несохранённые изменения.'), findsOneWidget);
    await tap(tester, 'Применить');
    expect(native.saves, hasLength(1));
    expect(native.saves.single.$1, 'first');
    expect(native.saves.single.$2.preampDb, 2);
    expect(native.saves.single.$2.bandsDb.take(2), [4, -3]);
    expect(find.text('Есть несохранённые изменения.'), findsNothing);
    await unmount(tester);
  });

  testWidgets(
    'presets and reset use Rust and failed saves preserve draft for retry',
    (tester) async {
      await mount(tester);
      expect(find.text('Классика'), findsOneWidget);
      await tap(tester, 'Рок');
      expect(native.presets, [audio.EqualizerPreset.rock]);
      expect(native.saves, isEmpty);
      native.failSave = true;
      await tap(tester, 'Применить');
      expect(find.textContaining('Изменения не подтверждены'), findsOneWidget);
      native.failSave = false;
      native.rejectRuntime = true;
      await tap(tester, 'Применить');
      expect(find.textContaining('движок не принял'), findsOneWidget);
      await tap(tester, 'Сохранённые и применённые значения');
      expect(find.text('Сохранено'), findsOneWidget);
      expect(find.text('Применено движком'), findsOneWidget);
      await tap(tester, 'Сбросить в ровный');
      expect(native.presets.last, audio.EqualizerPreset.flat);
      native.rejectRuntime = false;
      await tap(tester, 'Применить');
      expect(native.saves.last.$2.bandsDb, everyElement(0.0));
      await unmount(tester);
    },
  );

  testWidgets('old profile EQ and timer replies cannot overwrite new profile', (
    tester,
  ) async {
    final oldEq = Completer<audio.EqualizerStatus>();
    final oldTimer = Completer<audio.SleepTimerState>();
    native.eqGates['first'] = oldEq;
    native.timerGates['first'] = oldTimer;
    await tester.pumpWidget(page());
    await tester.pump();
    backend.session = second;
    backend.clearError();
    native.current = config(preamp: 6);
    await tester.pumpAndSettle();
    oldEq.complete(audio.EqualizerStatus(configured: config(preamp: -5)));
    oldTimer.complete(timer(active: true, remaining: 300000));
    await tester.pumpAndSettle();
    expect(tester.widget<Slider>(find.byType(Slider).first).value, 6);
    expect(find.text('Таймер выключен.'), findsOneWidget);
    expect(find.text('Осталось 05:00'), findsNothing);
    expect(native.eqReads, containsAll(['first', 'second']));
    await unmount(tester);
  });

  testWidgets('old profile save completion cannot replace new draft', (
    tester,
  ) async {
    await mount(tester);
    native.saveGate = Completer<audio.EqualizerStatus>();
    tester.widget<Slider>(find.byType(Slider).first).onChanged!(7);
    await tester.pump();
    await tap(tester, 'Применить');
    expect(native.saves.single.$1, 'first');
    backend.session = second;
    native.current = config(preamp: -4);
    backend.clearError();
    await tester.pumpAndSettle();
    native.saveGate!.complete(
      audio.EqualizerStatus(configured: config(preamp: 7)),
    );
    await tester.pumpAndSettle();
    expect(tester.widget<Slider>(find.byType(Slider).first).value, -4);
    await unmount(tester);
  });

  testWidgets(
    'sleep timer requires playback and displays only polled runtime remaining',
    (tester) async {
      await mount(tester);
      expect(
        tester
            .widget<ObsidianButton>(
              find.widgetWithText(ObsidianButton, '5 мин'),
            )
            .onPressed,
        isNull,
      );
      expect(find.textContaining('Для запуска таймера'), findsOneWidget);
      play();
      await tester.pumpAndSettle();
      await tap(tester, '5 мин');
      expect(native.timerSets, [('first', BigInt.from(300000))]);
      expect(find.text('Подтверждаем состояние таймера…'), findsOneWidget);
      expect(find.text('Осталось 05:00'), findsNothing);
      native.sleep = timer(active: true, remaining: 299500);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(find.text('Осталось 05:00'), findsOneWidget);
      native.sleep = timer(active: true, remaining: 287000);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(find.text('Осталось 04:47'), findsOneWidget);
      await tap(tester, 'Отменить таймер');
      expect(native.cancellations, ['first']);
      expect(find.text('Таймер выключен.'), findsOneWidget);
      await unmount(tester);
      final reads = native.timerReads.length;
      await tester.pump(const Duration(seconds: 4));
      expect(native.timerReads.length, reads);
    },
  );

  testWidgets('timer polling never overlaps and pauses when hidden', (
    tester,
  ) async {
    await mount(tester);
    final gate = Completer<audio.SleepTimerState>();
    native.timerGates['first'] = gate;
    play();
    await tester.pump();
    final reads = native.timerReads.length;
    await tester.pump(const Duration(seconds: 3));
    expect(native.timerReads.length, reads);
    gate.complete(timer());
    await tester.pump();
    await tester.pumpWidget(page(visible: false));
    final hiddenReads = native.timerReads.length;
    await tester.pump(const Duration(seconds: 3));
    expect(native.timerReads.length, hiddenReads);
    await unmount(tester);
  });

  testWidgets('audio timer polling stops with screen off and resumes once', (
    tester,
  ) async {
    await mount(tester);
    play();
    await tester.pump();
    final reads = native.timerReads.length;

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 4));
    expect(native.timerReads.length, reads);
    expect(native.timerSets, isEmpty);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(native.timerReads.length, reads + 1);
    await unmount(tester);
  });

  testWidgets('covered audio route stops timer polling and refreshes on pop', (
    tester,
  ) async {
    await mount(tester);
    play();
    await tester.pump();
    final navigator = Navigator.of(
      tester.element(find.byType(AudioControlsSettings)),
    );
    unawaited(
      navigator.push<void>(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('Cover')),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    final reads = native.timerReads.length;
    await tester.pump(const Duration(seconds: 4));
    expect(native.timerReads.length, reads);

    navigator.pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(native.timerReads.length, reads + 1);
    await unmount(tester);
  });

  testWidgets(
    'end-of-track sleep timer waits for engine confirmation without fake countdown',
    (tester) async {
      await mount(tester);
      play();
      await tester.pumpAndSettle();
      await tap(tester, 'В конце текущего трека');
      expect(native.endOfTrackSets, ['first']);
      expect(native.timerSets, isEmpty);
      expect(find.text('До конца текущей композиции'), findsNothing);
      expect(find.text('Подтверждаем состояние таймера…'), findsOneWidget);

      // An ordinary active countdown must not falsely confirm the track mode.
      native.sleep = timer(active: true, remaining: 300000);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(find.text('Подтверждаем состояние таймера…'), findsOneWidget);
      native.sleep = timer(active: true, endOfTrack: true);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(find.text('До конца текущей композиции'), findsOneWidget);
      expect(find.textContaining('Осталось 00:00'), findsNothing);
      expect(find.text('Подтверждаем состояние таймера…'), findsNothing);

      await tap(tester, 'Отменить таймер');
      expect(native.cancellations, ['first']);
      expect(find.text('Таймер выключен.'), findsOneWidget);
      await unmount(tester);
    },
  );

  testWidgets(
    'unrelated notifications and playback positions do not rebuild or poll per event',
    (tester) async {
      await mount(tester);
      final slider = tester.widget<Slider>(find.byType(Slider).first);
      backend.clearError();
      await tester.pump();
      expect(
        identical(slider, tester.widget<Slider>(find.byType(Slider).first)),
        isTrue,
      );
      play();
      await tester.pump();
      final reads = native.timerReads.length;
      for (var i = 1; i <= 20; i++) {
        backend.playback.value = api.Playback.playing(
          trackId: 'track',
          positionMs: BigInt.from(i * 100),
          durationMs: BigInt.from(200000),
        );
        backend.clearError();
        await tester.pump();
      }
      expect(native.timerReads.length, reads);
      await tester.pump(const Duration(seconds: 1));
      expect(native.timerReads.length, reads + 1);
      await unmount(tester);
    },
  );

  testWidgets('an in-flight timer read cannot overwrite command confirmation', (
    tester,
  ) async {
    await mount(tester);
    final stale = Completer<audio.SleepTimerState>();
    native.timerGates['first'] = stale;
    play();
    await tester.pump();
    final reads = native.timerReads.length;
    await tap(tester, '30 мин');
    expect(native.timerSets, [('first', BigInt.from(1800000))]);
    expect(native.timerReads.length, reads);
    native.timerGates.remove('first');
    stale.complete(timer(active: true, remaining: 5000));
    await tester.pump();
    expect(find.text('Осталось 00:05'), findsNothing);
    expect(find.text('Подтверждаем состояние таймера…'), findsOneWidget);
    native.sleep = timer(active: true, remaining: 1799000);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(find.text('Осталось 29:59'), findsOneWidget);
    await unmount(tester);
  });

  testWidgets(
    'timer admission failure shows error and no fabricated countdown',
    (tester) async {
      await mount(tester);
      play();
      native.failTimer = true;
      await tester.pump();
      await tap(tester, '15 мин');
      expect(
        find.textContaining('Не удалось запустить таймер'),
        findsOneWidget,
      );
      expect(find.textContaining('Осталось '), findsNothing);
      await unmount(tester);
    },
  );

  testWidgets('compact layout supports large text', (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(page(scale: 1.5));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byType(Slider), findsNWidgets(11));
    await unmount(tester);
  });
}
