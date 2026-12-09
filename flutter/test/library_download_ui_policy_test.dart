import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/api/auth.dart' as auth;
import 'package:kiyora/core/bridge/generated/api/offline.dart' as offline;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/routing/navigation.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/features/library/library_view.dart';

import 'backend_controller_test.dart' show TestApi;

const _session = api.Session(
  profileId: 'profile-1',
  sessionId: 'session-1',
  vaultId: 'vault-1',
);

class _Native extends TestApi {
  var collectionLookups = 0;
  final batches = <List<String>>[];

  @override
  Future<List<api.Track>> crateApiLibrary({
    required String sessionId,
    String? query,
    required int offset,
    required int limit,
  }) async => [
    for (var i = 0; i < 3; i++)
      api.Track(
        id: 'song-$i',
        revision: '1',
        title: 'Song $i',
        artist: 'Artist',
        album: 'Album',
        durationMs: BigInt.zero,
      ),
  ].skip(offset).take(limit).toList();

  @override
  Future<List<bool>> crateApiEditsFavoriteMembership({
    required String sessionId,
    required String setName,
    required List<String> trackIds,
  }) async => List.filled(trackIds.length, false);

  @override
  Future<offline.CollectionDownloadSelection>
  crateApiOfflineDownloadCollectionSelection({
    required String sessionId,
    required offline.DownloadCollection collection,
    required auth.Operation operation,
  }) async {
    collectionLookups++;
    throw StateError('The bulk-download UI path must stay absent');
  }

  @override
  Future<String> crateApiNewOperationId() async => 'selected-batch';

  @override
  Future<offline.BatchDownloadResult> crateApiOfflineDownloadMany({
    required String sessionId,
    required String batchId,
    required List<String> trackIds,
    required auth.Operation operation,
  }) async {
    batches.add(List.of(trackIds));
    return offline.BatchDownloadResult(
      rows: [
        for (final id in trackIds)
          offline.BatchDownloadRow(
            trackId: id,
            download: offline.Download(
              id: 'job-$id',
              trackId: id,
              state: offline.Availability.queued,
              bytesDownloaded: BigInt.zero,
              pinned: true,
            ),
          ),
      ],
      accepted: trackIds.length,
    );
  }
}

void main() {
  testWidgets('library never offers a full collection download', (
    tester,
  ) async {
    final native = _Native();
    RustLib.initMock(api: native);
    final backend = BackendController()..session = _session;
    final navigation = MusicNavigation();
    addTearDown(() async {
      await backend.close();
      navigation.dispose();
      RustLib.dispose();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LibraryView(
            backend: backend,
            navigation: navigation,
            location: const MusicLocation(Destination.library),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Скачать всю коллекцию'), findsNothing);
    expect(find.text('Выбрать композиции'), findsOneWidget);
    expect(native.collectionLookups, 0);

    // Explicitly selected rows retain the supported download workflow.
    await tester.tap(find.text('Выбрать композиции'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Выбрать загруженные строки'));
    await tester.pumpAndSettle();
    expect(find.text('Выбрано: 3'), findsOneWidget);
    await tester.tap(find.byTooltip('Скачать выбранные'));
    await tester.pumpAndSettle();
    expect(native.batches.single, ['song-0', 'song-1', 'song-2']);
    expect(native.collectionLookups, 0);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
