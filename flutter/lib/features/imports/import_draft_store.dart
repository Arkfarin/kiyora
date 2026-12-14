import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../../core/bridge/generated/api/imports.dart' as native_imports;
import 'import_draft.dart';

String _encodeDraftSnapshot(Map<String, Object?> snapshot) =>
    jsonEncode(snapshot);

List<String> _encodeChangedDrafts(List<Object?> drafts) =>
    drafts.map(jsonEncode).toList(growable: false);

Object? _freezeDraftValue(
  Object? value, [
  Map<Uint8List, Uint8List>? copiedBytes,
]) {
  if (value is Uint8List) {
    final copies = copiedBytes ?? HashMap<Uint8List, Uint8List>.identity();
    return copies.putIfAbsent(value, () => Uint8List.fromList(value));
  }
  if (value is Map) {
    return value.map(
      (key, item) => MapEntry(key, _freezeDraftValue(item, copiedBytes)),
    );
  }
  if (value is List) {
    return value
        .map((item) => _freezeDraftValue(item, copiedBytes))
        .toList(growable: false);
  }
  // Scalar values are immutable. Serialized cover data is already a string.
  return value;
}

class _EncodedNativeDelta {
  const _EncodedNativeDelta(this.rows, this.covers);
  final List<String> rows;
  final Map<String, Uint8List> covers;
}

_EncodedNativeDelta _encodeNativeDelta(List<Object?> drafts) {
  final digestsByBytes = HashMap<Uint8List, String>.identity();
  final digestsByBase64 = <String, String>{};
  final covers = <String, Uint8List>{};
  final rows = <String>[];

  void extract(Map<String, dynamic> object) {
    final cover = object.remove('artwork');
    if (cover == null) return;
    late final String digest;
    if (cover is Uint8List) {
      digest = digestsByBytes.putIfAbsent(
        cover,
        () => sha256.convert(cover).toString(),
      );
      covers.putIfAbsent(digest, () => cover);
    } else if (cover is String) {
      digest = digestsByBase64.putIfAbsent(cover, () {
        final bytes = base64Decode(cover);
        final hash = sha256.convert(bytes).toString();
        covers.putIfAbsent(hash, () => bytes);
        return hash;
      });
    } else {
      throw const FormatException('Invalid draft artwork value');
    }
    object['artworkDigest'] = digest;
  }

  for (final original in drafts) {
    final entry = Map<String, dynamic>.from(original as Map);
    extract(entry);
    final request = entry['request'];
    if (request is Map) {
      final nested = Map<String, dynamic>.from(request);
      extract(nested);
      entry['request'] = nested;
    }
    rows.add(jsonEncode(entry));
  }
  return _EncodedNativeDelta(rows, covers);
}

/// A UI recovery file, scoped to both profile and Vault. No audio or backend
/// job state is copied here. A failed write must prevent the first submission.
class ImportDraftStore {
  ImportDraftStore(this.file, {String? sessionId, String? vaultId})
    : _sessionId = sessionId,
      _vaultId = vaultId;
  final File file;
  final String? _sessionId;
  final String? _vaultId;
  bool get native => _sessionId != null && _vaultId != null;

  /// Set from the same platform directory used by UI preferences. Android has
  /// no reliable HOME/XDG path, so keep recovery data inside private app files.
  static String? applicationDataDirectory;
  // Session teardown can flush a draft while a new session opens this store.
  // Share the queue by path so neither instance reads stale data or races the
  // other's temporary-file rename. Entries disappear once the queue drains.
  static final Map<String, Future<void>> _pending = {};
  static final Map<String, Future<void>> _pendingMigrations = {};
  // Prefixes are scoped to one application data directory AND one profile.
  // A pending deletion fences saves already enqueued by disposed import routes.
  static final Set<String> _blockedPrefixes = {};
  String get _key => file.absolute.uri.normalizePath().toFilePath();
  bool get _blocked => _blockedPrefixes.any(_key.startsWith);

  static String _profilePrefix(String root, String profileId) {
    final encoded = base64Url
        .encode(utf8.encode(profileId))
        .replaceAll('=', '');
    // A directory URI ends with '/', so normalize a file prefix instead of
    // introducing a double separator that would silently disable the fence.
    return File('$root/flutter-import-drafts/$encoded-').absolute.uri
        .normalizePath()
        .toFilePath();
  }

  static void blockProfile(String root, String profileId) =>
      _blockedPrefixes.add(_profilePrefix(root, profileId));

  static void unblockProfile(String root, String profileId) =>
      _blockedPrefixes.remove(_profilePrefix(root, profileId));

