import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api/content.dart' as content;
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/api/music_intelligence.dart' as mi;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/core/state/enrichment_cache.dart';
import 'package:kiyora/core/state/music_data_preferences.dart';
import 'package:kiyora/core/state/music_data_scope.dart';
import 'package:kiyora/core/theme/kiyora_theme.dart';
import 'package:kiyora/features/library/track_details.dart';
import 'package:kiyora/features/library/track_enrichment.dart';

import 'backend_controller_test.dart' show TestApi;
import 'enrichment_cache_test.dart' as fixture;

class _EnrichmentApi extends TestApi {
  final artistRequests = <(String, String, mi.LookupPriority)>[];
  final coverRequests = <(String, String, mi.LookupPriority)>[];
  final recordingRequests = <(String, String, mi.LookupPriority)>[];
  Completer<mi.ExternalArtist?>? pendingArtist;
  mi.ExternalArtwork? artworkResult;
  mi.ExternalRecording? recordingResult;
  content.TrackDetail? resolvedTrack;

  @override
  Future<content.TrackDetail?> crateApiContentTrack({
    required String sessionId,
    required String trackId,
  }) async => resolvedTrack;

  @override
  Future<mi.ExternalArtist?> crateApiMusicIntelligenceLookupExternalArtist({
    required String sessionId,
    required String trackId,
    required mi.LookupPriority priority,
  }) async {
    artistRequests.add((sessionId, trackId, priority));
    return pendingArtist == null ? null : await pendingArtist!.future;
  }

  @override
  Future<mi.ExternalArtwork?> crateApiMusicIntelligenceLookupExternalCover({
    required String sessionId,
    required String trackId,
    required mi.LookupPriority priority,
  }) async {
    coverRequests.add((sessionId, trackId, priority));
    return artworkResult;
  }

  @override
  Future<mi.ExternalRecording?>
  crateApiMusicIntelligenceLookupExternalRecording({
    required String sessionId,
    required String trackId,
    required mi.LookupPriority priority,
  }) async {
    recordingRequests.add((sessionId, trackId, priority));
    return recordingResult;
  }
}

class _EnrichmentBackend extends BackendController {
  void replaceSession(api.Session next) {
    session = next;
    notifyListeners();
  }
}

content.TrackDetail _track(String id) => content.TrackDetail(
  id: id,
  revision: 'r1',
  sources: [],
  metadata: content.Metadata(
    title: 'Local track $id',
    artist: 'Local artist',
    album: 'Local album',
    albumArtist: '',
    durationMs: BigInt.from(123000),
    year: 2024,
    genre: '',
    trackNumber: 0,
      trackTotal: 0,
    discNumber: 0,
    bitrate: 320,
    codec: 'MP3',
    composer: '',
    comment: '',
    copyright: '',
      publisher: '',
      language: '',
  ),
);

