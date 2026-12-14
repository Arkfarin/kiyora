import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../core/bridge/generated/api.dart' as api;
import '../../core/bridge/generated/api/jobs.dart' as jobs;
import '../../core/bridge/generated/api/content.dart' as content;
import '../../core/bridge/generated/api/edits.dart' as edits;
import '../../core/bridge/generated/api/imports.dart' as imports;
import '../../core/bridge/generated/api/auth.dart' as auth;
import '../../core/notifications/user_error.dart';
import 'import_draft.dart';
import 'import_draft_store.dart';
import '../../core/state/backend_controller.dart';

/// Unsubmitted UI selection belongs to the session, not the current route.
/// Accepted jobs and their progress remain authoritative in Rust.
class ImportSelection extends ChangeNotifier {
  ImportSelection(this.backend, {ImportDraftStore? store})
    : sessionId = backend.sessionId,
      store =
          store ??
          ImportDraftStore.forProfile(
            backend.session!.profileId,
            backend.session!.vaultId,
            sessionId: backend.sessionId,
          ) {
    backend.commandResults.addListener(_commandChanged);
    backend.registerProfileTransitionFlush(_transitionFlush);
  }
  final ImportDraftStore store;
  final List<ImportDraft> _drafts = [];
  final Map<String, int> _persistedDraftRevisions = {};
  final Set<String> _draftOperationsInFlight = {};
  Future<void>? _saveInFlight;
  late final Future<void> Function() _transitionFlush = _flushForTransition;
  List<ImportDraft> get drafts => List.unmodifiable(_drafts);
  bool _loaded = false;
  bool restored = false;
  Object? saveError;
  Timer? _saveTimer;
  bool get _active => !_disposed && backend.session?.sessionId == sessionId;

  Future<void> _load() async {
    if (_loaded) return;
    final saved = await store.read();
    final loaded = saved.map(ImportDraft.fromJson).toList();
    if (!_active) return;
    _drafts.addAll(loaded);
    _persistedDraftRevisions.addAll({
      for (final draft in loaded) draft.id: draft.revision,
    });
    _loaded = true;
  }

  /// Serialize revision snapshots as well as SQLite transactions. Without
  /// this gate a slow earlier delta can overwrite the later persisted revision
  /// while a profile transition is waiting for the newest save.
  Future<void> _save() async {
    _saveTimer?.cancel();
    while (_saveInFlight != null) {
      await _saveInFlight;
    }
    final saving = _saveNow();
    _saveInFlight = saving;
    try {
      await saving;
    } finally {
      if (identical(_saveInFlight, saving)) _saveInFlight = null;
    }
  }

  Future<void> _saveNow() async {
    try {
      if (store.native) {
        final existing = {for (final draft in _drafts) draft.id};
        final deleted = [
          for (final id in _persistedDraftRevisions.keys)
            if (!existing.contains(id)) id,
        ];
        final changed = [
          for (final draft in _drafts)
            if (_persistedDraftRevisions[draft.id] != draft.revision) draft,
        ];
        if (changed.isNotEmpty || deleted.isNotEmpty) {
          final currentRevisions = {
            for (final draft in changed) draft.id: draft.revision,
          };
          await store.writeDelta(
            changed.map((draft) => draft.toJson(forNative: true)).toList(),
            deleted: deleted,
          );
          _persistedDraftRevisions.removeWhere((id, _) => deleted.contains(id));
          _persistedDraftRevisions.addAll(currentRevisions);
        }
      } else {
        await store.write(_drafts.map((draft) => draft.toJson()).toList());
      }
      final hadError = saveError != null;
      saveError = null;
      if (hadError && _active) notifyListeners();
    } catch (e) {
      saveError = e;
      if (_active) notifyListeners();
      rethrow;
    }
  }

