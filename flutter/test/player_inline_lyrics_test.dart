import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora_ui/kiyora_ui.dart' show ObsidianWaveformTrack;
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/api/auth.dart' as auth;
import 'package:kiyora/core/bridge/generated/api/content.dart' as content;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/routing/navigation.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/core/state/music_data_preferences.dart';
import 'package:kiyora/core/theme/kiyora_theme.dart';
import 'package:kiyora/features/lyrics/lyrics_view.dart';
import 'package:kiyora/features/player/player.dart';

import 'lyrics_view_test.dart' show LyricsApi;
import 'backend_controller_test.dart' show TestApi;

class _WaveformApi extends LyricsApi {
  int waveformReads = 0;
  Float32List? waveform;

  @override
  Future<Float32List?> crateApiContentCachedWaveform({
    required String sessionId,
    required String trackId,
    required auth.Operation operation,
  }) async {
    waveformReads++;
    return waveform;
  }
}

void main() {
  late _WaveformApi native;
  late BackendController backend;
  late MusicNavigation navigation;

  setUp(() {
    native = _WaveformApi();
    RustLib.initMock(api: native);
    backend = BackendController()..session = TestApi.session;
    navigation = MusicNavigation();
    native.playbackState = api.Playback.playing(
      trackId: 'track-one',
      positionMs: BigInt.zero,
      durationMs: BigInt.from(120000),
    );
    backend.playback.value = native.playbackState;
  });

  tearDown(() async {
    navigation.dispose();
    await backend.close();
    RustLib.dispose();
  });

  Widget page({
    bool visible = true,
    bool reduceMotion = false,
    MusicDataPreferences musicData = const MusicDataPreferences(),
    String? cacheDirectory,
  }) => MaterialApp(
    theme: kiyoraTheme(Brightness.dark),
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(disableAnimations: reduceMotion),
      child: child!,
    ),
    home: TickerMode(
      enabled: visible,
      child: FullscreenPlayer(
        backend: backend,
        navigation: navigation,
        openQueue: () {},
        openLyrics: () => fail('Lyrics must stay inside the artwork area'),
        musicData: musicData,
        cacheDirectory: cacheDirectory,
      ),
    ),
  );

  void setWaveformTrack() {
    backend.currentTrack.value = content.TrackDetail(
      id: 'track-one',
      revision: 'revision-1',
      sources: [const content.Source(id: 'local-source')],
      metadata: content.Metadata(
        title: 'Track',
        artist: 'Artist',
        album: '',
        albumArtist: '',
        durationMs: BigInt.from(120000),
        year: 0,
        genre: '',
        trackNumber: 0,
      trackTotal: 0,
        discNumber: 0,
        bitrate: 0,
        codec: '',
        composer: '',
        comment: '',
        copyright: '',
      publisher: '',
      language: '',
      ),
    );
  }

  testWidgets(
    'hidden player ignores unrelated download waveform notifications',
    (tester) async {
      setWaveformTrack();
      await tester.pumpWidget(page());
      await tester.pump();
      expect(native.waveformReads, 1);

      await tester.pumpWidget(page(visible: false));
      for (var i = 0; i < 3; i++) {
        backend.jobRevision.value++;
        await tester.pump(const Duration(seconds: 1));
        await tester.pump();
      }
      expect(native.waveformReads, 1);

      await tester.pumpWidget(page());
      await tester.pump();
      expect(native.waveformReads, 2, reason: 'visible player catches up once');

      backend.jobRevision.value++;
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(
        native.waveformReads,
        3,
        reason: 'visible retry still discovers waveform',
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('covered player route suspends waveform refresh until uncover', (
    tester,
  ) async {
    setWaveformTrack();
    await tester.pumpWidget(page());
    await tester.pump();
    expect(native.waveformReads, 1);

    final navigator = Navigator.of(
      tester.element(find.byType(FullscreenPlayer)),
    );
    navigator.push<void>(
      MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('Cover')),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    for (var i = 0; i < 3; i++) {
      backend.jobRevision.value++;
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
    }
    expect(native.waveformReads, 1);

    navigator.pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(native.waveformReads, 2);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'visible waveform adopts cached samples once a download finishes',
    (tester) async {
      setWaveformTrack();
      await tester.pumpWidget(page());
      await tester.pump();
      expect(native.waveformReads, 1);
      expect(
        tester
            .widget<ObsidianWaveformTrack>(find.byType(ObsidianWaveformTrack))
            .samples,
        isEmpty,
      );

      native.waveform = Float32List.fromList([0.125, 0.5, 0.25]);
      backend.jobRevision.value++;
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(native.waveformReads, 2);
      expect(
        tester
            .widget<ObsidianWaveformTrack>(find.byType(ObsidianWaveformTrack))
            .samples,
        [0.125, 0.5, 0.25],
      );

      backend.jobRevision.value++;
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(native.waveformReads, 2, reason: 'ready waveform is cached in UI');
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('rapid taps reverse the inline lyrics transition in place', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(page());
    final toggle = find.byKey(const ValueKey('player-lyrics-toggle'));
    expect(find.byType(LyricsView), findsNothing);
    final baselineOverlays = tester
        .widgetList<Overlay>(find.byType(Overlay))
        .length;
    final baselineTransient = tester.binding.transientCallbackCount;

    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pump(const Duration(milliseconds: 30));
    expect(find.byType(LyricsView), findsOneWidget);
    expect(native.reads, hasLength(1));

    // Forty interruptions before the initial provider request finishes must
    // reuse the same artwork/lyrics layers without accumulating outgoing
    // elements, pending providers or transient route overlays.
    for (var i = 0; i < 40; i++) {
      await tester.tap(toggle);
      await tester.pump(Duration(milliseconds: i.isEven ? 8 : 13));
    }
    expect(find.byType(LyricsView), findsOneWidget);
    expect(find.text('Обложка'), findsOneWidget);
    expect(native.reads, hasLength(1), reason: 'toggles must not refetch');
    expect(
      tester.widgetList<Overlay>(find.byType(Overlay)),
      hasLength(baselineOverlays),
    );

    native.reads.single.$2.complete(
      const content.Lyrics(
        lines: [content.LyricLine(text: 'Inline source line')],
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Inline source line'), findsOneWidget);
    // The playing view can have a legitimate active ticker, but interrupted
    // transitions must not leave dozens of separately scheduled callbacks.
    expect(
      tester.binding.transientCallbackCount,
      lessThanOrEqualTo(baselineTransient + 1),
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('reduced motion updates the lyrics layer immediately', (
    tester,
  ) async {
    await tester.pumpWidget(page(reduceMotion: true));
    final toggle = find.byKey(const ValueKey('player-lyrics-toggle'));
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pump();
    final lyrics = find.byKey(const ValueKey('player-inline-lyrics'));
    expect(lyrics, findsOneWidget);
    final opacity = tester.widget<AnimatedOpacity>(
      find.ancestor(of: lyrics, matching: find.byType(AnimatedOpacity)).first,
    );
    expect(opacity.duration, Duration.zero);
    expect(opacity.opacity, 1);
    await tester.tap(toggle);
    await tester.pump();
    expect(
      tester
          .widget<AnimatedOpacity>(
            find
                .ancestor(of: lyrics, matching: find.byType(AnimatedOpacity))
                .first,
          )
          .opacity,
      0,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('inline view receives the caller privacy policy and cache path', (
    tester,
  ) async {
    const policy = MusicDataPreferences(
      autoLyrics: true,
      disabledProviders: {MusicDataProvider.lrclib},
    );
    await tester.pumpWidget(
      page(musicData: policy, cacheDirectory: '/local-lyrics-cache'),
    );
    final toggle = find.byKey(const ValueKey('player-lyrics-toggle'));
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pump();
    final view = tester.widget<LyricsView>(find.byType(LyricsView));
    expect(identical(view.musicData, policy), isTrue);
    expect(view.cacheDirectory, '/local-lyrics-cache');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('short artwork slot can scroll empty lyrics recovery actions', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 500);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(page());
    final toggle = find.byKey(const ValueKey('player-lyrics-toggle'));
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pump();
    native.reads.single.$2.complete(null);
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('Для этой композиции пока нет текста'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
