import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../core/bridge/generated/api/content.dart' as content;
import '../../core/bridge/generated/api/edits.dart' as edits;
import '../../core/bridge/generated/api/imports.dart' as imports;
import '../../core/bridge/generated/api/jobs.dart' as jobs;

enum DuplicateDecision { updateMetadata, replaceMedia }

// Shared covers are encoded once even when thousands of editable drafts use
// the same image. Weak keys prevent this cache from keeping old covers alive.
final Expando<String> _encodedCovers = Expando<String>('import-cover-base64');

String? _coverJson(Uint8List? bytes) {
  if (bytes == null) return null;
  return _encodedCovers[bytes] ??= base64Encode(bytes);
}

Uint8List? _coverFromJson(Object? value) {
  if (value == null) return null;
  if (value is Uint8List) return value;
  if (value is String) return base64Decode(value);
  throw const FormatException('Неверный формат обложки в черновике');
}

/// Only editor state lives here. Staged audio and import receipts belong to Rust.
class ImportDraft extends ChangeNotifier {
  ImportDraft({
    required this.id,
    required this.trackId,
    required this.sourceId,
    required this.path,
    required this.filename,
  });

  factory ImportDraft.fromFile(jobs.ImportFile file) => ImportDraft(
    id: file.operationId,
    trackId: file.trackId,
    sourceId: file.sourceId,
    path: file.path,
    filename: file.path.split('/').last,
  );

  final String id;
  final String trackId;
  final String sourceId;
  final String path;
  final String filename;
  imports.Preview? preview;
  String? preparationError;

  /// Per-track submission failures survive subsequent batch attempts and
  /// navigation; a later success explicitly clears the previous failure.
  String? submissionError;
  Map<String, String> fields = {};
  Uint8List? artwork;
  bool clearArtwork = false;
  String lyricsText = '';
  String lyricsFormat = 'lrc';
  bool replaceLyrics = false;
  bool clearLyrics = false;
  bool writeTags = false;
  bool allowDuplicate = false;

  /// Kept with the draft so virtualized editors remember their open state.
  /// ExpansionTile must not save a bool in PageStorage: nested text fields
  /// restore scroll offsets from the same storage key as doubles.
  bool editorExpanded = true;
  bool recoveredWithoutRequest = false;
  PreparedRequest? request;
  jobs.ImportReview? review;
  edits.Command? command;
  DuplicateDecision? duplicateDecision;
  String? duplicateOperationId;
  String? duplicateTrackId;
  String? duplicateExpectedRevision;
  bool get locked => request != null || recoveredWithoutRequest;
  bool get applied => command?.state == edits.CommandState.applied;

  /// Editor widgets observe only their own draft. Typing in one track should
  /// never invalidate the virtualized list of every other imported track.
  int _revision = 0;
  int get revision => _revision;
  void markDirty() => _revision++;
  void notifyChanged() {
    markDirty();
    notifyListeners();
  }

  void attach(imports.Preview value) {
    preview = value;
    if (fields.isNotEmpty) {
      notifyChanged();
      return;
    }
    final m = value.metadata;
    fields = {
      'title': m.title,
      'artist': m.artist,
      'album': m.album,
      'albumArtist': m.albumArtist,
      'year': '${m.year}',
      'genre': m.genre,
      'trackNumber': '${m.trackNumber}',
      'trackTotal': '${m.trackTotal}',
      'discNumber': '${m.discNumber}',
      'composer': m.composer,
      'comment': m.comment,
      'copyright': m.copyright,
      'publisher': m.publisher,
      'language': m.language,
    };
    notifyChanged();
  }

  Map<String, Object?> toJson({bool forNative = false}) => {
    'id': id,
    'trackId': trackId,
    'sourceId': sourceId,
    'path': path,
    'filename': filename,
    'fields': Map<String, String>.of(fields),
    'preparationError': preparationError,
    'submissionError': submissionError,
    'artwork': forNative ? artwork : _coverJson(artwork),
    'clearArtwork': clearArtwork,
    'lyricsText': lyricsText,
    'lyricsFormat': lyricsFormat,
    'replaceLyrics': replaceLyrics,
    'clearLyrics': clearLyrics,
    'writeTags': writeTags,
    'allowDuplicate': allowDuplicate,
    'recoveredWithoutRequest': recoveredWithoutRequest,
    'request': request?.toJson(forNative: forNative),
    'duplicateDecision': duplicateDecision?.name,
    'duplicateOperationId': duplicateOperationId,
    'duplicateTrackId': duplicateTrackId,
    'duplicateExpectedRevision': duplicateExpectedRevision,
  };

