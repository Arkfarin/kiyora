import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../core/bridge/generated/api.dart' as api;
import '../../core/bridge/generated/api/jobs.dart' as jobs;
import '../../core/bridge/generated/api/content.dart' as content;
import '../../core/bridge/generated/api/edits.dart' as edits;
import '../../core/bridge/generated/api/imports.dart' as imports;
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
          ) {
    backend.commandResults.addListener(_commandChanged);
  }
  final ImportDraftStore store;
  final List<ImportDraft> _drafts = [];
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
    _loaded = true;
  }

  Future<void> _save() async {
    _saveTimer?.cancel();
    try {
      await store.write(_drafts.map((d) => d.toJson()).toList());
      final hadError = saveError != null;
      saveError = null;
      if (hadError && _active) notifyListeners();
    } catch (e) {
      saveError = e;
      if (_active) notifyListeners();
      rethrow;
    }
  }

  void _commandChanged() {
    final command = backend.commandResults.value;
    if (!_active || command == null) return;
    for (final draft in _drafts) {
      if (draft.id == command.operationId && draft.locked) {
        draft.command = command;
        draft.review = null;
        draft.notifyChanged();
        notifyListeners();
      }
    }
  }

  Future<void> restore() => backend.operate((operation) async {
    await _load();
    if (!_active) return;
    final previews = await imports.previews(
      sessionId: sessionId,
      operation: operation,
    );
    if (!_active) return;
    for (final preview in previews) {
      var matches = _drafts.where((d) => d.id == preview.id);
      if (matches.isEmpty) {
        // An older UI may have submitted this preview. Without its frozen
        // request we must never invent new IDs or send different metadata.
        _drafts.add(
          ImportDraft(
            id: preview.id,
            trackId: '',
            sourceId: '',
            path: '',
            filename: preview.filename,
          )..recoveredWithoutRequest = true,
        );
        matches = _drafts.where((d) => d.id == preview.id);
      }
      matches.first.attach(preview);
    }
    for (final draft in _drafts.where((d) => d.locked)) {
      draft.command = await edits.commandStatus(
        sessionId: sessionId,
        operationId: draft.id,
      );
      if (!_active) return;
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
        draft.attach(
          await imports.preview(
            sessionId: sessionId,
            previewId: draft.id,
            path: draft.path,
            operation: operation,
          ),
        );
        if (_active) {
          await _save();
          notifyListeners();
        }
      });

  Future<void> retryPreview(ImportDraft draft) =>
      backend.operate((operation) async {
        if (!_active || draft.locked || !_drafts.contains(draft)) return;
        await _save();
        draft.attach(
          await imports.preview(
            sessionId: sessionId,
            previewId: draft.id,
            path: draft.path,
            operation: operation,
          ),
        );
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
    await _save();
    if (_active) draft.notifyChanged();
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
    await _save();
    if (_active) draft.notifyChanged();
  });

  Future<void> saveDrafts() => backend.action(() async {
    await _load();
    if (_active) await _save();
  });

  Future<void> submit(
    ImportDraft draft, {
    bool confirmDuplicate = false,
  }) => backend.operate((operation) async {
    if (!_active || !_drafts.contains(draft) || draft.applied) return;
    if (draft.recoveredWithoutRequest) {
      final result = await imports.resume(
        sessionId: sessionId,
        operationId: draft.id,
        operation: operation,
      );
      if (_active) _result(draft, result);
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
        jsonDecode(jsonEncode(PreparedRequest(edit, draft.writeTags).toJson()))
            as Map<String, dynamic>,
      );
      draft.notifyChanged();
    }
    if (confirmDuplicate) {
      if (draft.review == null)
        throw StateError('Дубликат ещё не подтверждён backend');
      draft.allowDuplicate =
          true; // Only this flag is excluded from the fingerprint.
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
    if (!_active) return;
    final request = draft.request!;
    // Once a new attempt starts, the previous duplicate review is no longer
    // evidence that nothing was sent. A lost reply must block discarding it.
    draft.review = null;
    draft.notifyChanged();
    notifyListeners();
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
    if (_active) _result(draft, result);
  });

  void _result(ImportDraft draft, imports.ImportResult result) {
    switch (result) {
      case imports.ImportResult_Review(:final review):
        draft.review = review;
        draft.command = null;
      case imports.ImportResult_Command(:final command):
        draft.command = command;
        draft.review = null;
        if (command.state == edits.CommandState.applied)
          backend.libraryRevision.value++;
    }
    draft.notifyChanged();
    notifyListeners();
  }

  Future<void> discard(ImportDraft draft) => backend.operate((operation) async {
    if (!_active || !_drafts.contains(draft)) return;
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
    if (!_active || _files.isNotEmpty) return;
    final files = <jobs.ImportFile>[];
    final existingPaths = _drafts
        .where((draft) => !draft.applied)
        .map((draft) => draft.path)
        .toSet();
    for (final path in paths.toSet()) {
      if (!existingPaths.add(path)) continue;
      files.add(
        jobs.ImportFile(
          path: path,
          trackId: await api.newOperationId(),
          sourceId: await api.newOperationId(),
          operationId: await api.newOperationId(),
          allowDuplicate: false,
        ),
      );
      if (!_active) return;
    }
    _files = files;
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
    if (_saveTimer?.isActive ?? false) {
      _saveTimer!.cancel();
      unawaited(_save().catchError((Object _) {}));
    }
    _disposed = true;
    super.dispose();
  }
}
