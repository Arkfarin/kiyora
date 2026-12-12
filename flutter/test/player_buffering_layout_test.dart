import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/api/content.dart' as content;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/routing/navigation.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/features/player/external_track_art.dart';
import 'package:kiyora/features/player/player.dart';
import 'package:kiyora_ui/kiyora_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'backend_controller_test.dart' show TestApi;

const _playButton = ValueKey('transport-play-pause');
const _trackId = 'buffering-layout-track';

api.Playback _playback({bool buffering = false, bool paused = false}) {
  final position = BigInt.from(5000);
  final duration = BigInt.from(120000);
  if (buffering) {
    return api.Playback.buffering(
      trackId: _trackId,
      positionMs: position,
      durationMs: duration,
    );
  }
  if (paused) {
    return api.Playback.paused(
      trackId: _trackId,
      positionMs: position,
      durationMs: duration,
    );
  }
  return api.Playback.playing(
    trackId: _trackId,
    positionMs: position,
    durationMs: duration,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late TestApi native;
  late BackendController backend;
  late MusicNavigation navigation;

  setUpAll(() async {
    final loader = FontLoader('packages/kiyora_ui/Noto Sans');
    for (final weight in ['Regular', 'Medium', 'Bold']) {
      loader.addFont(
        rootBundle.load('packages/kiyora_ui/fonts/NotoSans-$weight.ttf'),
      );
    }
    await loader.load();
    await (FontLoader(
      'MaterialIcons',
    )..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
  });

  setUp(() {
    native = TestApi();
    RustLib.initMock(api: native);
    backend = BackendController()..session = TestApi.session;
    navigation = MusicNavigation();
    backend.currentTrack.value = content.TrackDetail(
      id: _trackId,
      revision: '1',
      sources: const [],
      metadata: content.Metadata(
        title: 'Psychopathic',
        artist: 'ANGELPLAYA',
        album: 'Psychopathic - Single',
        albumArtist: '',
        durationMs: BigInt.from(120000),
        year: 2023,
        genre: 'Electronic',
        trackNumber: 1,
      trackTotal: 0,
        discNumber: 1,
        bitrate: 0,
        codec: '',
        composer: '',
        comment: '',
        copyright: '',
      publisher: '',
      language: '',
      ),
    );
    backend.queue.value = api.Queue(
      id: 'queue',
      revision: BigInt.one,
      total: BigInt.one,
      currentTrackId: _trackId,
      shuffle: false,
      repeat: api.Repeat.off,
    );
    native.playbackState = _playback();
    backend.playback.value = native.playbackState;
  });

  tearDown(() async {
    navigation.dispose();
    await backend.close();
    RustLib.dispose();
  });

  Future<void> mount(WidgetTester tester, Size size, double scale) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: kiyoraTheme(Brightness.dark),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: FullscreenPlayer(
          backend: backend,
          navigation: navigation,
          openQueue: () {},
          openLyrics: () {},
        ),
      ),
    );
    await tester.pump();
  }

  Map<String, Rect> geometry(WidgetTester tester, {bool times = true}) => {
    'artwork': tester.getRect(find.byType(CurrentTrackArtwork)),
    'title': tester.getRect(find.text('Psychopathic')),
    'artist': tester.getRect(find.text('ANGELPLAYA')),
    'album': tester.getRect(find.text('Psychopathic - Single')),
    'favorite': tester.getRect(find.byTooltip('Добавить в любимые')),
    'waveform': tester.getRect(find.byType(ObsidianWaveformTrack)),
    if (times)
      'elapsed': tester.getRect(find.byKey(const ValueKey('playback-elapsed'))),
    if (times)
      'remaining': tester.getRect(
        find.byKey(const ValueKey('playback-duration')),
      ),
    'play': tester.getRect(find.byKey(_playButton)),
    'previous': tester.getRect(find.byTooltip('Предыдущая композиция')),
    'next': tester.getRect(find.byTooltip('Следующая композиция')),
    'shuffle': tester.getRect(find.byTooltip('Перемешать')),
    'repeat': tester.getRect(find.byTooltip('Включить повтор очереди')),
    'actions': tester.getRect(find.byType(AdaptiveActionBar)),
  };

  Finder spinner() => find.descendant(
    of: find.byKey(_playButton),
    matching: find.byType(CircularProgressIndicator),
  );

  for (final width in [320.0, 360.0, 393.0, 412.0, 1280.0]) {
    for (final scale in [1.0, 1.15, 1.3, 1.5]) {
      testWidgets('player keeps geometry at $width dp / $scale', (
        tester,
      ) async {
        final semantics = tester.ensureSemantics();
        try {
          await mount(tester, Size(width, width > 600 ? 800 : 852), scale);
          final initial = geometry(tester);
          final capture = width == 393 && scale == 1;
          if (capture) {
            await expectLater(
              find.byType(FullscreenPlayer),
              matchesGoldenFile('goldens/player-seek-before.png'),
            );
          }
          for (var cycle = 0; cycle < 3; cycle++) {
            backend.playback.value = _playback(buffering: true);
            await tester.pump();
            expect(geometry(tester), initial);
            expect(find.text('Буферизация…'), findsNothing);
            expect(spinner(), findsOneWidget);
            expect(find.bySemanticsLabel('Буферизация. Пауза'), findsWidgets);
            await tester.pump(const Duration(milliseconds: 250));
            expect(geometry(tester), initial);
            if (capture && cycle == 0) {
              await expectLater(
                find.byType(FullscreenPlayer),
                matchesGoldenFile('goldens/player-seek-buffering.png'),
              );
            }
            backend.playback.value = _playback();
            await tester.pump();
            expect(geometry(tester), initial);
            await tester.pump(const Duration(milliseconds: 250));
            expect(spinner(), findsNothing);
            expect(geometry(tester), initial);
            if (capture && cycle == 0) {
              await expectLater(
                find.byType(FullscreenPlayer),
                matchesGoldenFile('goldens/player-seek-after.png'),
              );
            }
            backend.playback.value = _playback(paused: true);
            await tester.pump();
            expect(geometry(tester), initial);
          }
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
        } finally {
          semantics.dispose();
        }
      });
    }
  }

  testWidgets('rapid seeks and slow buffering preserve controls and pause', (
    tester,
  ) async {
    await mount(tester, const Size(393, 852), 1);
    final initial = geometry(tester, times: false);
    final slider = find.byType(Slider);
    final bounds = tester.getRect(slider);
    final gate = Completer<api.Playback>();
    native.controlGate = gate;
    for (final fraction in [.2, .8, .4]) {
      await tester.tapAt(
        Offset(bounds.left + bounds.width * fraction, bounds.center.dy),
      );
      await tester.pump();
    }
    expect(native.controls, hasLength(1));
    backend.playback.value = _playback(buffering: true);
    await tester.pump(const Duration(seconds: 4));
    expect(geometry(tester, times: false), initial);
    expect(spinner(), findsOneWidget);
    await tester.tap(find.byKey(_playButton));
    await tester.pump();
    gate.complete(_playback(buffering: true));
    await tester.pump();
    await tester.pump();
    expect(native.controls.whereType<api.Transport_Seek>(), hasLength(3));
    expect(native.controls.last, const api.Transport.pause());
    native.controlGate = null;
    backend.playback.value = _playback();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(geometry(tester, times: false), initial);
    expect(spinner(), findsNothing);
    backend.playback.value = const api.Playback.failed(
      trackId: _trackId,
      code: 'network',
    );
    await tester.pump();
    expect(find.text('Не удалось воспроизвести композицию'), findsOneWidget);
    expect(spinner(), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
