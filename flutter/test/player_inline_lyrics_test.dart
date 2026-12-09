import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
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

void main() {
  late LyricsApi native;
  late BackendController backend;
  late MusicNavigation navigation;

  setUp(() {
    native = LyricsApi();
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
    bool reduceMotion = false,
    MusicDataPreferences musicData = const MusicDataPreferences(),
    String? cacheDirectory,
  }) => MaterialApp(
    theme: kiyoraTheme(Brightness.dark),
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(disableAnimations: reduceMotion),
      child: child!,
    ),
    home: FullscreenPlayer(
      backend: backend,
      navigation: navigation,
      openQueue: () {},
      openLyrics: () => fail('Lyrics must stay inside the artwork area'),
      musicData: musicData,
      cacheDirectory: cacheDirectory,
    ),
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
