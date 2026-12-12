import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api/content.dart' as content;
import 'package:kiyora/core/bridge/generated/api/music_intelligence.dart' as mi;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/core/state/music_data_preferences.dart';
import 'package:kiyora/core/state/music_data_scope.dart';
import 'package:kiyora/features/player/external_track_art.dart';

import 'backend_controller_test.dart' show TestApi;

class _ArtworkApi extends TestApi {
  final calls = <(String, String, mi.LookupPriority)>[];

  @override
  Future<mi.ExternalArtwork?> crateApiMusicIntelligenceLookupExternalCover({
    required String sessionId,
    required String trackId,
    required mi.LookupPriority priority,
  }) async {
    calls.add((sessionId, trackId, priority));
    return null;
  }
}

content.TrackDetail _track({String? digest}) => content.TrackDetail(
  id: '11111111-1111-4111-8111-111111111111',
  revision: '1',
  sources: const [],
  metadata: content.Metadata(
    title: 'Original song',
    artist: 'Original artist',
    album: 'Original album',
    albumArtist: '',
    durationMs: BigInt.from(230000),
    year: 2026,
    genre: '',
    trackNumber: 0,
      trackTotal: 0,
    discNumber: 0,
    bitrate: 0,
    codec: 'MP3',
    composer: '',
    comment: '',
    copyright: '',
      publisher: '',
      language: '',
    artworkDigest: digest,
  ),
);

void main() {
  late _ArtworkApi native;
  late BackendController backend;

  setUp(() {
    native = _ArtworkApi();
    RustLib.initMock(api: native);
    backend = BackendController()..session = TestApi.session;
  });

  tearDown(() async {
    await backend.close();
    RustLib.dispose();
  });

  Future<void> pumpArtwork(
    WidgetTester tester,
    MusicDataPreferences prefs, {
    String? digest,
  }) async {
    final detail = _track(digest: digest);
    backend.currentTrack.value = detail;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MusicDataScope(
            preferences: prefs,
            child: CurrentTrackArtwork(
              backend: backend,
              track: detail,
              size: 80,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('current player cover does not contact providers by default', (
    tester,
  ) async {
    await pumpArtwork(tester, const MusicDataPreferences());
    expect(native.calls, isEmpty);
  });

  testWidgets('missing current cover requests only the bounded Rust provider', (
    tester,
  ) async {
    await pumpArtwork(tester, const MusicDataPreferences(albumArt: true));
    expect(native.calls, [
      (
        TestApi.session.sessionId,
        '11111111-1111-4111-8111-111111111111',
        mi.LookupPriority.current,
      ),
    ]);
  });

  testWidgets('embedded art and disabled source suppress external traffic', (
    tester,
  ) async {
    await pumpArtwork(
      tester,
      const MusicDataPreferences(albumArt: true),
      digest: 'valid-cached-digest',
    );
    expect(native.calls, isEmpty);
    await pumpArtwork(
      tester,
      const MusicDataPreferences(
        albumArt: true,
        disabledProviders: {MusicDataProvider.coverArtArchive},
      ),
    );
    expect(native.calls, isEmpty);
  });
}
