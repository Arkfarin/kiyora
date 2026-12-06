import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/features/queue/queue_view.dart';

import 'backend_controller_test.dart' show TestApi;

class _PageRequest {
  _PageRequest(this.session, this.offset, this.limit);
  final String session;
  final int offset;
  final int limit;
  final reply = Completer<api.QueuePage>();
}

class _QueueTestApi extends TestApi {
  final reads = <_PageRequest>[];
  final edits = <api.QueueEdit>[];

  @override
  Future<api.QueuePage> crateApiQueue({
    required String sessionId,
    required int offset,
    required int limit,
  }) {
    final request = _PageRequest(sessionId, offset, limit);
    reads.add(request);
    return request.reply.future;
  }

  @override
  Future<api.Queue> crateApiEditQueue({
    required String sessionId,
    required String queueId,
    required BigInt revision,
    required api.QueueEdit edit,
  }) async {
    edits.add(edit);
    return _queue(revision.toInt(), 100000);
  }
}

api.Queue _queue(int revision, int total) => api.Queue(
  id: 'queue',
  revision: BigInt.from(revision),
  total: BigInt.from(total),
  shuffle: false,
  repeat: api.Repeat.off,
);

api.QueuePage _page({
  required int revision,
  required int total,
  required List<String> ids,
}) => api.QueuePage(
  queue: _queue(revision, total),
  offset: 0,
  trackIds: ids,
  details: List.filled(ids.length, null),
);

void main() {
  late _QueueTestApi native;
  late BackendController backend;
  setUp(() {
    native = _QueueTestApi();
    RustLib.initMock(api: native);
    backend = BackendController()..session = TestApi.session;
  });
  tearDown(() async {
    await backend.close();
    RustLib.dispose();
  });

  Widget view() => MaterialApp(
    home: Scaffold(body: QueueView(backend: backend)),
  );

  testWidgets('100k queue is independent of its first page and duplicate IDs', (
    tester,
  ) async {
    backend.queue.value = _queue(1, 100000);
    await tester.pumpWidget(view());
    expect(native.reads, hasLength(1));
    expect(native.reads.single.offset, 0);
    expect(native.reads.single.limit, 80);
    final ids = List.generate(
      80,
      (index) => index < 2 ? 'same-track' : 'track-$index',
    );
    native.reads.single.reply.complete(
      _page(revision: 1, total: 100000, ids: ids),
    );
    await tester.pumpAndSettle();
    expect(find.text('Всего: 100000'), findsOneWidget);
    expect(find.text('Добавьте музыку в очередь'), findsNothing);
    // Two occurrences of the same logical song have separate queue indices.
    final second = tester.widget<PopupMenuButton<String>>(
      find.byType(PopupMenuButton<String>).at(1),
    );
    second.onSelected!('remove');
    await tester.pumpAndSettle();
    expect(native.edits, [const api.QueueEdit.remove(index: 1)]);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('profile switch fences the late page of the previous session', (
    tester,
  ) async {
    backend.queue.value = _queue(1, 1);
    await tester.pumpWidget(view());
    final old = native.reads.single;
    backend.session = const api.Session(
      profileId: 'other',
      sessionId: 'second-session',
    );
    backend.queue.value = _queue(2, 1);
    await tester.pump();
    expect(native.reads, hasLength(2));
    expect(native.reads.last.session, 'second-session');
    native.reads.last.reply.complete(
      _page(revision: 2, total: 1, ids: ['new-track']),
    );
    await tester.pumpAndSettle();
    old.reply.complete(_page(revision: 1, total: 1, ids: ['old-track']));
    await tester.pumpAndSettle();
    expect(backend.queue.value, _queue(2, 1));
    expect(native.reads, hasLength(2));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'incomplete backend page is an error and retry keeps full queue',
    (tester) async {
      backend.queue.value = _queue(1, 100);
      await tester.pumpWidget(view());
      native.reads.single.reply.complete(
        _page(revision: 1, total: 100, ids: ['first']),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Не удалось загрузить очередь. Повторить'),
        findsOneWidget,
      );
      expect(find.text('Добавьте музыку в очередь'), findsNothing);
      await tester.tap(find.text('Не удалось загрузить очередь. Повторить'));
      await tester.pump();
      expect(native.reads, hasLength(2));
      native.reads.last.reply.complete(
        _page(
          revision: 1,
          total: 100,
          ids: List.generate(80, (index) => 'track-$index'),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Не удалось загрузить очередь. Повторить'),
        findsNothing,
      );
      expect(find.text('Всего: 100'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
