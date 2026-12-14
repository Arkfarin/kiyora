import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:kiyora/features/imports/import_draft_store.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/api/jobs.dart' as jobs;
import 'package:kiyora/core/bridge/generated/api/content.dart' as content;
import 'package:kiyora/core/bridge/generated/api/imports.dart' as imports;
import 'package:kiyora/core/bridge/generated/api/edits.dart' as edits;
import 'package:kiyora/core/bridge/generated/api/auth.dart' as auth;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/features/imports/import_selection.dart';
import 'package:kiyora/features/imports/import_draft.dart';
import 'package:kiyora/features/imports/import_view.dart';

import 'backend_controller_test.dart' show TestApi;

class MemoryDraftStore extends ImportDraftStore {
  MemoryDraftStore() : super(File('/unused-test-store'));
  List<Map<String, dynamic>> data = [];
  @override
  Future<List<Map<String, dynamic>>> read() async => data;
  @override
  Future<void> write(List<Map<String, Object?>> drafts) async {
    data = drafts.map((d) => Map<String, dynamic>.from(d)).toList();
  }
}

class DeltaDraftStore extends ImportDraftStore {
  DeltaDraftStore() : super(File('/unused-native-draft-store'));
  @override
  bool get native => true;

  final entries = <String, Map<String, dynamic>>{};
  final batches =
      <({List<Map<String, Object?>> upserts, List<String> deleted})>[];
  bool fail = false;
  Completer<void>? writeGate;
  Completer<void>? writeStarted;

  @override
  Future<List<Map<String, dynamic>>> read() async => entries.values.toList();

  @override
  Future<void> writeDelta(
    List<Map<String, Object?>> changed, {
    required List<String> deleted,
  }) async {
    if (writeStarted case final started?) {
      if (!started.isCompleted) started.complete();
    }
    await writeGate?.future;
    if (fail) throw const FileSystemException('Injected SQLITE_FULL');
    batches.add((upserts: changed, deleted: deleted));
    for (final id in deleted) {
      entries.remove(id);
    }
    for (final entry in changed) {
      entries[entry['id']! as String] = Map<String, dynamic>.from(entry);
    }
  }
}

class ImportApi extends TestApi {
  int profileSwitches = 0;

  @override
  Future<api.Session> crateApiSwitchProfile({required String profileId}) {
    profileSwitches++;
    return super.crateApiSwitchProfile(profileId: profileId);
  }

  @override
  Future<content.Artwork> crateApiContentPrepareArtwork({
    required List<int> bytes,
  }) async => content.Artwork(
    mimeType: 'image/png',
    digest: 'test-cover',
    bytes: Uint8List.fromList(bytes),
  );

  @override
  Future<content.Lyrics> crateApiContentParseLyrics({
    required String text,
    required String format,
  }) async => const content.Lyrics(language: 'ru', lines: []);

  @override
  Future<List<imports.Preview>> crateApiImportsPreviewsPage({
    required String sessionId,
    required int offset,
    required int limit,
    required auth.Operation operation,
  }) async => [];

  @override
  Future<imports.Preview> crateApiImportsPreview({
    required String sessionId,
    required String previewId,
    required String path,
    required auth.Operation operation,
  }) async => imports.Preview(
    id: previewId,
    filename: path.split('/').last,
    metadata: content.Metadata(
      title: path.split('/').last,
      artist: '',
      album: '',
      albumArtist: '',
      durationMs: BigInt.zero,
      year: 0,
      genre: '',
      trackNumber: 0,
      trackTotal: 0,
      discNumber: 0,
      bitrate: 0,
      codec: 'flac',
      composer: '',
      comment: '',
      copyright: '',
      publisher: '',
      language: '',
    ),
    digest: 'preview-digest',
    sizeBytes: BigInt.zero,
    warnings: const [],
  );

  @override
  Future<List<imports.Preview>> crateApiImportsPreviews({
    required String sessionId,
    required auth.Operation operation,
  }) async => [];
  int nextId = 0;
  int batchIdCalls = 0;
  final calls = <(String, String, List<jobs.ImportFile>)>[];
  Completer<void>? firstBatch;
  bool fail = false;
  Completer<edits.Command?>? pendingStatus;
  Completer<content.TrackDetail?>? pendingTrack;
  final statusStarted = Completer<void>();
  final trackStarted = Completer<void>();
  final commitStarted = Completer<void>();
  final discardStarted = Completer<void>();
  Completer<imports.ImportResult>? pendingCommit;
  Completer<void>? pendingDiscard;
  int discardCalls = 0;
  int metadataEditCalls = 0;
  @override
  Future<edits.Command?> crateApiEditsCommandStatus({
    required String sessionId,
    required String operationId,
  }) async {
    if (!statusStarted.isCompleted) statusStarted.complete();
    return pendingStatus?.future;
  }

