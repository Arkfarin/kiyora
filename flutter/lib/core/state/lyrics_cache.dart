import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'lyrics_authored_store.dart';

/// Provider responses are disposable; manual text and timing corrections
/// belong to a separate durable profile-local SQLite database.
class CachedLyrics {
  const CachedLyrics({
    required this.format,
    required this.text,
    required this.source,
    required this.fetchedAt,
    this.userOverride = false,
    this.offsetMs = 0,
    this.sourceUrl,
    this.attribution,
    this.license,
  });

  final String format;
  final String text;
  final String source;
  final DateTime fetchedAt;
  final bool userOverride;
  final int offsetMs;
  final String? sourceUrl;
  final String? attribution;
  final String? license;

  bool get isValid =>
      (format == 'lrc' || format == 'plain') &&
      utf8.encode(text).length <= 128 * 1024 &&
      offsetMs >= -15000 &&
      offsetMs <= 15000;

  Map<String, dynamic> toJson() => {
    'format': format,
    'text': text,
    'source': source,
    'fetchedAt': fetchedAt.toUtc().toIso8601String(),
    'userOverride': userOverride,
    'offsetMs': offsetMs,
    if (sourceUrl != null) 'sourceUrl': sourceUrl,
    if (attribution != null) 'attribution': attribution,
    if (license != null) 'license': license,
  };

  factory CachedLyrics.fromJson(Map<String, dynamic> json) => CachedLyrics(
    format: json['format'] is String ? json['format'] as String : 'plain',
    text: json['text'] is String ? json['text'] as String : '',
    source: json['source'] is String ? json['source'] as String : 'Неизвестен',
    fetchedAt:
        DateTime.tryParse(json['fetchedAt']?.toString() ?? '') ??
        DateTime.fromMillisecondsSinceEpoch(0),
    userOverride: json['userOverride'] == true,
    offsetMs: json['offsetMs'] is int ? json['offsetMs'] as int : 0,
    sourceUrl: json['sourceUrl'] is String ? json['sourceUrl'] as String : null,
    attribution: json['attribution'] is String
        ? json['attribution'] as String
        : null,
    license: json['license'] is String ? json['license'] as String : null,
  );
}

class LyricsCacheStore {
  LyricsCacheStore({
    required this.directory,
    required this.profileId,
    String? sessionId,
    AuthoredLyricsStorage? authoredStorage,
  }) : _authored =
           authoredStorage ??
           (sessionId == null ? null : NativeAuthoredLyricsStorage(sessionId)) {
    if (!_uuid.hasMatch(profileId)) {
      throw ArgumentError.value(profileId, 'profileId', 'Invalid profile UUID');
    }
    if (directory.isEmpty) {
      throw ArgumentError.value(
        directory,
        'directory',
        'Missing cache directory',
      );
    }
  }

