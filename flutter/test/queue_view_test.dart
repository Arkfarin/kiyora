import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/api/content.dart' as content;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/features/queue/queue_view.dart';
import 'package:kiyora/core/theme/kiyora_theme.dart';

import 'backend_controller_test.dart' show TestApi;

class QueueApi extends TestApi {
  final reads = <Completer<api.QueuePage>>[];
  final edits = <api.QueueEdit>[];

  @override
  Future<api.QueuePage> crateApiQueue({
    required String sessionId,
    required int offset,
    required int limit,
  }) {
    final pending = Completer<api.QueuePage>();
    reads.add(pending);
    return pending.future;
  }

  @override
  Future<content.TrackDetail?> crateApiContentTrack({
    required String sessionId,
    required String trackId,
  }) async => null;

  @override
  Future<api.Queue> crateApiEditQueue({
    required String sessionId,
    required String queueId,
    required BigInt revision,
    required api.QueueEdit edit,
  }) async {
    edits.add(edit);
    return queue(revision.toInt());
  }
}

api.Queue queue(int revision) => api.Queue(
  id: 'queue',
  revision: BigInt.from(revision),
  total: BigInt.one,
  shuffle: false,
  repeat: api.Repeat.off,
);

api.QueuePage page(int revision) => api.QueuePage(
  queue: queue(revision),
  offset: 0,
  trackIds: ['track-$revision'],
  details: [null],
);

void main() {
  late QueueApi native;
  late BackendController backend;
  setUp(() {
    native = QueueApi();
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

  testWidgets('compact queue preserves row actions at large text scale', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    backend.queue.value = queue(1);
    await tester.pumpWidget(
      MaterialApp(
        theme: kiyoraTheme(Brightness.dark),
        home: Scaffold(
          body: MediaQuery(
            data: const MediaQueryData(
              size: Size(320, 740),
              textScaler: TextScaler.linear(1.8),
            ),
            child: QueueView(backend: backend),
          ),
        ),
      ),
    );
    native.reads.single.complete(page(1));
    await tester.pumpAndSettle();
    expect(find.text('Композиция недоступна'), findsOneWidget);
    expect(find.byTooltip('Перетащить'), findsOneWidget);
    await tester.tap(find.text('Композиция недоступна'));
    await tester.pumpAndSettle();
    expect(native.edits, [const api.QueueEdit.jump(index: 0)]);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('late page cannot roll back a newer queue revision', (
    tester,
  ) async {
    backend.queue.value = queue(1);
    await tester.pumpWidget(view());
    expect(native.reads.length, 1);
    backend.queue.value = queue(2);
    await tester.pump();
    expect(native.reads.length, 2);
    native.reads[1].complete(page(2));
    await tester.pumpAndSettle();
    native.reads[0].complete(page(1));
    await tester.pumpAndSettle();
    expect(backend.queue.value, queue(2));
    expect(native.reads.length, 2);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('disposed queue cannot publish a late page', (tester) async {
    backend.queue.value = queue(1);
    await tester.pumpWidget(view());
    await tester.pumpWidget(const SizedBox.shrink());
    native.reads.single.complete(page(2));
    await tester.pumpAndSettle();
    expect(backend.queue.value, queue(1));
  });

  testWidgets('a row action cannot edit a different queue revision', (
    tester,
  ) async {
    backend.queue.value = queue(1);
    await tester.pumpWidget(view());
    native.reads.single.complete(page(1));
    await tester.pumpAndSettle();
    final oldMenu = tester.widget<PopupMenuButton<String>>(
      find.byType(PopupMenuButton<String>),
    );
    backend.queue.value = queue(2);
    oldMenu.onSelected!('remove');
    await tester.pump();
    native.reads.last.complete(page(2));
    await tester.pumpAndSettle();
    expect(native.edits, isEmpty);
    final menu = tester.widget<PopupMenuButton<String>>(
      find.byType(PopupMenuButton<String>),
    );
    menu.onSelected!('remove');
    await tester.pumpAndSettle();
    expect(native.edits, [const api.QueueEdit.remove(index: 0)]);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