void main() {
  late _EnrichmentApi native;
  late _EnrichmentBackend backend;

  setUp(() {
    native = _EnrichmentApi();
    RustLib.initMock(api: native);
    backend = _EnrichmentBackend()..session = TestApi.session;
  });

  tearDown(() async {
    await backend.close();
    RustLib.dispose();
  });

  Widget page({
    MusicDataPreferences? preferences,
    bool modal = false,
    String id = 'one',
  }) {
    final detail = _track(id);
    Widget body = modal
        ? Builder(
            builder: (context) => TextButton(
              onPressed: () => showTrackDetailsSheet(context, backend, detail),
              child: const Text('Open details'),
            ),
          )
        : SingleChildScrollView(
            child: TrackDetails(
              backend: backend,
              track: detail,
              showArtwork: false,
            ),
          );
    if (preferences != null) {
      // Intentionally below Navigator: the sheet must capture this scope.
      body = MusicDataScope(preferences: preferences, child: body);
    }
    return MaterialApp(
      theme: kiyoraTheme(Brightness.dark),
      home: Scaffold(body: body),
    );
  }

  for (final modal in [false, true]) {
    for (final scoped in [false, true]) {
      testWidgets(
        '${modal ? 'sheet' : 'panel'}: ${scoped ? 'opt-ins off' : 'no scope'} keeps local metadata and makes zero remote calls',
        (tester) async {
          await tester.pumpWidget(
            page(
              modal: modal,
              preferences: scoped ? const MusicDataPreferences() : null,
            ),
          );
          if (modal) await tester.tap(find.text('Open details'));
          await tester.pumpAndSettle();
          expect(find.text('Local track one'), findsOneWidget);
          expect(find.text('Local artist'), findsWidgets);
          expect(find.text('Local album'), findsWidgets);
          expect(native.artistRequests, isEmpty);
          expect(native.coverRequests, isEmpty);
          expect(native.recordingRequests, isEmpty);
          expect(find.text('Об исполнителе'), findsNothing);
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }
  }

  testWidgets(
    'modal preserves opt-in scope below Navigator and only requests enabled enrichment',
    (tester) async {
      await tester.pumpWidget(
        page(
          modal: true,
          preferences: const MusicDataPreferences(extraInfo: true),
        ),
      );
      expect(native.artistRequests, isEmpty);
      await tester.tap(find.text('Open details'));
      await tester.pumpAndSettle();
      expect(native.recordingRequests, [
        (TestApi.session.sessionId, 'one', mi.LookupPriority.page),
      ]);
      expect(native.artistRequests, [
        (TestApi.session.sessionId, 'one', mi.LookupPriority.page),
      ]);
      expect(native.coverRequests, isEmpty);
      expect(find.text('Local track one'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'disabled provider suppresses opted-in artist and cover requests',
    (tester) async {
      await tester.pumpWidget(
        page(
          preferences: const MusicDataPreferences(
            artistPhotos: true,
            extraInfo: true,
            albumArt: true,
            disabledProviders: {MusicDataProvider.musicBrainz},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(native.artistRequests, isEmpty);
      expect(native.coverRequests, isEmpty);
      expect(native.recordingRequests, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('late artist response cannot replace local data after opt-out', (
    tester,
  ) async {
    native.pendingArtist = Completer<mi.ExternalArtist?>();
    await tester.pumpWidget(
      page(preferences: const MusicDataPreferences(artistPhotos: true)),
    );
    await tester.pump();
    expect(native.artistRequests, hasLength(1));
    await tester.pumpWidget(page(preferences: const MusicDataPreferences()));
    native.pendingArtist!.complete(
      const mi.ExternalArtist(
        name: 'External artist',
        source: mi.EnrichmentSource(
          provider: 'mock',
          url: '',
          attribution: 'Mock',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('External artist'), findsNothing);
    expect(find.text('Local track one'), findsOneWidget);
    expect(native.artistRequests, hasLength(1));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'opt-in off on rejects the old response even with the same request key',
    (tester) async {
      const enabled = MusicDataPreferences(artistPhotos: true);
      const disabled = MusicDataPreferences();
      const source = mi.EnrichmentSource(
        provider: 'mock',
        url: '',
        attribution: 'Mock',
      );
      final old = Completer<mi.ExternalArtist?>();
      final fresh = Completer<mi.ExternalArtist?>();
      native.pendingArtist = old;
      await tester.pumpWidget(page(preferences: enabled));
      await tester.pump();
      expect(native.artistRequests, hasLength(1));

      // Observe the actual old future as well as the rendered UI: FutureBuilder
      // alone ignores obsolete futures even without the production epoch fence.
      final builder = tester.widget<FutureBuilder<dynamic>>(
        find.descendant(
          of: find.byType(TrackEnrichment),
          matching: find.byWidgetPredicate(
            (widget) => widget is FutureBuilder<dynamic>,
          ),
        ),
      );
      Object? oldResult = Object();
      var oldCompleted = false;
      unawaited(
        builder.future!.then((value) {
          oldResult = value;
          oldCompleted = true;
        }),
      );

      await tester.pumpWidget(page(preferences: disabled));
      native.pendingArtist = fresh;
      await tester.pumpWidget(page(preferences: enabled));
      await tester.pump();
      expect(native.artistRequests, hasLength(2));
      expect(native.artistRequests.first, native.artistRequests.last);

      old.complete(
        const mi.ExternalArtist(name: 'Obsolete artist', source: source),
      );
      await tester.pump();
      expect(oldCompleted, isTrue);
      expect(
        oldResult,
        isNull,
        reason: 'Equal request keys must not revive obsolete results',
      );
      expect(find.text('Obsolete artist'), findsNothing);
      expect(find.text('Local track one'), findsOneWidget);

      fresh.complete(
        const mi.ExternalArtist(name: 'Fresh artist', source: source),
      );
      await tester.pumpAndSettle();
      expect(find.text('Fresh artist'), findsOneWidget);
      expect(find.text('Obsolete artist'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  const persistentPrefs = MusicDataPreferences(
    artistPhotos: true,
    albumArt: true,
    extraInfo: true,
  );
  api.Session persistentSession(
    String session, {
    String profile = fixture.profile,
  }) => api.Session(
    profileId: profile,
    sessionId: session,
    vaultId: fixture.vault,
  );

  Widget persistentPage(
    Directory root,
    content.TrackDetail track, {
    MusicDataPreferences preferences = persistentPrefs,
  }) => MaterialApp(
    theme: kiyoraTheme(Brightness.dark),
    home: Scaffold(
      body: MusicDataScope(
        preferences: preferences,
        cacheDirectory: root.path,
        child: SingleChildScrollView(
          child: TrackEnrichment(backend: backend, track: track),
        ),
      ),
    ),
  );

  // File I/O and native image decoding run in the real event loop, not the
  // widget test's fake clock. Give each step a bounded real-time opportunity.
  Future<void> until(WidgetTester tester, bool Function() predicate) async {
    for (var attempt = 0; attempt < 100; attempt++) {
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      await tester.pump();
      if (predicate()) return;
    }
    fail('Enrichment did not reach expected state');
  }

  testWidgets(
    'persisted artist, recording and cover are restored without Rust HTTP after new session',
    (tester) async {
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('kiyora-enrichment-widget-'),
      ))!;
      addTearDown(() => root.delete(recursive: true));
      final track = fixture.detail();
      final image = (await tester.runAsync(() => fixture.png()))!;
      backend.replaceSession(persistentSession('before-restart'));
      native.resolvedTrack = track;
      native.pendingArtist = Completer<mi.ExternalArtist?>()
        ..complete(fixture.artistWith(image));
      native.artworkResult = mi.ExternalArtwork(
        bytes: image,
        mime: 'image/png',
        source: fixture.coverSource,
      );
      native.recordingResult = fixture.recording;
      await tester.pumpWidget(persistentPage(root, track));
      await until(
        tester,
        () => find
            .text('Обложка альбома из внешнего источника')
            .evaluate()
            .isNotEmpty,
      );
      expect(find.text('Международный каталог'), findsOneWidget);
      expect(find.text('Открыть источник'), findsNWidgets(3));
      expect(find.text('Открыть лицензию изображения'), findsOneWidget);
      expect(
        find.text('Изображение: Public photographer · CC BY-SA 4.0'),
        findsOneWidget,
      );
      expect(native.artistRequests, hasLength(1));
      expect(native.coverRequests, hasLength(1));
      expect(native.recordingRequests, hasLength(1));

      await tester.pumpWidget(const SizedBox.shrink());
      backend.replaceSession(persistentSession('after-restart'));
      native.pendingArtist = null;
      native.artworkResult = null;
      native.recordingResult = null;
      await tester.pumpWidget(persistentPage(root, track));
      await until(
        tester,
        () => find
            .text('Обложка альбома из внешнего источника')
            .evaluate()
            .isNotEmpty,
      );
      expect(find.text('Matched recording'), findsOneWidget);
      expect(find.text('Matched performer'), findsWidgets);
      expect(find.text('Открыть источник'), findsNWidgets(3));
      expect(native.artistRequests, hasLength(1));
      expect(native.coverRequests, hasLength(1));
      expect(native.recordingRequests, hasLength(1));

      await tester.pumpWidget(
        persistentPage(root, track, preferences: const MusicDataPreferences()),
      );
      await tester.pump();
      expect(find.text('Matched recording'), findsNothing);
      expect(find.text('Об исполнителе'), findsNothing);
      expect(find.text('Обложка альбома из внешнего источника'), findsNothing);
      expect(native.artistRequests, hasLength(1));
      expect(native.coverRequests, hasLength(1));
      expect(native.recordingRequests, hasLength(1));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'partial cache only requests missing categories and rejects a changed Rust query',
    (tester) async {
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('kiyora-enrichment-partial-'),
      ))!;
      addTearDown(() => root.delete(recursive: true));
      final track = fixture.detail();
      await tester.runAsync(
        () => EnrichmentCacheStore(
          directory: root.path,
          profileId: fixture.profile,
        ).put(fixture.key(), CachedEnrichment(recording: fixture.recording)),
      );
      backend.replaceSession(persistentSession('partial'));
      native.resolvedTrack = track;
      await tester.pumpWidget(persistentPage(root, track));
      await until(
        tester,
        () => find.text('Matched recording').evaluate().isNotEmpty,
      );
      expect(native.artistRequests, hasLength(1));
      expect(native.coverRequests, hasLength(1));
      expect(native.recordingRequests, isEmpty);

      await tester.pumpWidget(const SizedBox.shrink());
      // Optimistic local metadata can change without a new remote revision.
      native.resolvedTrack = fixture.detail(title: 'Changed optimistic title');
      await tester.pumpWidget(persistentPage(root, track));
      await until(
        tester,
        () => find.text('Ищем дополнительные сведения…').evaluate().isEmpty,
      );
      expect(find.text('Matched recording'), findsNothing);
      expect(native.artistRequests, hasLength(1));
      expect(native.coverRequests, hasLength(1));
      expect(native.recordingRequests, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'late Rust result after profile change cannot populate either cache',
    (tester) async {
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp(
          'kiyora-enrichment-profile-switch-',
        ),
      ))!;
      addTearDown(() => root.delete(recursive: true));
      final track = fixture.detail();
      backend.replaceSession(persistentSession('old-profile'));
      native.resolvedTrack = track;
      native.pendingArtist = Completer<mi.ExternalArtist?>();
      await tester.pumpWidget(
        persistentPage(
          root,
          track,
          preferences: const MusicDataPreferences(artistPhotos: true),
        ),
      );
      await until(tester, () => native.artistRequests.length == 1);
      backend.replaceSession(
        persistentSession('new-profile', profile: fixture.otherProfile),
      );
      await tester.pump();
      native.pendingArtist!.complete(fixture.artistWith(null));
      // The old widget is still mounted with the same track; the new profile
      // must not see data associated with the old session or initiate lookup.
      await tester.pump();
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(
          (await EnrichmentCacheStore(
            directory: root.path,
            profileId: fixture.profile,
          ).read(fixture.key())).empty,
          isTrue,
        );
        expect(
          (await EnrichmentCacheStore(
            directory: root.path,
            profileId: fixture.otherProfile,
          ).read(fixture.key())).empty,
          isTrue,
        );
      });
      await tester.pump();
      expect(native.artistRequests, hasLength(1));
      expect(find.text('Matched performer'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
