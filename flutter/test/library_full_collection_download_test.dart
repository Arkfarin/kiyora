import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/api/auth.dart' as auth;
import 'package:kiyora/core/bridge/generated/api/offline.dart' as offline;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/routing/navigation.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/features/library/library_view.dart';

import 'backend_controller_test.dart' show TestApi, TestOperation;

const _session = api.Session(
  profileId: 'profile-1',
  sessionId: 'session-1',
  vaultId: 'vault-1',
);

offline.BatchDownloadRow _accepted(String id) => offline.BatchDownloadRow(
  trackId: id,
  download: offline.Download(
    id: 'job-$id',
    trackId: id,
    state: offline.Availability.queued,
    bytesDownloaded: BigInt.zero,
    pinned: true,
  ),
);

class _Native extends TestApi {
  int allocated = 0;
  final handles = <TestOperation>[];
  final selections = <offline.DownloadCollection>[];
  final batches = <(String, String, String, String, List<String>)>[];
  late Future<offline.CollectionDownloadSelection> Function() select;
  late Future<offline.BatchDownloadResult> Function(List<String>) admit;

  offline.CollectionDownloadSelection selection({int count = 70}) =>
      offline.CollectionDownloadSelection(
        sessionId: _session.sessionId,
        profileId: _session.profileId,
        vaultId: _session.vaultId!,
        projectionCursor: '17',
        occurrenceCount: count + 2,
        trackIds: [for (var i = 0; i < count; i++) 'song-$i'],
      );

  @override
  Future<String> crateApiNewOperationId() async => 'batch-${++allocated}';

  @override
  Future<auth.Operation> crateApiAuthOperationNew() async {
    final handle = TestOperation();
    handles.add(handle);
    return handle;
  }

  @override
  Future<List<api.Track>> crateApiLibrary({
    required String sessionId,
    String? query,
    required int offset,
    required int limit,
  }) async => [
    for (var i = 0; i < 4; i++)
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
    selections.add(collection);
    return select();
  }

  @override
  Future<offline.BatchDownloadResult> crateApiOfflineDownloadCollectionBatch({
    required String sessionId,
    required String profileId,
    required String vaultId,
    required String batchId,
    required List<String> trackIds,
    required auth.Operation operation,
  }) async {
    batches.add((sessionId, profileId, vaultId, batchId, List.of(trackIds)));
    return admit(trackIds);
  }
}

Future<BackendController> _mount(WidgetTester tester, _Native native) async {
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
  return backend;
}

