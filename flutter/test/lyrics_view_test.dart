import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/api/auth.dart' as auth;
import 'package:kiyora/core/bridge/generated/api/content.dart' as content;
import 'package:kiyora/core/bridge/generated/api/music_intelligence.dart' as mi;
import 'package:kiyora/core/state/music_data_preferences.dart';
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/core/theme/kiyora_theme.dart';
import 'package:kiyora/features/lyrics/lyrics_view.dart';

import 'backend_controller_test.dart' show TestApi;

class LyricsApi extends TestApi {
  final candidateReads =
      <(String, Completer<List<mi.ExternalLyricsCandidate>>)>[];
  final parsed = <(String, String)>[];
  @override
  Future<mi.MusicIntelligenceStatus>
  crateApiMusicIntelligenceMusicIntelligenceStatus({
    required String sessionId,
  }) async => const mi.MusicIntelligenceStatus(
    configured: true,
    enabled: true,
    settings: mi.MusicIntelligenceSettings(
      lrclib: true,
      musicBrainz: false,
      coverArtArchive: false,
      wikidata: false,
      wikimedia: false,
    ),
  );
  @override
  Future<List<mi.ExternalLyricsCandidate>>
  crateApiMusicIntelligenceLookupExternalLyricsCandidates({
    required String sessionId,
    required String trackId,
    required mi.LookupPriority priority,
  }) {
    final reply = Completer<List<mi.ExternalLyricsCandidate>>();
    candidateReads.add((trackId, reply));
    return reply.future;
  }

  @override
  Future<content.Lyrics> crateApiContentParseLyrics({
    required String text,
    required String format,
  }) async {
    parsed.add((text, format));
    return content.Lyrics(
      lines: [
        content.LyricLine(
          text: text,
          startMs: format == 'lrc' ? BigInt.from(3420) : null,
        ),
      ],
    );
  }

  final reads = <(String, Completer<content.Lyrics?>)>[];
  final seeks = <api.Transport>[];
  int embeddedReads = 0;
  @override
  Future<content.Lyrics?> crateApiContentEmbeddedLyrics({
    required String sessionId,
    required String trackId,
    required auth.Operation operation,
  }) async {
    embeddedReads++;
    return const content.Lyrics(
      lines: [content.LyricLine(text: 'Original embedded text')],
    );
  }

  @override
  Future<content.Lyrics?> crateApiContentLyrics({
    required String sessionId,
    required String trackId,
    required auth.Operation operation,
  }) {
    final reply = Completer<content.Lyrics?>();
    reads.add((trackId, reply));
    return reply.future;
  }

  @override
  Future<api.Playback> crateApiControl({
    required String sessionId,
    required api.Transport action,
  }) async {
    seeks.add(action);
    return playbackState;
  }
}