  @override
  Future<content.TrackDetail?> crateApiContentTrack({
    required String sessionId,
    required String trackId,
  }) async {
    if (!trackStarted.isCompleted) trackStarted.complete();
    return pendingTrack?.future;
  }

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
    if (!commitStarted.isCompleted) commitStarted.complete();
    return pendingCommit!.future;
  }

  @override
  Future<void> crateApiImportsDiscard({
    required String sessionId,
    required String previewId,
    required auth.Operation operation,
  }) async {
    discardCalls++;
    if (!discardStarted.isCompleted) discardStarted.complete();
    await pendingDiscard?.future;
  }

  @override
  Future<edits.Command> crateApiEditsEditMetadata({
    required String sessionId,
    required String operationId,
    required String trackId,
    required edits.MetadataEdit edit,
    required auth.Operation operation,
  }) async {
    metadataEditCalls++;
    return edits.Command(
      operationId: operationId,
      entityId: trackId,
      state: edits.CommandState.applied,
    );
  }

  @override
  Future<String> crateApiNewOperationId() async => 'id-${nextId++}';
  @override
  Future<List<String>> crateApiNewOperationIds({required int count}) async {
    batchIdCalls++;
    return List.generate(count, (_) => 'id-${nextId++}');
  }

  @override
  Future<List<jobs.Job>> crateApiJobsList({required String sessionId}) async =>
      [];
  @override
  Future<jobs.Job> crateApiJobsImportFiles({
    required String sessionId,
    required String jobId,
    required List<jobs.ImportFile> files,
  }) async {
    calls.add((sessionId, jobId, files));
    if (calls.length == 1) await firstBatch?.future;
    if (fail) throw StateError('reply lost');
    return jobs.Job(
      id: jobId,
      state: jobs.JobState.running,
      completed: BigInt.zero,
      total: BigInt.from(files.length),
      files: [],
    );
  }
}

