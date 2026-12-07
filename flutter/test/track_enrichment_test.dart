import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api/content.dart' as content;
import 'package:kiyora/core/bridge/generated/api/music_intelligence.dart' as mi;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/core/state/music_data_preferences.dart';
import 'package:kiyora/core/state/music_data_scope.dart';
import 'package:kiyora/core/theme/kiyora_theme.dart';
import 'package:kiyora/features/library/track_details.dart';
import 'package:kiyora/features/library/track_enrichment.dart';

import 'backend_controller_test.dart' show TestApi;

class _EnrichmentApi extends TestApi {
  final artistRequests = <(String, String, mi.LookupPriority)>[];
  final coverRequests = <(String, String, mi.LookupPriority)>[];
  final recordingRequests = <(String, String, mi.LookupPriority)>[];
  Completer<mi.ExternalArtist?>? pendingArtist;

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
    return null;
  }

  @override
  Future<mi.ExternalRecording?>
  crateApiMusicIntelligenceLookupExternalRecording({
    required String sessionId,
    required String trackId,
    required mi.LookupPriority priority,
  }) async {
    recordingRequests.add((sessionId, trackId, priority));
    return null;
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
    discNumber: 0,
    bitrate: 320,
    codec: 'MP3',
    composer: '',
    comment: '',
    copyright: '',
  ),
);

void main() {
  late _EnrichmentApi native;
  late BackendController backend;

  setUp(() {
    native = _EnrichmentApi();
    RustLib.initMock(api: native);
    backend = BackendController()..session = TestApi.session;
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
      expect(native.artistRequests, isEmpty);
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
}
