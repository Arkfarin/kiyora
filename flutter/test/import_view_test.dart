import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora_ui/kiyora_ui.dart';
import 'package:kiyora/core/bridge/generated/api/edits.dart' as edits;
import 'package:kiyora/core/bridge/generated/api/auth.dart' as auth;
import 'package:kiyora/core/bridge/generated/api/imports.dart' as imports;
import 'package:kiyora/core/bridge/generated/api/vault.dart' as vault;
import 'package:kiyora/core/bridge/generated/api/jobs.dart' as jobs;
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/features/imports/import_selection.dart';
import 'package:kiyora/features/imports/import_view.dart';

import 'backend_controller_test.dart' show TestApi;
import 'import_editor_test.dart' show EditorApi;
import 'import_selection_test.dart' show MemoryDraftStore;

class _ReviewApi extends EditorApi {
  bool showReview = false;
  int jobReads = 0;
  List<jobs.Job>? largeJobs;
  Completer<List<jobs.Job>>? pendingJobs;
  int? failCommitAt;
  int commitAttempts = 0;

  @override
  Future<imports.ImportResult> crateApiImportsCommit({
    required String sessionId,
    required String previewId,
    required String trackId,
    required String sourceId,
    edits.MetadataEdit? edit,
    required bool writeTags,
    required bool allowDuplicate,
    required auth.Operation operation,
  }) async {
    commitAttempts++;
    if (failCommitAt != null) failCommit = commitAttempts == failCommitAt;
    try {
      return await super.crateApiImportsCommit(
        sessionId: sessionId,
        previewId: previewId,
        trackId: trackId,
        sourceId: sourceId,
        edit: edit,
        writeTags: writeTags,
        allowDuplicate: allowDuplicate,
        operation: operation,
      );
    } finally {
      if (failCommitAt != null) failCommit = false;
    }
  }

  @override
  Future<List<jobs.Job>> crateApiJobsList({required String sessionId}) async {
    jobReads++;
    if (pendingJobs != null) return pendingJobs!.future;
    if (largeJobs != null) return largeJobs!;
    return showReview
        ? [
            jobs.Job(
              id: 'job-1',
              state: jobs.JobState.succeeded,
              completed: BigInt.one,
              total: BigInt.one,
              files: [
                jobs.FileResult(
                  operationId: 'review-1',
                  review: jobs.ImportReview(
                    title: 'Existing song',
                    artist: 'Artist',
                    album: 'Album',
                    sizeBytes: BigInt.from(1200),
                    duplicateTrackIds: ['existing-id'],
                    possibleDuplicateTrackIds: [],
                  ),
                ),
              ],
            ),
          ]
        : super.crateApiJobsList(sessionId: sessionId);
  }
}