void main() {
  testWidgets(
    'complete collection admissions include rows outside loaded page',
    (tester) async {
      final native = _Native();
      native.select = () async => native.selection();
      native.admit = (ids) async => offline.BatchDownloadResult(
        rows: ids.map(_accepted).toList(),
        accepted: ids.length,
      );
      await _mount(tester, native);
      expect(find.text('Song 69'), findsNothing);
      await tester.tap(find.text('Скачать всю коллекцию'));
      await tester.pumpAndSettle();
      expect(native.selections, hasLength(1));
      expect(native.batches, hasLength(2));
      expect(native.batches.map((batch) => batch.$5.length), [64, 6]);
      expect(native.batches.expand((batch) => batch.$5).toSet(), hasLength(70));
      expect(native.batches.map((batch) => batch.$4).toSet(), {'batch-1'});
      expect(
        native.batches.every(
          (batch) =>
              batch.$1 == _session.sessionId &&
              batch.$2 == _session.profileId &&
              batch.$3 == _session.vaultId,
        ),
        isTrue,
      );
      expect(native.allocated, 1);
      expect(
        find.textContaining('Полная коллекция: 72 позиций.'),
        findsOneWidget,
      );
      expect(find.textContaining('Принято: 70.'), findsOneWidget);
      expect(native.trackReads, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'backpressure repeats same batch ID with remaining collection IDs',
    (tester) async {
      final native = _Native();
      native.select = () async => native.selection();
      var first = true;
      native.admit = (ids) async {
        if (first) {
          first = false;
          return offline.BatchDownloadResult(
            rows: [
              _accepted(ids.first),
              offline.BatchDownloadRow(
                trackId: ids[1],
                errorCode: 'Backpressure',
              ),
            ],
            accepted: 1,
          );
        }
        return offline.BatchDownloadResult(
          rows: ids.map(_accepted).toList(),
          accepted: ids.length,
        );
      };
      await _mount(tester, native);
      await tester.tap(find.text('Скачать всю коллекцию'));
      await tester.pumpAndSettle();
      expect(native.batches, hasLength(1));
      expect(find.textContaining('Ожидают подтверждения: 69'), findsOneWidget);
      await tester.tap(find.text('Повторить оставшиеся загрузки'));
      await tester.pumpAndSettle();
      expect(native.batches, hasLength(3));
      expect(native.batches[1].$5.first, 'song-1');
      expect(native.batches[2].$5.last, 'song-69');
      expect(native.batches.map((batch) => batch.$4).toSet(), {'batch-1'});
      expect(native.allocated, 1);
      expect(find.textContaining('Принято: 70.'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('ambiguous profile rebind cannot blindly retry collection', (
    tester,
  ) async {
    final native = _Native();
    native.select = () async => native.selection(count: 3);
    native.admit = (ids) async => offline.BatchDownloadResult(
      rows: [
        _accepted(ids.first),
        offline.BatchDownloadRow(trackId: ids[1], errorCode: 'ProfileChanged'),
      ],
      accepted: 1,
    );
    await _mount(tester, native);
    await tester.tap(find.text('Скачать всю коллекцию'));
    await tester.pumpAndSettle();
    expect(native.batches, hasLength(1));
    expect(find.textContaining('Ожидают подтверждения: 2'), findsOneWidget);
    expect(
      find.textContaining('Профиль или хранилище изменились'),
      findsOneWidget,
    );
    expect(find.text('Повторить оставшиеся загрузки'), findsNothing);
    expect(find.text('Не повторять'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'collection binding conflict disables repeat until reconciliation',
    (tester) async {
      final native = _Native();
      native.select = () async => native.selection(count: 3);
      native.admit = (_) async => throw const api.BridgeError(
        code: 'Conflict',
        message: 'Vault binding changed',
        retryable: false,
      );
      await _mount(tester, native);
      await tester.tap(find.text('Скачать всю коллекцию'));
      await tester.pumpAndSettle();
      expect(native.batches, hasLength(1));
      expect(find.textContaining('Ожидают подтверждения: 3'), findsOneWidget);
      expect(find.text('Повторить оставшиеся загрузки'), findsNothing);
      expect(find.text('Не повторять'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('profile switch cancels pending whole-collection lookup', (
    tester,
  ) async {
    final native = _Native();
    final gate = Completer<offline.CollectionDownloadSelection>();
    native.select = () => gate.future;
    native.admit = (_) =>
        throw StateError('must not admit for switched profile');
    final backend = await _mount(tester, native);
    await tester.tap(find.text('Скачать всю коллекцию'));
    await tester.pump();
    expect(native.selections, hasLength(1));
    backend.session = const api.Session(
      profileId: 'profile-2',
      sessionId: 'session-2',
      vaultId: 'vault-2',
    );
    backend.notifyListeners();
    await tester.pump();
    expect(native.handles.last.cancelled, isTrue);
    gate.complete(native.selection());
    await tester.pumpAndSettle();
    expect(native.batches, isEmpty);
    expect(find.text('Повторить оставшиеся загрузки'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'library refresh during lookup discards snapshot without stuck retry',
    (tester) async {
      final native = _Native();
      final gate = Completer<offline.CollectionDownloadSelection>();
      native.select = () => gate.future;
      native.admit = (_) =>
          throw StateError('stale selection must not be admitted');
      final backend = await _mount(tester, native);
      await tester.tap(find.text('Скачать всю коллекцию'));
      await tester.pump();
      expect(native.selections, hasLength(1));
      backend.libraryRevision.value++;
      // The in-flight selection deliberately keeps a progress indicator alive.
      // pumpAndSettle cannot complete until the native reply is delivered.
      await tester.pump();
      gate.complete(native.selection());
      await tester.pumpAndSettle();
      expect(native.batches, isEmpty);
      expect(find.textContaining('Коллекция изменилась'), findsOneWidget);
      expect(find.text('Повторить оставшиеся загрузки'), findsNothing);
      expect(find.text('Скачать всю коллекцию'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('cached-only filter cannot broaden to whole-library download', (
    tester,
  ) async {
    final native = _Native();
    native.select = () async => native.selection();
    native.admit = (ids) async => offline.BatchDownloadResult(
      rows: ids.map(_accepted).toList(),
      accepted: ids.length,
    );
    await _mount(tester, native);
    await tester.ensureVisible(find.text('Скачанные'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Скачанные'));
    await tester.pumpAndSettle();
    expect(find.text('Скачать всю коллекцию'), findsNothing);
    expect(native.batches, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