void main() {
  late ImportApi native;
  late BackendController backend;
  late ImportSelection selection;
  setUp(() {
    native = ImportApi();
    RustLib.initMock(api: native);
    backend = BackendController()..session = TestApi.session;
    selection = ImportSelection(backend, store: MemoryDraftStore());
  });
  tearDown(() async {
    selection.dispose();
    await backend.close();
    RustLib.dispose();
  });

  Future<ImportDraft> duplicateDraft() async {
    await selection.select(['/music/one.flac']);
    await selection.prepare(selection.files.single);
    final draft = selection.drafts.single;
    draft.request = const PreparedRequest(
      edits.MetadataEdit(clearArtwork: false, clearLyrics: false),
      false,
    );
    draft.review = jobs.ImportReview(
      title: 'one',
      artist: '',
      album: '',
      sizeBytes: BigInt.one,
      duplicateTrackIds: ['target'],
      possibleDuplicateTrackIds: [],
    );
    return draft;
  }

  testWidgets(
    'navigation retains selection and submits every batch after leaving import',
    (tester) async {
      await selection.select(List.generate(1001, (i) => '/music/$i.flac'));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ImportView(backend: backend, selection: selection),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Выбрано файлов: 1001'), findsOneWidget);
      native.firstBatch = Completer<void>();
      final sending = selection.send();
      await tester.pump();
      await tester.pumpWidget(const SizedBox.shrink());
      native.firstBatch!.complete();
      await sending;
      expect(native.calls.map((call) => call.$3.length), [1000, 1]);
      expect(
        native.calls.expand((call) => call.$3).map((file) => file.path).toSet(),
        hasLength(1001),
      );
      expect(selection.files, isEmpty);
      expect(native.batchIdCalls, 2);
      expect(tester.takeException(), isNull);
    },
  );

  test('uncertain response retains exact batch identity on retry', () async {
    await selection.select(['/music/one.flac']);
    native.fail = true;
    await selection.send();
    expect(selection.retrying, isTrue);
    selection.clear();
    expect(selection.files, hasLength(1));
    native.fail = false;
    await selection.send();
    expect(native.calls[1].$2, native.calls[0].$2);
    expect(native.calls[1].$3, native.calls[0].$3);
    expect(selection.files, isEmpty);
  });

  test('rapid submission starts only one job', () async {
    await selection.select(['/music/one.flac']);
    await Future.wait([selection.send(), selection.send()]);
    expect(native.calls, hasLength(1));
  });

  test(
    'unconfirmed duplicate submission does not freeze an editable draft',
    () async {
      await selection.select(['/music/one.flac']);
      await selection.prepare(selection.files.single);
      final draft = selection.drafts.single;
      await selection.submit(draft, confirmDuplicate: true);
      expect(backend.error, isA<StateError>());
      expect(draft.locked, isFalse);
      selection.update(draft, (d) => d.fields['title'] = 'Still editable');
      expect(draft.fields['title'], 'Still editable');
      await selection.saveDrafts();
    },
  );

  test('duplicate lookup cannot race with discarding its draft', () async {
    final draft = await duplicateDraft();
    native.pendingTrack = Completer<content.TrackDetail?>();
    final resolving = selection.resolveDuplicate(
      draft,
      decision: DuplicateDecision.updateMetadata,
      trackId: 'target',
    );
    await native.trackStarted.future;
    await selection.discard(draft);
    expect(native.discardCalls, 0);
    expect(selection.drafts, contains(draft));
    native.pendingTrack!.complete(null);
    await resolving;
    // A failed target lookup did not send anything; skipping is safe again.
    await selection.discard(draft);
    expect(native.discardCalls, 1);
  });

  test(
    'duplicate lookup cannot start while its draft is being discarded',
    () async {
      final draft = await duplicateDraft();
      native.pendingDiscard = Completer<void>();
      final discarding = selection.discard(draft);
      await native.discardStarted.future;
      await selection.resolveDuplicate(
        draft,
        decision: DuplicateDecision.updateMetadata,
        trackId: 'target',
      );
      expect(native.trackStarted.isCompleted, isFalse);
      native.pendingDiscard!.complete();
      await discarding;
      expect(selection.drafts, isEmpty);
    },
  );

  test(
    'duplicate metadata updates can run during an unrelated global operation',
    () async {
      final draft = await duplicateDraft();
      final global = Completer<void>();
      final busy = backend.action(() => global.future);
      native.pendingTrack = Completer<content.TrackDetail?>();
      final resolving = selection.resolveDuplicate(
        draft,
        decision: DuplicateDecision.updateMetadata,
        trackId: 'target',
      );
      expect(backend.busy, isTrue);
      await native.trackStarted.future;
      native.pendingTrack!.complete(
        content.TrackDetail(
          id: 'target',
          revision: 'rev',
          metadata: draft.preview!.metadata,
          sources: [],
        ),
      );
      await resolving;
      expect(native.metadataEditCalls, 1);
      expect(draft.applied, isTrue);
      expect(backend.busy, isTrue);
      global.complete();
      await busy;
    },
  );

  test(
    'restore does not replace a live applied event with an older status',
    () async {
      await selection.select(['/music/one.flac']);
      await selection.prepare(selection.files.single);
      final draft = selection.drafts.single;
      draft.request = const PreparedRequest(
        edits.MetadataEdit(clearArtwork: false, clearLyrics: false),
        false,
      );
      native.pendingStatus = Completer<edits.Command?>();
      final restoring = selection.restore();
      await native.statusStarted.future;
      backend.commandResults.value = edits.Command(
        operationId: draft.id,
        entityId: draft.trackId,
        state: edits.CommandState.applied,
      );
      native.pendingStatus!.complete(
        edits.Command(
          operationId: draft.id,
          entityId: draft.trackId,
          state: edits.CommandState.serverAck,
        ),
      );
      await restoring;
      expect(draft.applied, isTrue);
    },
  );

  test('late commit reply cannot downgrade an applied import', () async {
    await selection.select(['/music/one.flac']);
    await selection.prepare(selection.files.single);
    final draft = selection.drafts.single;
    native.pendingCommit = Completer<imports.ImportResult>();
    final submitting = selection.submit(draft);
    await native.commitStarted.future;
    final applied = edits.Command(
      operationId: draft.id,
      entityId: draft.trackId,
      state: edits.CommandState.applied,
    );
    final older = edits.Command(
      operationId: draft.id,
      entityId: draft.trackId,
      state: edits.CommandState.serverAck,
    );
    backend.commandResults.value = applied;
    final revision = backend.libraryRevision.value;
    native.pendingCommit!.complete(
      imports.ImportResult.command(command: older),
    );
    await submitting;
    expect(draft.command, applied);
    backend.commandResults.value = older;
    expect(draft.command, applied);
    expect(backend.libraryRevision.value, revision);
  });

  test(
    'original import events cannot overwrite the duplicate operation',
    () async {
      await selection.select(['/music/one.flac']);
      await selection.prepare(selection.files.single);
      final draft = selection.drafts.single;
      draft.request = const PreparedRequest(
        edits.MetadataEdit(clearArtwork: false, clearLyrics: false),
        false,
      );
      draft.duplicateDecision = DuplicateDecision.updateMetadata;
      draft.duplicateOperationId = 'duplicate-id';
      final duplicateCommand = edits.Command(
        operationId: 'duplicate-id',
        entityId: 'target',
        state: edits.CommandState.serverAck,
      );
      backend.commandResults.value = duplicateCommand;
      backend.commandResults.value = edits.Command(
        operationId: draft.id,
        entityId: draft.trackId,
        state: edits.CommandState.applied,
      );
      expect(draft.command, duplicateCommand);
      expect(draft.applied, isFalse);
    },
  );

  test(
    'selection deduplicates paths and can exclude a single queued file',
    () async {
      await selection.select([
        '/music/one.flac',
        '/music/two.flac',
        '/music/one.flac',
      ]);
      expect(selection.files.map((file) => file.path), [
        '/music/one.flac',
        '/music/two.flac',
      ]);
      selection.excludeFile(selection.files.first);
      await selection.send();
      expect(native.calls.single.$3.map((file) => file.path), [
        '/music/two.flac',
      ]);
    },
  );

  test(
    'adding files preserves the existing choice and its operation ID',
    () async {
      await selection.select(['/music/a.flac', '/music/b.flac']);
      final firstId = selection.files.first.operationId;
      await selection.select(['/music/a.flac', '/music/c.flac']);
      expect(selection.files.map((file) => file.path), [
        '/music/a.flac',
        '/music/b.flac',
        '/music/c.flac',
      ]);
      expect(selection.files.first.operationId, firstId);
    },
  );

  test(
    'bulk changes notify only affected drafts and persist together',
    () async {
      await selection.select(['/music/one.flac', '/music/two.flac']);
      for (final file in selection.files.toList()) {
        await selection.prepare(file);
      }
      final drafts = selection.drafts;
      var selectionRebuilds = 0;
      final draftRebuilds = [0, 0];
      selection.addListener(() => selectionRebuilds++);
      for (var i = 0; i < drafts.length; i++) {
        final index = i;
        drafts[i].addListener(() => draftRebuilds[index]++);
      }
      selection.updateMany(drafts, (draft) => draft.fields['album'] = 'Shared');
      expect(drafts.map((draft) => draft.fields['album']), [
        'Shared',
        'Shared',
      ]);
      expect(draftRebuilds, [1, 1]);
      expect(selectionRebuilds, 0);
      await selection.saveDrafts();
      expect(
        (await selection.store.read()).map(
          (draft) => (draft['fields'] as Map)['album'],
        ),
        ['Shared', 'Shared'],
      );
    },
  );

  test(
    'native store persists only changed rows and does no redundant writes',
    () async {
      final durable = DeltaDraftStore();
      selection.dispose();
      selection = ImportSelection(backend, store: durable);
      await selection.select(['/music/one.flac', '/music/two.flac']);
      for (final file in selection.files.toList()) {
        await selection.prepare(file);
      }
      final drafts = selection.drafts;
      final initialBatches = durable.batches.length;
      selection.update(
        drafts.first,
        (draft) => draft.fields['album'] = 'Only One',
      );
      await selection.saveDrafts();
      expect(durable.batches.length, initialBatches + 1);
      expect(durable.batches.last.upserts.map((row) => row['id']), [
        drafts.first.id,
      ]);
      expect(durable.batches.last.deleted, isEmpty);
      await selection.saveDrafts();
      expect(durable.batches.length, initialBatches + 1);
      selection.updateMany(drafts, (draft) => draft.fields['artist'] = 'Both');
      await selection.saveDrafts();
      expect(durable.batches.last.upserts.map((row) => row['id']).toSet(), {
        drafts.first.id,
        drafts.last.id,
      });
    },
  );

  test(
    'frozen request and stable operation ID are durable before dispatch',
    () async {
      final durable = DeltaDraftStore();
      selection.dispose();
      selection = ImportSelection(backend, store: durable);
      await selection.select(['/music/frozen.flac']);
      await selection.prepare(selection.files.single);
      final draft = selection.drafts.single;
      final trackId = draft.trackId;
      final sourceId = draft.sourceId;
      native.pendingCommit = Completer<imports.ImportResult>();
      final submitting = selection.submit(draft);
      await native.commitStarted.future;
      final persisted = durable.entries[draft.id]!;
      expect(persisted['id'], draft.id);
      expect(persisted['trackId'], trackId);
      expect(persisted['sourceId'], sourceId);
      expect((persisted['request'] as Map)['title'], 'frozen.flac');
      expect((persisted['request'] as Map)['writeTags'], false);
      native.pendingCommit!.complete(
        imports.ImportResult.command(
          command: edits.Command(
            operationId: draft.id,
            entityId: trackId,
            state: edits.CommandState.applied,
          ),
        ),
      );
      await submitting;
    },
  );

  test(
    'failed native freeze blocks backend commit and retains draft identity',
    () async {
      final durable = DeltaDraftStore();
      selection.dispose();
      selection = ImportSelection(backend, store: durable);
      await selection.select(['/music/unsafe.flac']);
      await selection.prepare(selection.files.single);
      final draft = selection.drafts.single;
      final id = draft.id;
      durable.fail = true;
      await selection.submit(draft);
      expect(backend.error, isA<FileSystemException>());
      expect(native.commitStarted.isCompleted, false);
      expect(draft.request, isNull);
      expect(draft.id, id);
      durable.fail = false;
      native.pendingCommit = Completer<imports.ImportResult>();
      final retry = selection.submit(draft);
      await native.commitStarted.future;
      expect(durable.entries[id]!['id'], id);
      expect((durable.entries[id]!['request'] as Map)['title'], 'unsafe.flac');
      native.pendingCommit!.complete(
        imports.ImportResult.command(
          command: edits.Command(
            operationId: id,
            entityId: draft.trackId,
            state: edits.CommandState.applied,
          ),
        ),
      );
      await retry;
    },
  );

  test(
    'single artwork and lyrics edits bump revision before native delta',
    () async {
      final durable = DeltaDraftStore();
      selection.dispose();
      selection = ImportSelection(backend, store: durable);
      await selection.select(['/music/artwork.flac']);
      await selection.prepare(selection.files.single);
      final draft = selection.drafts.single;
      final before = durable.batches.length;

      await selection.loadArtwork(
        draft,
        () async => Uint8List.fromList([1, 2, 3, 4]),
      );
      expect(durable.batches.length, before + 1);
      expect(durable.entries[draft.id]!['artwork'], [1, 2, 3, 4]);

      await selection.loadLyrics(
        draft,
        () async => (text: '[00:01.00]Hello', format: 'lrc'),
      );
      expect(durable.batches.length, before + 2);
      expect(durable.entries[draft.id]!['lyricsText'], '[00:01.00]Hello');
      expect(durable.entries[draft.id]!['replaceLyrics'], true);
    },
  );

  test(
    'profile switch flushes debounced edits before invalidating session',
    () async {
      final durable = DeltaDraftStore();
      selection.dispose();
      selection = ImportSelection(backend, store: durable);
      await selection.select(['/music/quick.flac']);
      await selection.prepare(selection.files.single);
      final draft = selection.drafts.single;
      selection.update(draft, (d) => d.fields['title'] = 'Last-second edit');

      await backend.chooseProfile('another-profile');
      expect(native.profileSwitches, 1);
      expect(durable.entries[draft.id]!['fields']['title'], 'Last-second edit');
    },
  );

  test(
    'failed draft flush aborts profile switch until the delta succeeds',
    () async {
      final durable = DeltaDraftStore();
      selection.dispose();
      selection = ImportSelection(backend, store: durable);
      await selection.select(['/music/failed.flac']);
      await selection.prepare(selection.files.single);
      final draft = selection.drafts.single;
      selection.update(draft, (d) => d.fields['title'] = 'Not yet durable');
      durable.fail = true;
      await backend.chooseProfile('another-profile');
      expect(native.profileSwitches, 0);
      expect(backend.error, isA<FileSystemException>());

      durable.fail = false;
      await backend.chooseProfile('another-profile');
      expect(native.profileSwitches, 1);
      expect(durable.entries[draft.id]!['fields']['title'], 'Not yet durable');
    },
  );

  test(
    'switch waits for in-flight delta then persists the newer revision',
    () async {
      final durable = DeltaDraftStore();
      selection.dispose();
      selection = ImportSelection(backend, store: durable);
      await selection.select(['/music/queued.flac']);
      await selection.prepare(selection.files.single);
      final draft = selection.drafts.single;
      durable.writeStarted = Completer<void>();
      durable.writeGate = Completer<void>();
      selection.update(draft, (d) => d.fields['title'] = 'First');
      await durable.writeStarted!.future;
      selection.update(draft, (d) => d.fields['title'] = 'Second');

      final switching = backend.chooseProfile('another-profile');
      await Future<void>.delayed(Duration.zero);
      expect(native.profileSwitches, 0);
      durable.writeGate!.complete();
      await switching;
      expect(native.profileSwitches, 1);
      expect(durable.entries[draft.id]!['fields']['title'], 'Second');
    },
  );
}