  Future<void> _flushForTransition() async {
    if (!_loaded && _saveInFlight == null && !(_saveTimer?.isActive ?? false)) {
      return;
    }
    // Called before Rust invalidates the old session. A failed write aborts
    // the transition rather than silently losing a 250 ms debounced edit.
    await _save();
  }

  void _commandChanged() {
    final command = backend.commandResults.value;
    if (!_active || command == null) return;
    for (final draft in _drafts) {
      if ((draft.duplicateOperationId ?? draft.id) == command.operationId &&
          draft.locked) {
        if (draft.applied && command.state != edits.CommandState.applied) {
          continue;
        }
        final wasApplied = draft.applied;
        draft.command = command;
        draft.review = null;
        if (!wasApplied && draft.applied) backend.libraryRevision.value++;
        draft.notifyChanged();
        notifyListeners();
      }
    }
  }

  Future<void> restore() => backend.operate((operation) async {
    await _load();
    if (!_active) return;
    final byId = {for (final draft in _drafts) draft.id: draft};
    // Eight at a time bounds embedded covers held by Rust and the bridge
    // while a huge library is restored, even with 8 MiB original covers.
    const pageSize = 8;
    var offset = 0;
    while (true) {
      final page = await imports.previewsPage(
        sessionId: sessionId,
        offset: offset,
        limit: pageSize,
        operation: operation,
      );
      if (!_active) return;
      for (final preview in page) {
        var draft = byId[preview.id];
        if (draft == null) {
          // A preview recovered without its local intent cannot be safely
          // committed with freshly invented track/source identifiers.
          draft = ImportDraft(
            id: preview.id,
            trackId: '',
            sourceId: '',
            path: '',
            filename: preview.filename,
          )..recoveredWithoutRequest = true;
          byId[preview.id] = draft;
          _drafts.add(draft);
        }
        draft.preparationError = null;
        draft.attach(preview);
      }
      offset += page.length;
      if (page.length < pageSize) break;
    }
    for (final draft in _drafts.where((d) => d.locked)) {
      final previous = draft.command;
      final operationId = draft.duplicateOperationId ?? draft.id;
      final command = await edits.commandStatus(
        sessionId: sessionId,
        operationId: operationId,
      );
      if (!_active) return;
      // A command event can arrive while the status request is in flight.
      if (!draft.applied &&
          identical(draft.command, previous) &&
          (draft.duplicateOperationId ?? draft.id) == operationId) {
        draft.command = command;
      }
      if (draft.command != null) draft.review = null;
    }
    restored = true;
    await _save();
    if (_active) notifyListeners();
  });

  Future<void> prepare(jobs.ImportFile file) =>
      backend.operate((operation) async {
        await _load();
        if (!_active || retrying || !_files.contains(file)) return;
        final draft = ImportDraft.fromFile(file);
        _drafts.add(draft);
        _files.removeWhere(
          (candidate) => candidate.path == file.path,
        ); // Reserved before any await: never enter a raw batch.
        notifyListeners();
        await _save();
        if (!_active) return;
        imports.Preview preview;
        try {
          preview = await imports.preview(
            sessionId: sessionId,
            previewId: draft.id,
            path: draft.path,
            operation: operation,
          );
        } catch (error) {
          draft.preparationError = userErrorMessage(error);
          draft.notifyChanged();
          if (_active) await _save();
          rethrow;
        }
        draft.preparationError = null;
        draft.attach(preview);
        if (_active) {
          await _save();
          notifyListeners();
        }
      });

  Future<void> retryPreview(ImportDraft draft) =>
      backend.operate((operation) async {
        if (!_active || draft.locked || !_drafts.contains(draft)) return;
        await _save();
        imports.Preview preview;
        try {
          preview = await imports.preview(
            sessionId: sessionId,
            previewId: draft.id,
            path: draft.path,
            operation: operation,
          );
        } catch (error) {
          draft.preparationError = userErrorMessage(error);
          draft.notifyChanged();
          if (_active) await _save();
          rethrow;
        }
        draft.preparationError = null;
        draft.attach(preview);
        if (_active) {
          await _save();
          notifyListeners();
        }
      });