  /// Linux recovery drafts historically reside in XDG_STATE_HOME, while UI
  /// preferences and caches live in XDG_CONFIG_HOME. Profile deletion must
  /// clean both roots. Do not move the recovery path without a data migration.
  static String recoveryRoot() {
    final env = Platform.environment;
    final isolated = env['KIYORA_DATA_DIR'];
    final home = env['HOME'];
    final stateHome = env['XDG_STATE_HOME'];
    if (isolated != null && isolated.isNotEmpty) return isolated;
    if (Platform.isAndroid) {
      return applicationDataDirectory ??
          (throw const FileSystemException(
            'Import draft recovery directory unavailable',
          ));
    }
    if (stateHome != null && stateHome.startsWith('/')) {
      return '$stateHome/kiyora';
    }
    if (home != null && home.startsWith('/')) {
      return '$home/.local/state/kiyora';
    }
    throw const FileSystemException(
      'Import draft recovery directory unavailable',
    );
  }

  /// Clean all Vault-specific recovery drafts for one deleted local profile.
  /// Runs only after native profile deletion was confirmed. Existing writes
  /// drain before files are removed and no stale write may recreate them.
  static Future<void> deleteProfile(String root, String profileId) async {
    final prefix = _profilePrefix(root, profileId);
    _blockedPrefixes.add(prefix);
    await Future.wait([
      for (final entry in _pending.entries)
        if (entry.key.startsWith(prefix)) entry.value,
    ]);
    final directory = Directory('$root/flutter-import-drafts');
    if (!await directory.exists()) return;
    await for (final entity in directory.list(followLinks: false)) {
      final path = entity.absolute.uri.normalizePath().toFilePath();
      if (!path.startsWith(prefix) ||
          !(path.endsWith('.json') || path.endsWith('.json.tmp'))) {
        continue;
      }
      if (await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw FileSystemException('Invalid import draft recovery file', path);
      }
      await File(path).delete();
    }
  }

  factory ImportDraftStore.forProfile(
    String profile,
    String? vault, {
    String? sessionId,
  }) {
    final root = recoveryRoot();
    String key(String value) =>
        base64Url.encode(utf8.encode(value)).replaceAll('=', '');
    return ImportDraftStore(
      File(
        '$root/flutter-import-drafts/${key(profile)}-${key(vault ?? '')}.json',
      ),
      sessionId: sessionId,
      vaultId: vault,
    );
  }

  Future<List<Map<String, dynamic>>> read() async {
    if (_blocked) throw StateError('Profile deletion is in progress');
    await _pending[_key];
    if (_blocked) throw StateError('Profile deletion is in progress');
    if (native) {
      await _migrateLegacy();
      final rows = await native_imports.draftRows(
        sessionId: _sessionId!,
        vaultId: _vaultId!,
      );
      if (_blocked) throw StateError('Profile deletion is in progress');
      final drafts = [
        for (final row in rows)
          Map<String, dynamic>.from(jsonDecode(row.json) as Map),
      ];
      final uniqueDigests = <String>{};
      for (final draft in drafts) {
        final editor = draft['artworkDigest'];
        if (editor is String) uniqueDigests.add(editor);
        final request = draft['request'];
        if (request is Map && request['artworkDigest'] is String) {
          uniqueDigests.add(request['artworkDigest'] as String);
        }
      }
      final images = <String, Uint8List>{};
      final digests = uniqueDigests.toList(growable: false);
      // Each image is fetched only once, and each FRB transfer has at most two
      // 12 MiB images. ImportDraft.fromJson accepts the shared Uint8List.
      for (var i = 0; i < digests.length; i += 2) {
        final batch = digests.skip(i).take(2).toList(growable: false);
        final covers = await native_imports.draftCovers(
          sessionId: _sessionId,
          vaultId: _vaultId,
          digests: batch,
        );
        if (covers.length != batch.length) {
          throw const FormatException('Incomplete import artwork recovery');
        }
        for (final cover in covers) {
          images[cover.digest] = cover.bytes;
        }
        if (_blocked) throw StateError('Profile deletion is in progress');
      }
      void hydrate(Map<String, dynamic> draft) {
        final digest = draft.remove('artworkDigest');
        if (digest is String) {
          final cover = images[digest];
          if (cover == null) {
            throw const FormatException('Missing draft artwork blob');
          }
          draft['artwork'] = cover;
        }
      }

      for (final draft in drafts) {
        hydrate(draft);
        final request = draft['request'];
        if (request is Map<String, dynamic>) hydrate(request);
      }
      return drafts;
    }
    return _readLegacy();
  }

  Future<List<Map<String, dynamic>>> _readLegacy() async {
    final fileType = await FileSystemEntity.type(file.path, followLinks: false);
    if (fileType == FileSystemEntityType.notFound) return [];
    if (fileType != FileSystemEntityType.file) {
      throw FileSystemException('Unsafe legacy import draft file', file.path);
    }
    final json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    if (json['version'] != 1)
      throw const FormatException('Неизвестный формат черновиков импорта');
    return (json['drafts'] as List).cast<Map<String, dynamic>>();
  }

