import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora_ui/kiyora_ui.dart';
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/features/imports/import_bulk_editor.dart';
import 'package:kiyora/features/imports/import_draft.dart';
import 'package:kiyora/features/imports/import_selection.dart';

import 'backend_controller_test.dart' show TestApi;
import 'import_selection_test.dart' show ImportApi, MemoryDraftStore;

class _PendingCoverSelection extends ImportSelection {
  _PendingCoverSelection(super.backend) : super(store: MemoryDraftStore());
  final gate = Completer<void>();
  @override
  Future<void> loadArtworkMany(
    Iterable<ImportDraft> drafts,
    Future<Uint8List?> Function() read,
  ) => backend.action(() => gate.future);
}

void main() {
  testWidgets('bulk edits remain available after a pending cover operation', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    RustLib.initMock(api: ImportApi());
    final backend = BackendController()..session = TestApi.session;
    final selection = _PendingCoverSelection(backend);
    addTearDown(() async {
      selection.dispose();
      await backend.close();
      RustLib.dispose();
    });
    await selection.select(['/one.flac', '/two.flac']);
    for (final file in selection.files.toList()) {
      await selection.prepare(file);
    }
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) => ImportBulkEditor(
                  selection: selection,
                  drafts: selection.drafts,
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(Checkbox).first);
    await tester.pump();
    await tester.enterText(find.byType(ObsidianField).first, 'Shared title');
    await tester.tap(find.text('Установить общую обложку'));
    await tester.pump();
    final apply = find.widgetWithText(ObsidianButton, 'Применить');
    expect(tester.widget<ObsidianButton>(apply).onPressed, isNull);
    expect(
      tester
          .widget<ObsidianButton>(
            find.widgetWithText(ObsidianButton, 'Закрыть'),
          )
          .onPressed,
      isNull,
    );
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.byType(ImportBulkEditor), findsOneWidget);
    selection.gate.complete();
    await tester.pumpAndSettle();
    await tester.tap(apply);
    await tester.pumpAndSettle();
    expect(selection.drafts.map((d) => d.fields['title']), [
      'Shared title',
      'Shared title',
    ]);
    expect(selection.drafts.map((d) => d.fields['artist']), ['', '']);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 300));
  });
}
