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

class Native extends TestApi {
  final calls = <(String, String, List<String>)>[];
  int allocated = 0;
  int count = 70;
  final handles = <TestOperation>[];
  late Future<offline.BatchDownloadResult> Function(List<String>) respond;
  @override
  Future<String> crateApiNewOperationId() async => 'batch-${++allocated}';
  @override
  Future<auth.Operation> crateApiAuthOperationNew() async {
    final op = TestOperation();
    handles.add(op);
    return op;
  }

  @override
  Future<List<api.Track>> crateApiLibrary({
    required String sessionId,
    String? query,
    required int offset,
    required int limit,
  }) async => [
    for (var i = 0; i < count; i++)
      api.Track(
        id: 't$i',
        revision: '1',
        title: 'Song $i',
        artist: 'A',
        album: '',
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
  Future<offline.BatchDownloadResult> crateApiOfflineDownloadMany({
    required String sessionId,
    required String batchId,
    required List<String> trackIds,
    required auth.Operation operation,
  }) async {
    calls.add((sessionId, batchId, List.of(trackIds)));
    return respond(trackIds);
  }
}

offline.BatchDownloadRow ok(String id) => offline.BatchDownloadRow(
  trackId: id,
  download: offline.Download(
    id: 'd$id',
    trackId: id,
    state: offline.Availability.queued,
    bytesDownloaded: BigInt.zero,
    pinned: true,
  ),
);
offline.BatchDownloadResult all(List<String> ids) =>
    offline.BatchDownloadResult(
      rows: ids.map(ok).toList(),
      accepted: ids.length,
    );
Future<BackendController> mount(WidgetTester t, Native n) async {
  RustLib.initMock(api: n);
  final b = BackendController()
    ..session = const api.Session(profileId: 'p', sessionId: 's', vaultId: 'v');
  final nav = MusicNavigation();
  addTearDown(() async {
    await b.close();
    nav.dispose();
    RustLib.dispose();
  });
  await t.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: LibraryView(
          backend: b,
          navigation: nav,
          location: const MusicLocation(Destination.library),
        ),
      ),
    ),
  );
  await t.pumpAndSettle();
  await t.tap(find.text('Выбрать композиции'));
  await t.pumpAndSettle();
  await t.tap(find.text('Выбрать загруженные строки'));
  await t.pumpAndSettle();
  return b;
}

void main() {
  testWidgets(
    'partial backpressure and truncated reply retain same ID and only remaining tracks across refresh',
    (t) async {
      final n = Native();
      n.respond = (ids) async => offline.BatchDownloadResult(
        rows: [
          ok(ids[0]),
          offline.BatchDownloadRow(trackId: ids[1], errorCode: 'Backpressure'),
          offline.BatchDownloadRow(trackId: ids[2], errorCode: 'MissingTrack'),
        ],
        accepted: 1,
      );
      final b = await mount(t, n);
      await t.tap(find.byTooltip('Скачать выбранные'));
      await t.pumpAndSettle();
      expect(n.calls.single.$3.length, 64);
      expect(find.textContaining('Ожидают подтверждения: 68'), findsOneWidget);
      b.libraryRevision.value++;
      await t.pumpAndSettle();
      n.respond = (ids) async => all(ids);
      await t.tap(find.text('Повторить оставшиеся загрузки'));
      await t.pumpAndSettle();
      expect(n.calls.length, 3);
      expect(n.allocated, 1);
      expect(n.calls.map((c) => c.$2).toSet(), {'batch-1'});
      expect(n.calls[1].$3, [
        for (var i = 1; i < 66; i++)
          if (i != 2) 't$i',
      ]);
      expect(n.calls[2].$3, ['t66', 't67', 't68', 't69']);
      expect(
        find.textContaining('Принято: 69. Не добавлено: 1'),
        findsOneWidget,
      );
      expect(n.trackReads, isEmpty);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets('lost response retries identical request, no second allocation', (
    t,
  ) async {
    final n = Native()..count = 4;
    n.respond = (ids) async => throw StateError('lost response');
    await mount(t, n);
    await t.tap(find.byTooltip('Скачать выбранные'));
    await t.pumpAndSettle();
    expect(find.textContaining('Ожидают подтверждения: 4'), findsOneWidget);
    n.respond = (ids) async => all(ids);
    await t.tap(find.text('Повторить оставшиеся загрузки'));
    await t.pumpAndSettle();
    expect(n.calls.length, 2);
    expect(n.calls[0].$2, n.calls[1].$2);
    expect(n.calls[0].$3, n.calls[1].$3);
    expect(n.allocated, 1);
    await t.pumpWidget(const SizedBox.shrink());
  });
  testWidgets(
    'profile switch cancels handle and prevents subsequent chunk or retry',
    (t) async {
      final n = Native();
      final gate = Completer<offline.BatchDownloadResult>();
      n.respond = (_) => gate.future;
      final b = await mount(t, n);
      await t.tap(find.byTooltip('Скачать выбранные'));
      await t.pump();
      expect(n.calls.length, 1);
      b.session = const api.Session(
        profileId: 'p',
        sessionId: 's',
        vaultId: 'other',
      );
      b.notifyListeners();
      await t.pump();
      expect(n.handles.last.cancelled, isTrue);
      gate.complete(all(n.calls.single.$3));
      await t.pumpAndSettle();
      expect(n.calls.length, 1);
      expect(find.text('Повторить оставшиеся загрузки'), findsNothing);
      expect(find.textContaining('Принято:'), findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
}