  void update(ImportDraft draft, void Function(ImportDraft) change) {
    if (!_active || backend.busy || draft.locked || !_drafts.contains(draft))
      return;
    change(draft);
    draft.notifyChanged();
    _scheduleSave();
  }

  /// A single history entry and disk write for bulk edits, even across a large
  /// selection. Changes never reach submitted/frozen requests.
  void updateMany(
    Iterable<ImportDraft> drafts,
    void Function(ImportDraft) change,
  ) {
    if (!_active || backend.busy) return;
    var updated = false;
    final editableDrafts = _drafts.toSet();
    for (final draft in drafts.toSet()) {
      if (draft.locked || !editableDrafts.contains(draft)) continue;
      change(draft);
      draft.notifyChanged();
      updated = true;
    }
    if (updated) _scheduleSave();
  }

  void _scheduleSave() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 250), () async {
      try {
        await _save();
      } catch (_) {
        /* Shown inline; submission retries saving. */
      }
    });
  }

  /// File pickers/readers run inside the same busy guard as submission. A late
  /// picker result cannot change a frozen request or a different session.
  Future<void> loadArtwork(
    ImportDraft draft,
    Future<Uint8List?> Function() read,
  ) => backend.action(() async {
    if (!_active || draft.locked || !_drafts.contains(draft)) return;
    final bytes = await read();
    if (bytes == null || !_active || draft.locked) return;
    final artwork = await content.prepareArtwork(bytes: bytes);
    if (!_active) return;
    draft.artwork = artwork.bytes.asUnmodifiableView();
    draft.clearArtwork = false;
    draft.notifyChanged();
    await _save();
  });

  /// Read and validate a shared cover exactly once before applying it to a
  /// selection. Each draft keeps its own flags and frozen requests unchanged.
  Future<void> loadArtworkMany(
    Iterable<ImportDraft> drafts,
    Future<Uint8List?> Function() read,
  ) => backend.action(() async {
    if (!_active) return;
    final candidates = drafts.toSet().intersection(_drafts.toSet());
    if (candidates.every((draft) => draft.locked)) return;
    final bytes = await read();
    if (bytes == null || !_active) return;
    final cover = (await content.prepareArtwork(bytes: bytes)).bytes
        .asUnmodifiableView();
    if (!_active) return;
    for (final draft in candidates) {
      if (draft.locked) continue;
      draft.artwork = cover;
      draft.clearArtwork = false;
      draft.notifyChanged();
    }
    await _save();
  });

  Future<void> loadLyrics(
    ImportDraft draft,
    Future<({String text, String format})?> Function() read,
  ) => backend.action(() async {
    if (!_active || draft.locked || !_drafts.contains(draft)) return;
    final value = await read();
    if (value == null || !_active || draft.locked) return;
    // Validate with the existing Rust parser before replacing the user's text.
    await content.parseLyrics(text: value.text, format: value.format);
    if (!_active) return;
    draft.lyricsText = value.text;
    draft.lyricsFormat = value.format;
    draft.replaceLyrics = true;
    draft.clearLyrics = false;
    draft.notifyChanged();
    await _save();
  });

  Future<void> saveDrafts() => backend.action(() async {
    await _load();
    if (_active) await _save();
  });

  /// A duplicate can become a revision-checked metadata update (local outbox)
  /// or an explicitly confirmed audio-source replacement. Both actions use a
  /// distinct durable operation ID; a lost reply never changes the target or
  /// creates a fresh source on retry.
  Future<void> resolveDuplicate(
    ImportDraft draft, {
    required DuplicateDecision decision,
    required String trackId,
  }) => _runDuplicate(draft, requested: decision, target: trackId);

  Future<void> retryDuplicate(ImportDraft draft) => _runDuplicate(draft);

  // Metadata-only duplicate edits use the local mutation lane, which can
  // overlap the global busy lane. Serialize operations on each draft instead
  // of blocking unrelated local edits during a long import or sync.
  Future<void> _operateDraft(
    ImportDraft draft,
    Future<void> Function(auth.Operation) run, {
    bool recordSubmissionError = false,
  }) async {
    if (!_active || !_draftOperationsInFlight.add(draft.id)) return;
    try {
      await backend.operate((operation) async {
        try {
          await run(operation);
          if (recordSubmissionError && _active) {
            draft.submissionError = null;
            draft.notifyChanged();
          }
        } catch (error) {
          if (recordSubmissionError && _active) {
            draft.submissionError = userErrorMessage(error);
            draft.notifyChanged();
            // Keep the actual operation failure even when saving the error
            // also fails; the frozen request remains independently durable.
            try {
              await _save();
            } catch (_) {}
          }
          rethrow;
        }
      });
    } finally {
      _draftOperationsInFlight.remove(draft.id);
    }
  }

  Future<void> _runDuplicate(
    ImportDraft draft, {
    DuplicateDecision? requested,
    String? target,
  }) async {
    if (!_active ||
        !_drafts.contains(draft) ||
        draft.applied ||
        !_draftOperationsInFlight.add(draft.id)) {
      return;
    }
    try {
      final decision = draft.duplicateDecision ?? requested;
      if (decision == null) return;
      Future<void> operation(auth.Operation handle) async {
        if (!_active || draft.applied || !_drafts.contains(draft)) return;
        if (draft.request == null) {
          throw StateError('Отсутствует сохранённый запрос импорта');
        }
        if (draft.duplicateDecision == null) {
          final candidates = [
            ...?draft.review?.duplicateTrackIds,
            ...?draft.review?.possibleDuplicateTrackIds,
          ];
          if (target == null || !candidates.contains(target)) {
            throw StateError('Выберите найденный дубликат');
          }
          final existing = await content.track(
            sessionId: sessionId,
            trackId: target,
          );
          if (existing == null) {
            throw StateError('Выбранный трек больше не существует');
          }
          if (!_active || draft.applied || draft.review == null) return;
          final freshOperationId = await api.newOperationId();
          if (!_active || draft.applied || draft.review == null) return;
          draft.duplicateDecision = decision;
          draft.duplicateTrackId = target;
          draft.duplicateOperationId = freshOperationId;
          draft.duplicateExpectedRevision = existing.revision;
          draft.markDirty(); // Persist UUID/target before any native dispatch.
          try {
            // An uncertain native response must always reuse this target and
            // revision, even after closing the Android or Linux application.
            await _save();
          } catch (_) {
            draft.duplicateDecision = null;
            draft.duplicateTrackId = null;
            draft.duplicateOperationId = null;
            draft.duplicateExpectedRevision = null;
            draft.notifyChanged();
            rethrow;
          }
          draft.notifyChanged();
        } else if (requested != null &&
            (requested != draft.duplicateDecision ||
                target != draft.duplicateTrackId)) {
          throw StateError(
            'Решение уже сохранено. Повторите исходную операцию.',
          );
        }

        if (!_active || draft.applied || !_drafts.contains(draft)) return;
        // The old review no longer proves that an import was not submitted.
        draft.review = null;
        draft.notifyChanged();
        final frozen = draft.request!;
        final edit = frozen.edit;
        if (decision == DuplicateDecision.updateMetadata) {
          // The media source, embedded cover and current lyrics stay untouched.
          // All text fields come from the frozen draft, never from a changed UI.
          final metadataEdit = edits.MetadataEdit(
            expectedRevision: draft.duplicateExpectedRevision,
            title: edit.title,
            artist: edit.artist,
            album: edit.album,
            albumArtist: edit.albumArtist,
            year: edit.year,
            genre: edit.genre,
            trackNumber: edit.trackNumber,
            trackTotal: edit.trackTotal,
            discNumber: edit.discNumber,
            composer: edit.composer,
            comment: edit.comment,
            copyright: edit.copyright,
            publisher: edit.publisher,
            language: edit.language,
            clearArtwork: false,
            clearLyrics: false,
          );
          final previous = draft.command;
          final command = await edits.editMetadata(
            sessionId: sessionId,
            operationId: draft.duplicateOperationId!,
            trackId: draft.duplicateTrackId!,
            edit: metadataEdit,
            operation: handle,
          );
          if (!_active) return;
          _result(
            draft,
            imports.ImportResult.command(command: command),
            previous,
          );
        } else {
          final previous = draft.command;
          final result = await imports.replace(
            sessionId: sessionId,
            previewId: draft.id,
            operationId: draft.duplicateOperationId!,
            trackId: draft.duplicateTrackId!,
            sourceId: draft.sourceId,
            expectedRevision: draft.duplicateExpectedRevision!,
            edit: edit,
            writeTags: frozen.writeTags,
            operation: handle,
          );
          if (_active) _result(draft, result, previous);
        }
      }

      if (decision == DuplicateDecision.updateMetadata) {
        await backend.localMutation(operation, localErrorFeedback: true);
      } else {
        await backend.operate(operation, localErrorFeedback: true);
      }
    } finally {
      _draftOperationsInFlight.remove(draft.id);
    }
  }

  Future<void> submit(ImportDraft draft, {bool confirmDuplicate = false}) {
    if (draft.duplicateDecision != null) return retryDuplicate(draft);
    return _operateDraft(draft, (operation) async {
      if (!_active || !_drafts.contains(draft) || draft.applied) return;
      if (confirmDuplicate && draft.review == null) {
        throw StateError('Дубликат ещё не подтверждён backend');
      }
      if (draft.recoveredWithoutRequest) {
        final previous = draft.command;
        final result = await imports.resume(
          sessionId: sessionId,
          operationId: draft.id,
          operation: operation,
        );
        if (_active) _result(draft, result, previous);
        return;
      }
      final hadRequest = draft.request != null;
      final previousAllowDuplicate = draft.allowDuplicate;
      if (!hadRequest) {
        if (draft.preview == null) throw StateError('Сначала подготовьте файл');
        final f = Map<String, String>.of(draft.fields);
        if ((f['title'] ?? '').trim().isEmpty)
          throw const FormatException('Укажите название');
        for (final value in f.values) {
          if (utf8.encode(value).length > 4096 || value.contains('\u0000')) {
            throw const FormatException(
              'Слишком длинное поле или недопустимый символ',
            );
          }
        }
        int number(String key) {
          // Recovery files from older releases have no track-total field.
          final value = int.tryParse(f[key] ?? '0');
          if (value == null || value < 0 || value > 4294967295) {
            throw const FormatException(
              'Год и номера должны быть целыми числами от 0 до 4294967295',
            );
          }
          return value;
        }

        final year = number('year'),
            track = number('trackNumber'),
            trackTotal = number('trackTotal'),
            disc = number('discNumber');
        final lyrics = draft.replaceLyrics && !draft.clearLyrics
            ? await content.parseLyrics(
                text: draft.lyricsText,
                format: draft.lyricsFormat,
              )
            : null;
        // Validate restored/legacy drafts too, before persisting a frozen request.
        final artwork = draft.artwork != null && !draft.clearArtwork
            ? (await content.prepareArtwork(bytes: draft.artwork!)).bytes
            : null;
        if (!_active) return;
        final edit = edits.MetadataEdit(
          title: f['title'],
          artist: f['artist'],
          album: f['album'],
          albumArtist: f['albumArtist'],
          year: year,
          genre: f['genre'],
          trackNumber: track,
          trackTotal: trackTotal,
          discNumber: disc,
          composer: f['composer'],
          comment: f['comment'],
          copyright: f['copyright'],
          publisher: f['publisher'],
          language: f['language'],
          artwork: artwork,
          clearArtwork: draft.clearArtwork,
          lyrics: lyrics,
          clearLyrics: draft.clearLyrics,
        );
        // Round trip makes deep immutable copies of bytes and parsed lyric lines.
        draft.request = PreparedRequest.fromJson(
          jsonDecode(
            jsonEncode(PreparedRequest(edit, draft.writeTags).toJson()),
          ) as Map<String, dynamic>,
        );
        draft.notifyChanged();
      }
      if (confirmDuplicate) {
        draft.allowDuplicate =
            true; // Only this flag is excluded from the fingerprint.
        draft.markDirty();
      }
      try {
        await _save(); // No native commit without a durable exact request.
      } catch (_) {
        // Nothing has been sent when the first durable write fails. Keep the
        // editor usable so the user can correct metadata or free disk space.
        if (!hadRequest) draft.request = null;
        draft.allowDuplicate = previousAllowDuplicate;
        draft.notifyChanged();
        rethrow;
      }
      if (!_active || draft.applied) return;
      // Reconcile a previously frozen operation before an idempotent retry.
      // An ACK or applied receipt is not a reason to send a second command.
      if (hadRequest && !confirmDuplicate) {
        final known = await edits.commandStatus(
          sessionId: sessionId,
          operationId: draft.id,
        );
        if (!_active) return;
        if (known != null && known.operationId == draft.id) {
          _result(
            draft,
            imports.ImportResult.command(command: known),
            draft.command,
          );
          return;
        }
      }
      final request = draft.request!;
      // Once a new attempt starts, the previous duplicate review is no longer
      // evidence that nothing was sent. A lost reply must block discarding it.
      draft.review = null;
      draft.notifyChanged();
      notifyListeners();
      final previous = draft.command;
      final result = await imports.commit(
        sessionId: sessionId,
        previewId: draft.id,
        trackId: draft.trackId,
        sourceId: draft.sourceId,
        edit: request.edit,
        writeTags: request.writeTags,
        allowDuplicate: draft.allowDuplicate,
        operation: operation,
      );
      if (_active) _result(draft, result, previous);
    }, recordSubmissionError: true);
  }

  void _result(
    ImportDraft draft,
    imports.ImportResult result,
    edits.Command? previous,
  ) {
    // Native command events and RPC replies arrive through independent paths.
    // Keep a newer event; an applied receipt is terminal even if an older
    // snapshot arrives later or the same operation is retried.
    if (draft.applied) return;
    switch (result) {
      case imports.ImportResult_Review(:final review):
        if (!identical(draft.command, previous)) return;
        draft.review = review;
        draft.command = null;
      case imports.ImportResult_Command(:final command):
        if (!identical(draft.command, previous) &&
            command.state != edits.CommandState.applied)
          return;
        draft.command = command;
        draft.review = null;
        if (command.state == edits.CommandState.applied)
          backend.libraryRevision.value++;
    }
    draft.notifyChanged();
    notifyListeners();
  }

  Future<void> discard(ImportDraft draft) =>
      _operateDraft(draft, (operation) async {
        if (!_active || !_drafts.contains(draft)) return;
        if (draft.duplicateDecision != null && !draft.applied) {
          throw StateError(
            'Результат отправки не подтверждён. Сначала проверьте состояние.',
          );
        }
        if (draft.locked && !draft.applied && draft.review == null) {
          throw StateError(
            'Результат отправки не подтверждён. Сначала проверьте состояние.',
          );
        }
        await imports.discard(
          sessionId: sessionId,
          previewId: draft.id,
          operation: operation,
        );
        if (!_active) return;
        final index = _drafts.indexOf(draft);
        _drafts.remove(draft);
        try {
          await _save();
        } catch (_) {
          _drafts.insert(index, draft);
          notifyListeners();
          rethrow;
        }
        notifyListeners();
      });
  final BackendController backend;
  final String sessionId;
  List<jobs.ImportFile> _files = [];
  final _filenames = <String, String>{};
  String? filenameFor(String operationId) => _filenames[operationId];
  String? _jobId;
  bool _disposed = false;
  List<jobs.ImportFile> get files => List.unmodifiable(_files);
  bool get retrying => _jobId != null;

  /// Exclude an individual file before it enters a backend job.
  void excludeFile(jobs.ImportFile file) {
    if (!_active || backend.busy || retrying) return;
    final count = _files.length;
    _files.removeWhere((item) => item.operationId == file.operationId);
    if (_files.length != count) notifyListeners();
  }

  Future<void> select(List<String> paths) => backend.action(() async {
    await _load();
    if (!_active || retrying) return;
    final files = <jobs.ImportFile>[];
    final existingPaths = {
      ..._files.map((file) => file.path),
      ..._drafts.where((draft) => !draft.applied).map((draft) => draft.path),
    };
    final uniquePaths = <String>[];
    for (final path in paths.toSet()) {
      if (existingPaths.add(path)) uniquePaths.add(path);
    }
    // Three native UUID calls per file caused 3,000 serialized bridge round
    // trips for a 1,000-track picker selection. Bound batches at 1,000 files
    // and retain the generated IDs through every subsequent retry.
    const batchSize = 1000;
    for (var start = 0; start < uniquePaths.length; start += batchSize) {
      final end = (start + batchSize).clamp(0, uniquePaths.length);
      final batch = uniquePaths.sublist(start, end);
      final ids = await api.newOperationIds(count: batch.length * 3);
      if (!_active) return;
      if (ids.length != batch.length * 3 || ids.toSet().length != ids.length) {
        throw StateError('Некорректная пакетная выдача идентификаторов');
      }
      for (var index = 0; index < batch.length; index++) {
        files.add(
          jobs.ImportFile(
            path: batch[index],
            trackId: ids[index * 3],
            sourceId: ids[index * 3 + 1],
            operationId: ids[index * 3 + 2],
            allowDuplicate: false,
          ),
        );
      }
    }
    _files.addAll(files);
    for (final file in files) {
      _filenames[file.operationId] = file.path.split('/').last;
    }
    while (_filenames.length > 2000) {
      _filenames.remove(_filenames.keys.first);
    }
    notifyListeners();
  });

  void clear() {
    if (!_active || backend.busy || retrying) return;
    _files = [];
    notifyListeners();
  }

  Future<void> send() => backend.action(() async {
    while (_active && _files.isNotEmpty) {
      final batch = _files.take(1000).toList();
      _jobId ??= await api.newOperationId();
      if (!_active) return;
      // Keep the same job and file IDs after an uncertain response. Navigation
      // does not abandon later batches or accidentally submit a second job.
      await jobs.importFiles(
        sessionId: sessionId,
        jobId: _jobId!,
        files: batch,
      );
      if (!_active) return;
      _files = _files.sublist(batch.length);
      _jobId = null;
      notifyListeners();
      backend.jobRevision.value++;
    }
  });

  @override
  void dispose() {
    backend.commandResults.removeListener(_commandChanged);
    final pending = (_saveTimer?.isActive ?? false) || _saveInFlight != null;
    _saveTimer?.cancel();
    if (pending) {
      // A widget can disappear before a profile transition begins. Keep the
      // backend flush hook installed until the detached write is durable.
      final saving = _save();
      unawaited(
        saving.then(
          (_) => backend.unregisterProfileTransitionFlush(_transitionFlush),
          onError: (Object failure, StackTrace stack) {
            backend.reportError(failure);
            // Retain the hook after failure so a subsequent profile switch
            // must retry the write or abort instead of discarding the draft.
          },
        ),
      );
    } else {
      backend.unregisterProfileTransitionFlush(_transitionFlush);
    }
    _disposed = true;
    super.dispose();
  }
}