  /// Persist the source JSON until the entire native import is committed. On
  /// restart, INSERT OR IGNORE + deletion tombstones make any replay safe.
  Future<void> _migrateLegacy() {
    final key = _key;
    final pending = _pendingMigrations[key];
    if (pending != null) return pending;
    final next = _runLegacyMigration();
    _pendingMigrations[key] = next;
    return next.whenComplete(() {
      if (identical(_pendingMigrations[key], next)) {
        _pendingMigrations.remove(key);
      }
    });
  }

  Future<void> _runLegacyMigration() async {
    if (!native || !await file.exists()) return;
    final data = await _readLegacy();
    for (final draft in data) {
      final decoded = ImportDraft.fromJson(draft);
      decoded.dispose();
    }
    const chunkSize = 500;
    for (var index = 0; index < data.length; index += chunkSize) {
      final chunk = data.skip(index).take(chunkSize).toList(growable: false);
      final encoded = await compute(
        _encodeChangedDrafts,
        chunk.map<Object?>((draft) => _freezeDraftValue(draft)).toList(),
      );
      await native_imports.migrateDraftRows(
        sessionId: _sessionId!,
        vaultId: _vaultId!,
        rows: [
          for (var i = 0; i < chunk.length; i++)
            native_imports.DraftRow(
              id: chunk[i]['id'] as String,
              json: encoded[i],
            ),
        ],
      );
      if (_blocked) throw StateError('Profile deletion is in progress');
    }
    // A failed file deletion is harmless; the old source remains for retry.
    // It must never be removed before native SQLite has committed every row.
    await file.delete();
  }

  /// Only changed drafts cross FRB. The caller tracks dirtiness, and SQLite
  /// stores each changed row and its unique cover BLOB in one transaction.
  Future<void> writeDelta(
    List<Map<String, Object?>> changed, {
    required List<String> deleted,
  }) {
    if (!native) {
      return Future.error(
        StateError('Incremental drafts require a native vault session'),
      );
    }
    if (_blocked) {
      return Future.error(StateError('Profile deletion is in progress'));
    }
    final copies = HashMap<Uint8List, Uint8List>.identity();
    final frozen = changed
        .map((row) => _freezeDraftValue(row, copies))
        .toList(growable: false);
    final removed = List<String>.of(deleted);
    final key = _key;
    final next = (_pending[key] ?? Future<void>.value()).then((_) async {
      if (_blocked) throw StateError('Profile deletion is in progress');
      await _migrateLegacy();
      if (_blocked) throw StateError('Profile deletion is in progress');
      final encoded = await compute(_encodeNativeDelta, frozen);
      await native_imports.applyDraftDelta(
        sessionId: _sessionId!,
        vaultId: _vaultId!,
        upserts: [
          for (var i = 0; i < changed.length; i++)
            native_imports.DraftRow(
              id: changed[i]['id'] as String,
              json: encoded.rows[i],
            ),
        ],
        deletes: removed,
        covers: [
          for (final entry in encoded.covers.entries)
            native_imports.DraftCover(digest: entry.key, bytes: entry.value),
        ],
      );
    });
    final settled = next.catchError((Object _) {});
    _pending[key] = settled;
    settled.then((_) {
      if (identical(_pending[key], settled)) _pending.remove(key);
    });
    return next;
  }

  Future<void> write(List<Map<String, Object?>> drafts) {
    if (native) {
      return Future.error(
        StateError('Native import drafts must use writeDelta'),
      );
    }
    if (_blocked)
      return Future.error(StateError('Profile deletion is in progress'));
    // Drafts are snapshotted by their owner before this call. Encode large
    // collections in a worker so saving artwork and text cannot pause playback
    // controls or the Android keyboard on the UI isolate.
    final snapshot = <String, Object?>{
      'version': 1,
      'drafts': _freezeDraftValue(drafts),
    };
    final key = _key;
    final next = (_pending[key] ?? Future<void>.value()).then((_) async {
      if (_blocked) throw StateError('Profile deletion is in progress');
      final bytes = await compute(_encodeDraftSnapshot, snapshot);
      if (_blocked) throw StateError('Profile deletion is in progress');
      await file.parent.create(recursive: true);
      final temporary = File('${file.path}.tmp');
      await temporary.writeAsString(bytes, flush: true);
      if (_blocked) {
        await temporary.delete();
        throw StateError('Profile deletion is in progress');
      }
      await temporary.rename(file.path);
    });
    // A failed save must be retryable, but the caller still observes the error.
    final settled = next.catchError((Object _) {});
    _pending[key] = settled;
    settled.then((_) {
      if (identical(_pending[key], settled)) _pending.remove(key);
    });
    return next;
  }
}