  factory ImportDraft.fromJson(Map<String, dynamic> json) {
    final draft = ImportDraft(
      id: json['id'] as String,
      trackId: json['trackId'] as String,
      sourceId: json['sourceId'] as String,
      path: json['path'] as String,
      filename: json['filename'] as String,
    );
    draft.fields = Map<String, String>.from(json['fields'] as Map);
    draft.preparationError = json['preparationError'] as String?;
    draft.submissionError = json['submissionError'] as String?;
    draft.artwork = _coverFromJson(json['artwork']);
    draft.clearArtwork = json['clearArtwork'] as bool;
    draft.lyricsText = json['lyricsText'] as String;
    draft.lyricsFormat = json['lyricsFormat'] as String;
    draft.replaceLyrics = json['replaceLyrics'] as bool;
    draft.clearLyrics = json['clearLyrics'] as bool;
    draft.writeTags = json['writeTags'] as bool;
    draft.allowDuplicate = json['allowDuplicate'] as bool;
    draft.recoveredWithoutRequest = json['recoveredWithoutRequest'] as bool;
    if (json['request'] != null) {
      draft.request = PreparedRequest.fromJson(
        json['request'] as Map<String, dynamic>,
      );
    }
    final duplicateDecisionName = json['duplicateDecision'] as String?;
    if (duplicateDecisionName != null) {
      draft.duplicateDecision = DuplicateDecision.values.byName(
        duplicateDecisionName,
      );
      draft.duplicateOperationId = json['duplicateOperationId'] as String?;
      draft.duplicateTrackId = json['duplicateTrackId'] as String?;
      draft.duplicateExpectedRevision =
          json['duplicateExpectedRevision'] as String?;
      if (draft.duplicateOperationId == null ||
          draft.duplicateTrackId == null ||
          draft.duplicateExpectedRevision == null) {
        throw const FormatException('Неполное решение о дубликате');
      }
    }
    return draft;
  }
}

/// Captured once, before the first native commit. Retries never rebuild it from
/// the form, reparse lyrics, or reread an external artwork file.
class PreparedRequest {
  const PreparedRequest(this.edit, this.writeTags);
  final edits.MetadataEdit edit;
  final bool writeTags;

  Map<String, Object?> toJson({bool forNative = false}) => {
    'writeTags': writeTags,
    'title': edit.title,
    'artist': edit.artist,
    'album': edit.album,
    'albumArtist': edit.albumArtist,
    'year': edit.year,
    'genre': edit.genre,
    'trackNumber': edit.trackNumber,
    'trackTotal': edit.trackTotal,
    'discNumber': edit.discNumber,
    'composer': edit.composer,
    'comment': edit.comment,
    'copyright': edit.copyright,
    'publisher': edit.publisher,
    'language': edit.language,
    'artwork': forNative ? edit.artwork : _coverJson(edit.artwork),
    'clearArtwork': edit.clearArtwork,
    'clearLyrics': edit.clearLyrics,
    'lyrics': edit.lyrics == null
        ? null
        : {
            'language': edit.lyrics!.language,
            'lines': [
              for (final line in edit.lyrics!.lines)
                {
                  'startMs': line.startMs?.toString(),
                  'endMs': line.endMs?.toString(),
                  'text': line.text,
                },
            ],
          },
  };

  factory PreparedRequest.fromJson(Map<String, dynamic> json) {
    final lyrics = json['lyrics'] as Map<String, dynamic>?;
    return PreparedRequest(
      edits.MetadataEdit(
        title: json['title'] as String?,
        artist: json['artist'] as String?,
        album: json['album'] as String?,
        albumArtist: json['albumArtist'] as String?,
        year: json['year'] as int?,
        genre: json['genre'] as String?,
        trackNumber: json['trackNumber'] as int?,
        trackTotal: json['trackTotal'] as int?,
        discNumber: json['discNumber'] as int?,
        composer: json['composer'] as String?,
        comment: json['comment'] as String?,
        copyright: json['copyright'] as String?,
        publisher: json['publisher'] as String?,
        language: json['language'] as String?,
        artwork: _coverFromJson(json['artwork'])?.asUnmodifiableView(),
        clearArtwork: json['clearArtwork'] as bool,
        clearLyrics: json['clearLyrics'] as bool,
        lyrics: lyrics == null
            ? null
            : content.Lyrics(
                language: lyrics['language'] as String?,
                lines: List.unmodifiable(
                  (lyrics['lines'] as List).map(
                    (line) => content.LyricLine(
                      startMs: line['startMs'] == null
                          ? null
                          : BigInt.parse(line['startMs'] as String),
                      endMs: line['endMs'] == null
                          ? null
                          : BigInt.parse(line['endMs'] as String),
                      text: line['text'] as String,
                    ),
                  ),
                ),
              ),
      ),
      json['writeTags'] as bool,
    );
  }
}
