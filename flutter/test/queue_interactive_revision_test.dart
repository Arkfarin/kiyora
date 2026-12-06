import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/features/queue/queue_view.dart';

import 'backend_controller_test.dart' show TestApi;
import 'queue_view_test.dart' show QueueApi, queue, page;

void main() {
  testWidgets('queued occurrence edit cannot use a later queue revision', (
    tester,
  ) async {
    final native = QueueApi();
    RustLib.initMock(api: native);
    final backend = BackendController()..session = TestApi.session;
    addTearDown(() async {
      await backend.close();
      RustLib.dispose();
    });
    backend.queue.value = queue(1);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: QueueView(backend: backend)),
      ),
    );
    native.reads.single.complete(page(1));
    await tester.pumpAndSettle();

    final blocker = Completer<api.Queue>();
    final first = backend.playContext((_) => blocker.future);
    final menu = tester.widget<PopupMenuButton<String>>(
      find.byType(PopupMenuButton<String>),
    );
    menu.onSelected!('remove');
    expect(native.edits, isEmpty);
    blocker.complete(queue(2));
    await first;
    await tester.pump();
    native.reads.last.complete(page(2));
    await tester.pumpAndSettle();
    expect(native.edits, isEmpty);
    expect(backend.queue.value, queue(2));

    final fresh = tester.widget<PopupMenuButton<String>>(
      find.byType(PopupMenuButton<String>),
    );
    fresh.onSelected!('remove');
    await tester.pumpAndSettle();
    expect(native.edits, [const api.QueueEdit.remove(index: 0)]);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