void main() {
  late EditorApi native;
  late BackendController backend;
  late ImportSelection selection;
  setUp(() {
    native = _ReviewApi();
    RustLib.initMock(api: native);
    backend = BackendController()..session = TestApi.session;
    selection = ImportSelection(backend, store: MemoryDraftStore());
  });
  tearDown(() async {
    selection.dispose();
    await backend.close();
    RustLib.dispose();
  });
  Widget page() => MaterialApp(
    home: Scaffold(
      body: ImportView(backend: backend, selection: selection),
    ),
  );
  void enableBatchImport() {
    const connected = api.Session(
      profileId: 'profile',
      sessionId: 'session',
      vaultId: 'vault',
    );
    backend.session = connected;
    backend.runtime = const vault.Status(
      session: connected,
      mode: vault.Mode.onlineReady,
    );
  }

  Future<void> click(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pump();
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> revealBatchSummary(WidgetTester tester) async {
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 1400));
    await tester.pumpAndSettle();
  }

  testWidgets('prepared batch imports only selected tracks', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(900, 1400);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    enableBatchImport();
    await selection.select(['/first.flac', '/second.flac']);
    await selection.prepare(selection.files.first);
    await selection.prepare(selection.files.single);
    final firstId = selection.drafts.first.id;
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    expect(find.text('Импортировать все подготовленные (2)'), findsOneWidget);

    final checkbox = find.descendant(
      of: find.byKey(ValueKey('import-editor-$firstId')),
      matching: find.byType(Checkbox),
    );
    await tester.ensureVisible(checkbox);
    await tester.tap(checkbox);
    await tester.pumpAndSettle();
    expect(find.text('Импортировать выбранные (1)'), findsOneWidget);
    await click(tester, find.text('Импортировать выбранные (1)'));
    expect(native.committed, hasLength(1));
    expect(jsonDecode(native.committed.single)['preview'], firstId);
    expect(selection.drafts.first.applied, isTrue);
    expect(selection.drafts.last.applied, isFalse);
    await revealBatchSummary(tester);
    expect(find.textContaining('подтверждено 1'), findsOneWidget);

    await click(tester, find.text('Снять выделение'));
    expect(find.text('Импортировать все подготовленные (1)'), findsOneWidget);
    await click(tester, find.text('Импортировать все подготовленные (1)'));
    expect(native.committed, hasLength(2));
    expect(selection.drafts.last.applied, isTrue);
  });

  testWidgets('batch counts duplicate review and ACK separately', (
    tester,
  ) async {
    enableBatchImport();
    await selection.select(['/duplicate.flac']);
    await selection.prepare(selection.files.single);
    native.duplicate = true;
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    await click(tester, find.text('Импортировать все подготовленные (1)'));
    expect(selection.drafts.single.applied, isFalse);
    await revealBatchSummary(tester);
    expect(find.textContaining('подтверждено 0; дубликатов 1'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('failed middle import does not hide later success', (
    tester,
  ) async {
    enableBatchImport();
    await selection.select(['/one.flac', '/two.flac', '/three.flac']);
    for (final file in selection.files.toList()) {
      await selection.prepare(file);
    }
    (native as _ReviewApi).failCommitAt = 2;
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    await click(tester, find.text('Импортировать все подготовленные (3)'));
    expect(native.committed, hasLength(3));
    expect(selection.drafts[0].applied, isTrue);
    expect(selection.drafts[1].applied, isFalse);
    expect(selection.drafts[1].submissionError, isNotNull);
    expect(selection.drafts[2].applied, isTrue);
    await revealBatchSummary(tester);
    expect(
      find.textContaining(
        'подтверждено 2; дубликатов 0; ожидают подтверждения 0; ошибок 1',
      ),
      findsOneWidget,
    );
    (native as _ReviewApi).failCommitAt = null;
    await click(tester, find.text('Повторить ошибки (1)'));
    expect(native.committed, hasLength(4));
    expect(selection.drafts.every((draft) => draft.applied), isTrue);
    expect(selection.drafts[1].submissionError, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('server ACK is not counted as an imported track', (tester) async {
    enableBatchImport();
    await selection.select(['/one.flac']);
    await selection.prepare(selection.files.single);
    native.state = edits.CommandState.serverAck;
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    await click(tester, find.text('Импортировать все подготовленные (1)'));
    expect(selection.drafts.single.applied, isFalse);
    await revealBatchSummary(tester);
    expect(
      find.textContaining(
        'подтверждено 0; дубликатов 0; ожидают подтверждения 1',
      ),
      findsOneWidget,
    );
    final draft = selection.drafts.single;
    backend.commandResults.value = edits.Command(
      operationId: draft.id,
      entityId: draft.trackId,
      state: edits.CommandState.applied,
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('подтверждено 1; дубликатов 0'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Linux drop stages supported files without submitting import', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    final drop = tester.widget<DropTarget>(find.byType(DropTarget));
    expect(drop.enable, isTrue);
    await tester.runAsync(() async {
      final dir = await Directory.systemTemp.createTemp('kiyora-drop-screen-');
      try {
        final song = await File('${dir.path}/my song.flac').create();
        await File('${dir.path}/notes.txt').create();
        final prepared = Completer<void>();
        void check() {
          if (!prepared.isCompleted &&
              selection.drafts.any((draft) => draft.preview != null)) {
            prepared.complete();
          }
        }

        selection.addListener(check);
        try {
          drop.onDragDone!(
            DropDoneDetails(
              files: [DropItemFile(dir.path), DropItemFile(song.path)],
              localPosition: Offset.zero,
              globalPosition: Offset.zero,
            ),
          );
          await prepared.future.timeout(const Duration(seconds: 3));
        } finally {
          selection.removeListener(check);
        }
      } finally {
        await dir.delete(recursive: true);
      }
    });
    await tester.pumpAndSettle();
    expect(selection.drafts.single.filename, 'my song.flac');
    expect(native.committed, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'prepares selected file and restores edited fields after navigation',
    (tester) async {
      await selection.select(['/one.flac']);
      await tester.pumpWidget(page());
      await tester.pumpAndSettle();
      await click(tester, find.byTooltip('Редактировать перед импортом'));
      expect(selection.files, isEmpty);
      final draft = selection.drafts.single;
      final title = find.byKey(ValueKey('import-${draft.id}-title'));
      await tester.ensureVisible(title);
      await tester.enterText(title, 'My edited song');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpWidget(page());
      await tester.pumpAndSettle();
      await tester.ensureVisible(title);
      expect(
        tester.widget<ObsidianField>(title).controller?.text,
        'My edited song',
      );
      expect(native.committed, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('manual preparation opens the editor for newly prepared files', (
    tester,
  ) async {
    await selection.select(['/one.flac']);
    await selection.restore();
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    expect(find.text('Подготовить метаданные'), findsOneWidget);
    await click(tester, find.text('Подготовить метаданные'));

    final draft = selection.drafts.single;
    expect(find.byKey(ValueKey('import-${draft.id}-title')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('restored drafts are visible without reopening preparation', (
    tester,
  ) async {
    final store = MemoryDraftStore();
    selection.dispose();
    selection = ImportSelection(backend, store: store);
    await selection.select(['/one.flac']);
    await selection.prepare(selection.files.single);
    final id = selection.drafts.single.id;
    await selection.saveDrafts();
    selection.dispose();
    selection = ImportSelection(backend, store: store);

    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    expect(selection.restored, isTrue);
    expect(find.byKey(ValueKey('import-$id-title')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('failed single-file preview keeps retry action visible', (
    tester,
  ) async {
    await selection.select(['/one.flac']);
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    native.failPreview = true;
    await click(tester, find.byTooltip('Редактировать перед импортом'));
    final draft = selection.drafts.single;
    expect(draft.preview, isNull);
    expect(find.text('Повторить подготовку'), findsOneWidget);

    native.failPreview = false;
    await click(tester, find.text('Повторить подготовку'));
    expect(draft.preview, isNotNull);
    expect(find.byKey(ValueKey('import-${draft.id}-title')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('draft editor survives collapse and re-expansion with edits', (
    tester,
  ) async {
    await selection.select(['/one.flac']);
    await selection.prepare(selection.files.single);
    final draft = selection.drafts.single;
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();

    final title = find.byKey(ValueKey('import-${draft.id}-title'));
    final album = find.byKey(ValueKey('import-${draft.id}-album'));
    await tester.ensureVisible(title);
    await tester.enterText(title, 'Edited before collapsing');
    await tester.pumpAndSettle();

    final header = find
        .descendant(
          of: find.byKey(ValueKey('import-editor-${draft.id}')),
          matching: find.byType(ListTile),
        )
        .first;
    Future<void> revealHeader() async {
      for (var i = 0; i < 10; i++) {
        final position = tester.getCenter(header).dy;
        if (position > 90 && position < 510) return;
        await tester.drag(
          find.byType(CustomScrollView),
          Offset(0, position < 90 ? 300 : -300),
        );
        await tester.pumpAndSettle();
      }
    }

    await revealHeader();
    await tester.tap(header);
    await tester.pumpAndSettle();
    expect(draft.fields['title'], 'Edited before collapsing');
    expect(draft.editorExpanded, isFalse);

    // A virtualized editor can be disposed and recreated while collapsed.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    expect(title, findsNothing);
    await revealHeader();
    await tester.tap(header);
    await tester.pumpAndSettle();
    expect(draft.editorExpanded, isTrue);
    await tester.ensureVisible(title);
    expect(
      tester.widget<ObsidianField>(title).controller?.text,
      'Edited before collapsing',
    );
    await tester.ensureVisible(album);
    await tester.enterText(album, 'Album after reopening');
    await tester.pumpAndSettle();
    expect(draft.fields['album'], 'Album after reopening');
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'editing a draft keeps keyboard focus while sibling data changes',
    (tester) async {
      await selection.select(['/first.flac', '/second.flac']);
      await selection.prepare(selection.files.first);
      await selection.prepare(selection.files.single);
      final first = selection.drafts.first;
      final second = selection.drafts.last;
      await tester.pumpWidget(page());
      await tester.pumpAndSettle();
      final title = find.byKey(ValueKey('import-${first.id}-title'));
      await tester.ensureVisible(title);
      await tester.enterText(title, 'Без потери фокуса');
      await tester.pump();
      expect(tester.widget<ObsidianField>(title).focusNode!.hasFocus, isTrue);

      selection.update(second, (draft) => draft.fields['album'] = 'Other');
      await tester.pump();
      expect(tester.widget<ObsidianField>(title).focusNode!.hasFocus, isTrue);
      expect(first.fields['title'], 'Без потери фокуса');
      expect(second.fields['album'], 'Other');

      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('bulk dialog edits only explicitly selected fields', (
    tester,
  ) async {
    await selection.select(['/first.flac', '/second.flac']);
    await selection.prepare(selection.files.first);
    await selection.prepare(selection.files.single);
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    await click(tester, find.text('Выбрать доступные'));
    await click(tester, find.text('Изменить выбранные'));
    final album = find
        .byWidgetPredicate(
          (widget) => widget is ObsidianField && widget.label == 'Альбом',
        )
        .last;
    expect(tester.widget<ObsidianField>(album).enabled, isFalse);
    await tester.tap(
      find
          .descendant(of: find.byType(Dialog), matching: find.byType(Checkbox))
          .at(2),
    );
    await tester.pumpAndSettle();
    expect(tester.widget<ObsidianField>(album).enabled, isTrue);
    await tester.enterText(album, 'Общий альбом');
    await click(tester, find.text('Применить'));
    expect(selection.drafts.map((draft) => draft.fields['album']), [
      'Общий альбом',
      'Общий альбом',
    ]);
    expect(selection.drafts.first.fields['artist'], 'Artist');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('bulk editor validates numbers and can explicitly clear them', (
    tester,
  ) async {
    await selection.select(['/first.flac']);
    await selection.prepare(selection.files.single);
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    await click(tester, find.text('Выбрать доступные'));
    await click(tester, find.text('Изменить выбранные'));
    final year = find
        .byWidgetPredicate(
          (widget) => widget is ObsidianField && widget.label == 'Год',
        )
        .last;
    final enableYear = find.byKey(const ValueKey('bulk-year-enabled'));
    await tester.scrollUntilVisible(
      enableYear,
      100,
      scrollable: find
          .descendant(
            of: find.byType(Dialog),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await click(tester, enableYear);
    await tester.enterText(year, '-42');
    await click(tester, find.text('Применить'));
    expect(find.text('Введите целое число от 0 до 4294967295'), findsOneWidget);
    expect(find.byType(Dialog), findsOneWidget);
    await tester.enterText(year, '');
    await click(tester, find.text('Применить'));
    expect(selection.drafts.single.fields['year'], '0');
    expect(find.byType(Dialog), findsNothing);
    expect(native.committed, isEmpty);
  });

  testWidgets('bulk action does not remain enabled for discarded selection', (
    tester,
  ) async {
    await selection.select(['/one.flac', '/two.flac']);
    await selection.prepare(selection.files.first);
    await selection.prepare(selection.files.single);
    final removed = selection.drafts.first;
    for (final draft in selection.drafts) {
      draft.editorExpanded = false;
    }
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();

    final firstCheckbox = find.descendant(
      of: find.byKey(ValueKey('import-editor-${removed.id}')),
      matching: find.byType(Checkbox),
    );
    await tester.ensureVisible(firstCheckbox);
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -160));
    await tester.pumpAndSettle();
    await tester.tap(firstCheckbox);
    await tester.pumpAndSettle();
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 280));
    await tester.pumpAndSettle();
    final bulk = find.widgetWithText(ObsidianButton, 'Изменить выбранные');
    expect(tester.widget<ObsidianButton>(bulk).onPressed, isNotNull);

    await selection.discard(removed);
    await tester.pumpAndSettle();
    expect(selection.drafts, hasLength(1));
    expect(tester.widget<ObsidianButton>(bulk).onPressed, isNull);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('duplicate decision and server acknowledgement are not success', (
    tester,
  ) async {
    await selection.select(['/one.flac']);
    await selection.prepare(selection.files.single);
    native.duplicate = true;
    native.state = edits.CommandState.serverAck;
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    await click(tester, find.text('Импортировать с изменениями'));
    expect(find.text('Импорт подтверждён'), findsNothing);
    expect(find.text('Импортировать дубликат'), findsOneWidget);
    await click(tester, find.text('Импортировать дубликат'));
    expect(find.text('Импорт подтверждён'), findsNothing);
    final draft = selection.drafts.single;
    expect(
      tester
          .widget<ObsidianField>(
            find.byKey(ValueKey('import-${draft.id}-title')),
          )
          .enabled,
      isFalse,
    );
    backend.commandResults.value = edits.Command(
      operationId: draft.id,
      entityId: draft.trackId,
      state: edits.CommandState.applied,
    );
    await tester.pumpAndSettle();
    expect(find.text('Импорт подтверждён'), findsOneWidget);
    await click(tester, find.byTooltip('Убрать из черновиков'));
    expect(selection.drafts, isEmpty);
    expect(native.discarded, 1);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'duplicate dialog updates existing metadata with explicit target',
    (tester) async {
      await selection.select(['/one.flac']);
      await selection.prepare(selection.files.single);
      native.duplicate = true;
      await selection.submit(selection.drafts.single);
      backend.session = const api.Session(
        profileId: 'profile',
        sessionId: 'session',
        vaultId: 'vault',
      );
      await tester.pumpWidget(page());
      await tester.pumpAndSettle();
      await click(tester, find.text('Изменить существующий трек'));
      expect(find.text('Дубликат в медиатеке'), findsOneWidget);
      expect(find.text('Подтвердить замену аудиофайла'), findsOneWidget);
      await click(tester, find.text('Обновить метаданные'));
      expect(native.metadataUpdates, hasLength(1));
      expect(native.metadataUpdates.single.expectedRevision, '100');
      expect(selection.drafts.single.applied, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('bulk import review gives a recoverable path for duplicates', (
    tester,
  ) async {
    // This job has finished processing files but has not imported its duplicate.
    // Review must remain visible with a way to choose it again for editing.
    (native as _ReviewApi).showReview = true;
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    await click(tester, find.text('Проверка дубликатов'));
    expect(find.text('Обработка завершена'), findsNothing);
    expect(find.text('Existing song'), findsOneWidget);
    expect(find.textContaining('Выберите тот же файл снова'), findsOneWidget);
    expect(
      find.byTooltip('Выбрать файл для проверки дубликата'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('job updates are coalesced while a read is pending', (
    tester,
  ) async {
    final mock = native as _ReviewApi;
    final initial = Completer<List<jobs.Job>>();
    mock.pendingJobs = initial;
    await tester.pumpWidget(page());
    await tester.pump();
    expect(mock.jobReads, 1);
    for (var i = 0; i < 100; i++) backend.jobRevision.value++;
    await tester.pump(const Duration(milliseconds: 300));
    expect(mock.jobReads, 1);
    mock.pendingJobs = null;
    initial.complete([]);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pumpAndSettle();
    expect(mock.jobReads, 2);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('large import jobs build at most one file page', (tester) async {
    final mock = native as _ReviewApi;
    mock.largeJobs = [
      jobs.Job(
        id: 'large-job',
        state: jobs.JobState.succeeded,
        completed: BigInt.from(1000),
        total: BigInt.from(1000),
        files: [
          for (var i = 0; i < 1000; i++)
            jobs.FileResult(operationId: 'file-$i'),
        ],
      ),
    ];
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    expect(find.text('Файл 1'), findsNothing);
    await click(tester, find.text('Обработка завершена'));
    expect(find.text('Файл 1'), findsOneWidget);
    expect(find.text('Файл 25'), findsOneWidget);
    expect(find.text('Файл 26'), findsNothing);
    await click(tester, find.byTooltip('Следующие файлы'));
    expect(find.text('Файл 1'), findsNothing);
    expect(find.text('Файл 26'), findsOneWidget);
    expect(find.text('Файл 50'), findsOneWidget);
    expect(find.text('Файл 51'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('cancelled wait keeps retry request and displays the error', (
    tester,
  ) async {
    await selection.select(['/one.flac']);
    await selection.prepare(selection.files.single);
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    native.pending = Completer<void>();
    native.failCommit = true;
    final submit = find.text('Импортировать с изменениями');
    await tester.ensureVisible(submit);
    await tester.pump();
    await tester.tap(submit);
    // The mocked native request deliberately remains pending.
    await tester.pump();
    await tester.pump();
    await tester.scrollUntilVisible(
      find.text('Отменить ожидание'),
      -400,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pump();
    await tester.tap(find.text('Отменить ожидание'));
    await tester.pump();
    expect(native.operation.cancelled, isTrue);
    native.pending!.complete();
    await tester.pumpAndSettle();
    expect(find.text('Не удалось выполнить действие'), findsOneWidget);
    expect(find.textContaining('commit reply lost'), findsNothing);
    expect(selection.drafts.single.locked, isTrue);
    expect(find.text('Импорт подтверждён'), findsNothing);
    native.failCommit = false;
    await click(tester, find.text('Повторить отправку'));
    expect(native.committed[1], native.committed[0]);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final width in [400.0, 720.0, 1280.0]) {
    testWidgets('editor fields and attachment controls fit width $width', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 720);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await selection.select(['/one.flac']);
      await selection.prepare(selection.files.single);
      await tester.pumpWidget(page());
      await tester.pumpAndSettle();
      final removeCover = find.widgetWithText(ObsidianButton, 'Удалить');
      await tester.ensureVisible(removeCover);
      expect(tester.widget<ObsidianButton>(removeCover).onPressed, isNull);
      expect(selection.drafts.single.clearArtwork, isFalse);
      await click(tester, find.text('Восстановить оригинал'));
      expect(selection.drafts.single.clearArtwork, isFalse);
      await click(tester, find.text('Сохранить встроенный текст'));
      await tester.tap(find.text('Заменить текст').last);
      await tester.pumpAndSettle();
      expect(selection.drafts.single.replaceLyrics, isTrue);
      await tester.ensureVisible(find.byType(ObsidianSwitch));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