void main() {
  late LyricsApi native;
  late BackendController backend;
  setUp(() {
    native = LyricsApi();
    RustLib.initMock(api: native);
    backend = BackendController()..session = TestApi.session;
  });
  tearDown(() async {
    await backend.close();
    RustLib.dispose();
  });
  void play(String id) {
    native.playbackState = api.Playback.playing(
      trackId: id,
      positionMs: BigInt.zero,
      durationMs: BigInt.from(10000),
    );
    backend.playback.value = native.playbackState;
  }

  Widget page({
    MusicDataPreferences preferences = const MusicDataPreferences(),
  }) => MaterialApp(
    theme: kiyoraTheme(Brightness.dark),
    home: Scaffold(
      body: LyricsView(backend: backend, musicData: preferences),
    ),
  );
  content.Lyrics lyrics(String text, {bool timed = false}) => content.Lyrics(
    lines: [
      content.LyricLine(text: text, startMs: timed ? BigInt.from(1000) : null),
    ],
  );

  mi.ExternalLyricsCandidate candidate(String id, {bool timed = false}) =>
      mi.ExternalLyricsCandidate(
        id: id,
        title: 'Song $id',
        artist: 'Artist',
        album: 'Album $id',
        durationMs: BigInt.from(10000),
        lyrics: mi.ExternalLyrics(
          plain: timed ? null : 'Plain $id',
          synced: timed ? '[00:03.42]Timed $id' : null,
          instrumental: false,
          source: mi.EnrichmentSource(
            provider: 'LRCLIB',
            url: 'https://lrclib.net/api/get/$id',
            attribution: 'LRCLIB',
          ),
        ),
      );

  testWidgets('provider opt-out blocks manual candidate lookup', (
    tester,
  ) async {
    play('one');
    await tester.pumpWidget(
      page(
        preferences: const MusicDataPreferences(
          disabledProviders: {MusicDataProvider.lrclib},
        ),
      ),
    );
    await tester.pump();
    native.reads.single.$2.complete(null);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Найти текст автоматически'));
    await tester.pumpAndSettle();
    expect(native.candidateReads, isEmpty);
    expect(find.textContaining('LRCLIB отключён'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('same-track profile switch clears old candidate response', (
    tester,
  ) async {
    play('one');
    await tester.pumpWidget(page());
    await tester.pump();
    native.reads.single.$2.complete(null);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Найти текст автоматически'));
    await tester.pump();
    backend.session = const api.Session(
      profileId: 'second',
      sessionId: 'second-session',
    );
    backend.clearError();
    await tester.pump();
    expect(native.reads, hasLength(2));
    native.reads.last.$2.complete(lyrics('New profile text'));
    native.candidateReads.single.$2.complete([candidate('1')]);
    await tester.pumpAndSettle();
    expect(find.text('Song 1'), findsNothing);
    expect(find.text('New profile text'), findsOneWidget);
    expect(native.parsed, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'manual search waits for actual candidate selection and plain stays untimed',
    (tester) async {
      play('one');
      await tester.pumpWidget(page());
      await tester.pump();
      native.reads.single.$2.complete(null);
      await tester.pumpAndSettle();
      expect(native.candidateReads, isEmpty);
      await tester.tap(find.text('Найти текст автоматически'));
      await tester.pump();
      native.candidateReads.single.$2.complete([
        candidate('1', timed: true),
        candidate('2'),
      ]);
      await tester.pumpAndSettle();
      expect(find.text('Song 1'), findsOneWidget);
      expect(find.text('Song 2'), findsOneWidget);
      expect(native.parsed, isEmpty);
      await tester.tap(find.text('Song 2'));
      await tester.pumpAndSettle();
      expect(native.parsed, [('Plain 2', 'plain')]);
      expect(find.text('Plain 2'), findsOneWidget);
      await tester.tap(find.text('Plain 2'));
      expect(native.seeks, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('stale candidate reply after switching song is ignored', (
    tester,
  ) async {
    play('one');
    await tester.pumpWidget(page());
    await tester.pump();
    native.reads.single.$2.complete(null);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Найти текст автоматически'));
    await tester.pump();
    play('two');
    await tester.pump();
    native.reads.last.$2.complete(lyrics('Current song'));
    native.candidateReads.single.$2.complete([candidate('1')]);
    await tester.pumpAndSettle();
    expect(find.text('Song 1'), findsNothing);
    expect(find.text('Current song'), findsOneWidget);
    expect(native.parsed, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'library changes refresh lyrics without changing the playing track',
    (tester) async {
      play('one');
      await tester.pumpWidget(page());
      await tester.pump();
      native.reads.single.$2.complete(null);
      await tester.pumpAndSettle();
      expect(find.text('Для этой композиции пока нет текста'), findsOneWidget);
      backend.libraryRevision.value++;
      await tester.pump();
      expect(native.reads.length, 2);
      native.reads.last.$2.complete(lyrics('Now available'));
      await tester.pumpAndSettle();
      expect(find.text('Now available'), findsOneWidget);
      expect(find.text('Для этой композиции пока нет текста'), findsNothing);
      await tester.tap(find.text('Now available'));
      expect(native.seeks, isEmpty, reason: 'plain lyrics must not seek');
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'late lyrics from a previous track cannot overwrite the current song',
    (tester) async {
      play('one');
      await tester.pumpWidget(page());
      await tester.pump();
      play('two');
      await tester.pump();
      native.reads.last.$2.complete(lyrics('Second', timed: true));
      await tester.pumpAndSettle();
      native.reads.first.$2.complete(lyrics('First'));
      await tester.pumpAndSettle();
      expect(find.text('Second'), findsOneWidget);
      expect(find.text('First'), findsNothing);
      await tester.tap(find.text('Second'));
      await tester.pumpAndSettle();
      expect(
        native.seeks.single,
        api.Transport.seek(milliseconds: BigInt.from(1000)),
      );
      backend.playback.value = const api.Playback.idle();
      await tester.pumpAndSettle();
      expect(find.text('Second'), findsNothing);
      expect(
        find.text('Включите композицию, чтобы увидеть текст'),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('timed lyrics preserve gaps, duplicate cues and plain rows', (
    tester,
  ) async {
    play('one');
    await tester.pumpWidget(page());
    await tester.pump();

    content.LyricLine cue(String text, int start, [int? end]) =>
        content.LyricLine(
          text: text,
          startMs: BigInt.from(start),
          endMs: end == null ? null : BigInt.from(end),
        );

    native.reads.single.$2.complete(
      content.Lyrics(
        lines: [
          cue('Later cue', 4000),
          cue('First cue', 1000),
          const content.LyricLine(text: 'Untimed note'),
          cue('Duplicate cue', 1000, 2000),
        ],
      ),
    );
    await tester.pumpAndSettle();

    bool selected(String text) => tester
        .widgetList<Semantics>(
          find.ancestor(of: find.text(text), matching: find.byType(Semantics)),
        )
        .any((node) => node.properties.selected == true);

    Future<void> position(int ms) async {
      native.playbackState = api.Playback.paused(
        trackId: 'one',
        positionMs: BigInt.from(ms),
        durationMs: BigInt.from(10000),
      );
      backend.playback.value = native.playbackState;
      await tester.pumpAndSettle();
    }

    expect(selected('First cue'), isFalse);
    expect(selected('Duplicate cue'), isFalse);
    await position(1000);
    expect(selected('First cue'), isFalse);
    expect(selected('Duplicate cue'), isTrue);
    await position(2000);
    expect(selected('Duplicate cue'), isFalse);
    await position(4000);
    expect(selected('Later cue'), isTrue);
    await position(1000);
    expect(selected('Duplicate cue'), isTrue);

    await tester.tap(find.text('Untimed note'));
    expect(native.seeks, isEmpty);
    await tester.tap(find.text('Later cue'));
    await tester.pumpAndSettle();
    expect(
      native.seeks.single,
      api.Transport.seek(milliseconds: BigInt.from(4000)),
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'a failed read can be retried and a disposed panel ignores late replies',
    (tester) async {
      play('one');
      await tester.pumpWidget(page());
      await tester.pump();
      native.reads.single.$2.completeError(StateError('offline'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Не удалось загрузить текст. Повторить'));
      await tester.pump();
      expect(native.reads.length, 2);
      await tester.pumpWidget(const SizedBox.shrink());
      native.reads.last.$2.complete(lyrics('Late'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('embedded lyrics are read only after an explicit request', (
    tester,
  ) async {
    play('old-import');
    await tester.pumpWidget(page());
    await tester.pump();
    native.reads.single.$2.complete(null);
    await tester.pumpAndSettle();
    expect(native.embeddedReads, 0);
    await tester.tap(find.text('Проверить текст в аудиофайле'));
    await tester.pumpAndSettle();
    expect(native.embeddedReads, 1);
    expect(find.text('Original embedded text'), findsOneWidget);
    expect(find.text('Оригинальный текст из тегов аудиофайла'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