  static final RegExp _uuid = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  );

  /// Limits for disposable provider entries, not user-authored text.
  static const int maxEntries = 250;
  static const int maxFileBytes = 8 * 1024 * 1024;
  static const int maxLegacyBytes = 64 * 1024 * 1024;
  static const Duration providerTtl = Duration(days: 7);
  static final Map<String, Future<void>> _pending = {};
  // A profile's local deletion tombstone fences every store instance, even
  // a disposed lyrics route still holding an old asynchronous network result.
  static final Set<String> _blockedPaths = <String>{};

  static String _profilePath(String root, String profileId) {
    if (!_uuid.hasMatch(profileId)) {
      throw ArgumentError.value(profileId, 'profileId', 'Invalid profile UUID');
    }
    if (root.isEmpty) {
      throw ArgumentError.value(root, 'root', 'Missing lyrics cache root');
    }
    return File('$root/enrichment/lyrics-$profileId.json').absolute.uri
        .normalizePath()
        .toFilePath();
  }

  /// Call synchronously after persisting the profile-deletion intent, before
  /// native deletion starts. Every pending writer is fenced by its file key.
  static void blockProfile(String root, String profileId) =>
      _blockedPaths.add(_profilePath(root, profileId));

  /// Roll back the fence if Rust reports the profile still exists.
  static void unblockProfile(String root, String profileId) =>
      _blockedPaths.remove(_profilePath(root, profileId));

  /// Drain outstanding writes and remove only this profile's provider JSON,
  /// legacy manual backup and unfinished temporary files. Keep the fence
  /// after a successful deletion so late callbacks cannot recreate them.
  static Future<void> deleteProfile(String root, String profileId) async {
    final key = _profilePath(root, profileId);
    _blockedPaths.add(key);
    await _pending[key];
    final directory = Directory('$root/enrichment');
    final kind = await FileSystemEntity.type(
      directory.path,
      followLinks: false,
    );
    if (kind == FileSystemEntityType.notFound) return;
    if (kind != FileSystemEntityType.directory) {
      throw FileSystemException(
        'Unsafe lyrics cache directory',
        directory.path,
      );
    }
    for (final path in <String>[key, '$key.tmp']) {
      final fileKind = await FileSystemEntity.type(path, followLinks: false);
      if (fileKind == FileSystemEntityType.notFound) continue;
      if (fileKind != FileSystemEntityType.file) {
        throw FileSystemException('Unsafe lyrics cache recovery file', path);
      }
      await File(path).delete();
    }
    // Interrupted atomic writes use profile-specific staging directories.
    // Never delete other profiles' staged files or follow an unexpected link.
    final prefix = '.lyrics-provider-$profileId-';
    await for (final entity in directory.list(followLinks: false)) {
      final name = entity.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (!name.startsWith(prefix)) continue;
      final stagedKind = await FileSystemEntity.type(
        entity.path,
        followLinks: false,
      );
      if (stagedKind != FileSystemEntityType.directory) {
        throw FileSystemException('Unsafe lyrics staging entry', entity.path);
      }
      await Directory(entity.path).delete(recursive: true);
    }
  }

  final String directory;
  final String profileId;
  final AuthoredLyricsStorage? _authored;

  File get file => File('$directory/enrichment/lyrics-$profileId.json');

  static Map<String, CachedLyrics> _decode(Uint8List bytes) {
    final json = jsonDecode(utf8.decode(bytes));
    if (json is! Map<String, dynamic>) {
      throw const FormatException('Invalid lyrics cache root');
    }
    final entries = <String, CachedLyrics>{};
    // Read all existing manual records, including those beyond the old 250 cap.
    for (final entry in json.entries) {
      final raw = entry.value;
      final manual = raw is Map<String, dynamic> && raw['userOverride'] == true;
      if (!_uuid.hasMatch(entry.key) || raw is! Map<String, dynamic>) {
        if (manual) throw const FormatException('Invalid manual lyrics entry');
        continue;
      }
      if (manual) {
        // Do not silently replace a malformed legacy offset or original text
        // with fromJson's safe display defaults before deleting JSON backup.
        final timestamp = raw['fetchedAt'];
        if (raw['format'] is! String ||
            !const ['plain', 'lrc'].contains(raw['format']) ||
            raw['text'] is! String ||
            raw['source'] is! String ||
            timestamp is! String ||
            DateTime.tryParse(timestamp) == null ||
            raw['offsetMs'] is! int ||
            const [
              'sourceUrl',
              'attribution',
              'license',
            ].any((key) => raw[key] != null && raw[key] is! String)) {
          throw const FormatException('Malformed user-authored lyrics');
        }
      }
      final candidate = CachedLyrics.fromJson(raw);
      if (!candidate.isValid) {
        if (manual) throw const FormatException('Invalid manual lyrics entry');
        continue;
      }
      entries[entry.key] = candidate;
    }
    return entries;
  }

  Future<Map<String, CachedLyrics>> _readAll({bool strict = false}) async {
    try {
      final target = file;
      final type = await FileSystemEntity.type(target.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) return {};
      if (type != FileSystemEntityType.file) {
        throw FileSystemException('Unsafe lyrics cache file', target.path);
      }
      final handle = await target.open(mode: FileMode.read);
      late Uint8List bytes;
      try {
        if (await handle.length() > maxLegacyBytes) {
          throw const FormatException('Legacy lyrics cache is too large');
        }
        bytes = await handle.read(maxLegacyBytes + 1);
      } finally {
        await handle.close();
      }
      if (bytes.length > maxLegacyBytes) {
        throw const FormatException('Legacy lyrics cache is too large');
      }
      return bytes.length > 128 * 1024
          ? await Isolate.run(() => _decode(bytes))
          : _decode(bytes);
    } on FileSystemException {
      if (strict) rethrow;
      return {};
    } on FormatException {
      if (strict) rethrow;
      return {};
    }
  }

  static AuthoredLyricsRecord _toAuthored(String id, CachedLyrics value) =>
      AuthoredLyricsRecord(
        trackId: id,
        format: value.format,
        text: value.text,
        source: value.source,
        fetchedAt: value.fetchedAt,
        offsetMs: value.offsetMs,
        sourceUrl: value.sourceUrl,
        attribution: value.attribution,
        license: value.license,
      );

  static CachedLyrics _fromAuthored(AuthoredLyricsRecord value) => CachedLyrics(
    format: value.format,
    text: value.text,
    source: value.source,
    fetchedAt: value.fetchedAt,
    userOverride: true,
    offsetMs: value.offsetMs,
    sourceUrl: value.sourceUrl,
    attribution: value.attribution,
    license: value.license,
  );

  Future<void> _migrate(Map<String, CachedLyrics> entries) async {
    final authored = _authored;
    if (authored == null) return;
    final manual = [
      for (final entry in entries.entries)
        if (entry.value.userOverride) _toAuthored(entry.key, entry.value),
    ];
    if (manual.isEmpty) return;
    // Import is one SQLite transaction. A retry cannot overwrite newer edits.
    await authored.importIfAbsent(manual);
    entries.removeWhere((_, value) => value.userOverride);
    try {
      await _writeAll(entries);
    } on FileSystemException {
      // The SQLite commit has succeeded. Retain the legacy source as a
      // recoverable backup if the provider-cache directory is read-only.
    }
  }

  Future<T> _serialize<T>(Future<T> Function() action) {
    final key = _profilePath(directory, profileId);
    if (_blockedPaths.contains(key)) {
      return Future<T>.error(StateError('Profile deletion is in progress'));
    }
    final previous = _pending[key] ?? Future<void>.value();
    final next = previous.catchError((Object _) {}).then((_) {
      if (_blockedPaths.contains(key)) {
        throw StateError('Profile deletion is in progress');
      }
      return action();
    });
    final settled = next.then<void>(
      (_) {},
      onError: (Object _, StackTrace __) {},
    );
    _pending[key] = settled;
    settled.then((_) {
      if (identical(_pending[key], settled)) _pending.remove(key);
    });
    return next;
  }

  Future<CachedLyrics?> read(String trackId, {bool includeExpired = false}) {
    if (!_uuid.hasMatch(trackId)) return Future.value();
    return _serialize(() async {
      // User SQLite is authoritative and readable even when the disposable
      // provider JSON is corrupt, unavailable or read-only.
      final saved = await _authored?.read(trackId);
      if (saved != null) {
        try {
          // Finish any still-pending legacy migration for other tracks too.
          // A broken provider file cannot override or hide this SQLite value.
          final legacy = await _readAll(strict: true);
          await _migrate(legacy);
        } catch (_) {
          // Leave the original file intact for a future migration/recovery.
        }
        return _fromAuthored(saved);
      }
      final entries = await _readAll(strict: _authored != null);
      await _migrate(entries);
      final manual = await _authored?.read(trackId);
      if (manual != null) return _fromAuthored(manual);
      final value = entries[trackId];
      if (value == null ||
          (!includeExpired &&
              !value.userOverride &&
              DateTime.now().difference(value.fetchedAt) > providerTtl)) {
        return null;
      }
      return value;
    });
  }

  Future<void> put(String trackId, CachedLyrics value) {
    if (!_uuid.hasMatch(trackId) || !value.isValid) {
      return Future.error(const FormatException('Invalid lyrics cache entry'));
    }
    if (!value.userOverride) return _mutate(trackId, value: value);
    return _serialize(() async {
      final authored = _authored;
      if (authored == null) {
        throw StateError('A native profile session is required to save lyrics');
      }
      // This write is intentionally independent of any provider JSON problem.
      // A later migration uses INSERT OR IGNORE to preserve the new edit.
      await authored.save(_toAuthored(trackId, value));
    });
  }

  /// External requests can finish after a user has edited the same song.
  /// Serialize the decision with all other cache writes so an older network
  /// response never replaces explicitly entered lyrics.
  Future<bool> putExternalIfUnmodified(String trackId, CachedLyrics value) {
    if (!_uuid.hasMatch(trackId) || !value.isValid || value.userOverride) {
      throw const FormatException('Invalid external lyrics cache entry');
    }
    return _serialize(() async {
      final data = await _readAll(strict: true);
      await _migrate(data);
      if (data[trackId]?.userOverride == true ||
          await _authored?.read(trackId) != null) {
        return false;
      }
      data[trackId] = value;
      await _writeAll(data);
      return true;
    });
  }

  Future<void> remove(String trackId) {
    if (!_uuid.hasMatch(trackId)) {
      return Future.error(const FormatException('Invalid lyrics cache entry'));
    }
    return _serialize(() async {
      await _authored?.remove(trackId);
      try {
        final data = await _readAll(strict: true);
        await _migrate(data);
        if (data.remove(trackId) != null) await _writeAll(data);
      } on FormatException {
        // SQLite's deletion tombstone prevents a stale JSON replay. A corrupt
        // provider cache must not block restoring the original user text.
      } on FileSystemException {
        // Keep an unreadable or unsafe legacy file unchanged for recovery.
      }
    });
  }

  Future<void> clearExternalOnly() => _edit((current) {
    current.removeWhere((_, value) => !value.userOverride);
  });

  Future<void> _mutate(String trackId, {CachedLyrics? value}) {
    if (!_uuid.hasMatch(trackId) ||
        (value != null && (!value.isValid || value.userOverride))) {
      return Future.error(const FormatException('Invalid lyrics cache entry'));
    }
    return _edit((data) {
      if (value == null) {
        data.remove(trackId);
      } else {
        data[trackId] = value;
      }
    });
  }

  Future<void> _edit(void Function(Map<String, CachedLyrics>) change) =>
      _serialize(() async {
        final data = await _readAll(strict: true);
        await _migrate(data);
        change(data);
        await _writeAll(data);
      });

  Future<void> _writeAll(Map<String, CachedLyrics> data) async {
    // Provider-only limits: legacy manual entries (before migration) never
    // count towards eviction and are not silently discarded.
    final external =
        data.entries.where((entry) => !entry.value.userOverride).toList()
          ..sort((a, b) => a.value.fetchedAt.compareTo(b.value.fetchedAt));
    if (external.length > maxEntries) {
      var remaining = external.length;
      for (final entry in external) {
        if (remaining <= maxEntries) break;
        data.remove(entry.key);
        remaining--;
      }
    }
    final target = file;
    List<int> encode() => utf8.encode(
      jsonEncode(<String, Object>{
        for (final entry in data.entries) entry.key: entry.value.toJson(),
      }),
    );
    var bytes = encode();
    if (bytes.length > maxFileBytes) {
      for (final entry in external) {
        if (bytes.length <= maxFileBytes) break;
        if (data.remove(entry.key) != null) bytes = encode();
      }
    }
    if (bytes.length > maxFileBytes)
      throw const FormatException('Provider lyrics cache too large');
    final parentType = await FileSystemEntity.type(
      target.parent.path,
      followLinks: false,
    );
    if (parentType != FileSystemEntityType.notFound &&
        parentType != FileSystemEntityType.directory) {
      throw FileSystemException(
        'Unsafe lyrics cache directory',
        target.parent.path,
      );
    }
    await target.parent.create(recursive: true);
    final targetType = await FileSystemEntity.type(
      target.path,
      followLinks: false,
    );
    if (targetType != FileSystemEntityType.notFound &&
        targetType != FileSystemEntityType.file) {
      throw FileSystemException('Unsafe lyrics cache file', target.path);
    }
    final staged = await target.parent.createTemp(
      '.lyrics-provider-$profileId-',
    );
    try {
      final temporary = File('${staged.path}/lyrics.json');
      await temporary.writeAsBytes(bytes, flush: true);
      if (_blockedPaths.contains(_profilePath(directory, profileId))) {
        throw StateError('Profile deletion is in progress');
      }
      await temporary.rename(target.path);
    } finally {
      await staged.delete(recursive: true);
    }
  }
}
