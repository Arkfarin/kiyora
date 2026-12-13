import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora_ui/kiyora_ui.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/api/content.dart' as content;
import 'package:kiyora/core/bridge/generated/api/jobs.dart' as jobs;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/features/imports/import_duplicate_dialog.dart';
import 'package:kiyora/features/imports/import_selection.dart';

import 'import_editor_test.dart' show EditorApi;
import 'import_selection_test.dart' show MemoryDraftStore;

class _MissingCandidateApi extends EditorApi {
  bool existingUnavailable = false;

  @override
  Future<content.TrackDetail?> crateApiContentTrack({
    required String sessionId,
    required String trackId,
  }) async =>
      trackId == 'deleted' || (trackId == 'existing' && existingUnavailable)
      ? null
      : super.crateApiContentTrack(sessionId: sessionId, trackId: trackId);
}

void main() {
  testWidgets(
    'confirmation uses the surviving candidate shown in the selector',
    (tester) async {
      final native = _MissingCandidateApi();
      RustLib.initMock(api: native);
      final backend = BackendController()
        ..session = const api.Session(
          profileId: 'profile',
          sessionId: 'session',
          vaultId: 'vault',
        );
      final selection = ImportSelection(backend, store: MemoryDraftStore());
      addTearDown(() async {
        selection.dispose();
        await backend.close();
        RustLib.dispose();
      });
      await selection.select(['/one.flac']);
      await selection.prepare(selection.files.single);
      native.duplicate = true;
      final draft = selection.drafts.single;
      await selection.submit(draft);
      draft.review = jobs.ImportReview(
        title: 'Original',
        artist: 'Artist',
        album: '',
        sizeBytes: BigInt.one,
        duplicateTrackIds: ['deleted', 'existing'],
        possibleDuplicateTrackIds: [],
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) =>
                      ImportDuplicateDialog(selection: selection, draft: draft),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<ObsidianSelect<String>>(find.byType(ObsidianSelect<String>))
            .value,
        'existing',
      );
      // The selected track disappears after the dialog loads its candidates.
      // localMutation catches the error and completes normally.
      native.existingUnavailable = true;
      await tester.tap(find.text('Обновить метаданные'));
      await tester.pumpAndSettle();
      expect(find.byType(ImportDuplicateDialog), findsOneWidget);
      expect(find.text('Не удалось выполнить действие'), findsOneWidget);
      expect(native.metadataUpdates, isEmpty);
      expect(draft.duplicateDecision, isNull);
      expect(draft.duplicateOperationId, isNull);
      // A transient lookup failure must leave the original choice retryable.
      native.existingUnavailable = false;
      await tester.tap(find.text('Обновить метаданные'));
      await tester.pumpAndSettle();
      expect(find.byType(ImportDuplicateDialog), findsNothing);
      expect(native.metadataUpdates, hasLength(1));
      expect(draft.duplicateTrackId, 'existing');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
