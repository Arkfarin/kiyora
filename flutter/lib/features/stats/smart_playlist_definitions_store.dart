import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

/// Relative listening windows are saved as days, not a frozen timestamp.
class SmartPlaylistDefinition {
  const SmartPlaylistDefinition({
    required this.id,
    required this.name,
    this.genre,
    this.artist,
    this.minDurationMs,
    this.maxDurationMs,
    this.minPlays,
    this.lastListenedDays = 0,
    this.favoriteSet,
    this.offlineOnly = false,
  });

  final String id, name;
  final String? genre, artist, favoriteSet;
  final int? minDurationMs, maxDurationMs, minPlays;
  final int lastListenedDays;
  final bool offlineOnly;

  SmartPlaylistDefinition withIdentity(String id, String name) =>
      SmartPlaylistDefinition(
        id: id,
        name: name.trim(),
        genre: genre,
        artist: artist,
        minDurationMs: minDurationMs,
        maxDurationMs: maxDurationMs,
        minPlays: minPlays,
        lastListenedDays: lastListenedDays,
        favoriteSet: favoriteSet,
        offlineOnly: offlineOnly,
      );

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'genre': genre,
    'artist': artist,
    'minDurationMs': minDurationMs,
    'maxDurationMs': maxDurationMs,
    'minPlays': minPlays,
    'lastListenedDays': lastListenedDays,
    'favoriteSet': favoriteSet,
    'offlineOnly': offlineOnly,
  };

  factory SmartPlaylistDefinition.fromJson(Map<String, dynamic> json) {
    String? optional(String key) {
      final value = json[key];
      if (value == null) return null;
      if (value is! String || value.trim().isEmpty || value.length > 128) {
        throw const FormatException('Invalid rule text');
      }
      return value;
    }

    int? number(String key, int max) {
      final value = json[key];
      if (value == null) return null;
      if (value is! int || value < 0 || value > max) {
        throw const FormatException('Invalid numeric rule');
      }
      return value;
    }

    final id = json['id'];
    final name = json['name'];
    final days = json['lastListenedDays'] ?? 0;
    final offline = json['offlineOnly'] ?? false;
    final min = number('minDurationMs', 86400000);
    final max = number('maxDurationMs', 86400000);
    if (id is! String ||
        !SmartPlaylistDefinitionsStore.isUuid(id) ||
        name is! String ||
        name.trim().isEmpty ||
        name.length > 80 ||
        ![0, 7, 30, 365].contains(days) ||
        offline is! bool ||
        (min != null && (min % 1000 != 0 || (max != null && min > max))) ||
        (max != null && max % 1000 != 0)) {
      throw const FormatException('Invalid smart playlist definition');
    }
    return SmartPlaylistDefinition(
      id: id.toLowerCase(),
      name: name.trim(),
      genre: optional('genre'),
      artist: optional('artist'),
      favoriteSet: optional('favoriteSet'),
      minDurationMs: min,
      maxDurationMs: max,
      minPlays: number('minPlays', 1000000000),
      lastListenedDays: days as int,
      offlineOnly: offline,
    );
  }
}

/// Device-local named collections. Never writes to the vault or Telegram.
/// Mutations are serialized across instances addressing the same file.
class SmartPlaylistDefinitionsStore {
  SmartPlaylistDefinitionsStore({
    required String directory,
    required String profileId,
  }) : directory = Directory(directory).absolute.path,
       profileId = profileId.toLowerCase() {
    if (!isUuid(profileId))
      throw ArgumentError.value(profileId, 'profileId', 'Expected UUID');
  }

  final String directory, profileId;
  static const maxDefinitions = 50;
  static const maxFileBytes = 256 * 1024;
  static final _uuid = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  );
  static bool isUuid(String value) => _uuid.hasMatch(value);
  static final _pending = <String, Future<void>>{};
  static final _blocked = <String>{};
  static final _random = Random.secure();

  File get file => File('$directory/smart-playlists/$profileId.json');
  String get storageKey => file.path;

  static String _profileFile(String root, String profileId) =>
      File('$root/smart-playlists/${profileId.toLowerCase()}.json').absolute.uri
          .normalizePath()
          .toFilePath();

  static void blockProfile(String root, String profileId) =>
      _blocked.add(_profileFile(root, profileId));

  static void unblockProfile(String root, String profileId) =>
      _blocked.remove(_profileFile(root, profileId));

  /// Block late writes and remove the deleted profile's smart playlists and
  /// interrupted temporary files. All other profile definitions are retained.
  static Future<void> deleteProfile(String root, String profileId) async {
    if (!isUuid(profileId)) throw ArgumentError.value(profileId, 'profileId');
    final target = _profileFile(root, profileId);
    _blocked.add(target);
    await _pending[target];
    final directory = Directory('$root/smart-playlists');
    if (!await directory.exists()) return;
    await for (final entity in directory.list(followLinks: false)) {
      final path = entity.absolute.uri.normalizePath().toFilePath();
      if (path != target &&
          !(path.startsWith('$target.') && path.endsWith('.tmp'))) {
        continue;
      }
      if (await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw FileSystemException('Invalid smart-playlist file', path);
      }
      await File(path).delete();
    }
  }

  static String _id() {
    final bytes = List.generate(16, (_) => _random.nextInt(256));
    bytes[6] = (bytes[6] & 15) | 64;
    bytes[8] = (bytes[8] & 63) | 128;
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
  }

  /// Legacy unversioned arrays are accepted; next explicit mutation writes v1.
  /// Malformed or unsupported data is rejected, never silently overwritten.
  Future<List<SmartPlaylistDefinition>> _read() async {
    final target = file;
    if (!await target.exists()) return [];
    final handle = await target.open();
    try {
      final bytes = await handle.read(maxFileBytes + 1);
      if (bytes.length > maxFileBytes)
        throw const FormatException('Smart playlists file too large');
      final decoded = jsonDecode(utf8.decode(bytes));
      final Object? rows;
      if (decoded is List) {
        rows = decoded;
      } else if (decoded is Map<String, dynamic> && decoded['version'] == 1) {
        rows = decoded['definitions'];
      } else {
        throw const FormatException('Unsupported smart playlists schema');
      }
      if (rows is! List || rows.length > maxDefinitions) {
        throw const FormatException('Invalid smart playlists list');
      }
      final ids = <String>{};
      return [
        for (final row in rows)
          if (row is Map<String, dynamic>)
            _unique(SmartPlaylistDefinition.fromJson(row), ids)
          else
            throw const FormatException('Invalid smart playlist row'),
      ];
    } finally {
      await handle.close();
    }
  }

  static SmartPlaylistDefinition _unique(
    SmartPlaylistDefinition value,
    Set<String> ids,
  ) {
    if (!ids.add(value.id))
      throw const FormatException('Duplicate playlist ID');
    return value;
  }

  Future<List<SmartPlaylistDefinition>> read() async {
    if (_blocked.contains(storageKey))
      throw StateError('Profile deletion in progress');
    await _pending[storageKey];
    if (_blocked.contains(storageKey))
      throw StateError('Profile deletion in progress');
    return List.unmodifiable(await _read());
  }

  Future<List<SmartPlaylistDefinition>> create(
    SmartPlaylistDefinition definition,
  ) => _mutate((items) {
    if (items.length >= maxDefinitions)
      throw StateError('Smart playlist capacity reached');
    final ids = items.map((item) => item.id).toSet();
    String id;
    do {
      id = _id();
    } while (ids.contains(id));
    items.add(
      SmartPlaylistDefinition.fromJson(
        definition.withIdentity(id, definition.name).toJson(),
      ),
    );
  });

  Future<List<SmartPlaylistDefinition>> update(
    String id,
    SmartPlaylistDefinition definition,
  ) => _mutate((items) {
    final index = items.indexWhere((item) => item.id == id);
    if (index < 0) throw StateError('Smart playlist no longer exists');
    items[index] = SmartPlaylistDefinition.fromJson(
      definition.withIdentity(id, definition.name).toJson(),
    );
  });

  Future<List<SmartPlaylistDefinition>> rename(String id, String name) =>
      _mutate((items) {
        final index = items.indexWhere((item) => item.id == id);
        if (index < 0) throw StateError('Smart playlist no longer exists');
        items[index] = SmartPlaylistDefinition.fromJson(
          items[index].withIdentity(id, name).toJson(),
        );
      });

  Future<List<SmartPlaylistDefinition>> delete(String id) => _mutate((items) {
    items.removeWhere((item) => item.id == id);
  });

  Future<List<SmartPlaylistDefinition>> _mutate(
    void Function(List<SmartPlaylistDefinition>) change,
  ) {
    final key = storageKey;
    if (_blocked.contains(key)) {
      return Future.error(StateError('Profile deletion in progress'));
    }
    final previous = _pending[key] ?? Future<void>.value();
    final result = previous.then((_) async {
      if (_blocked.contains(key))
        throw StateError('Profile deletion in progress');
      final items = await _read();
      change(items);
      final bytes = utf8.encode(
        jsonEncode({
          'version': 1,
          'definitions': items.map((item) => item.toJson()).toList(),
        }),
      );
      if (bytes.length > maxFileBytes)
        throw const FormatException('Smart playlists file too large');
      final target = file;
      await target.parent.create(recursive: true);
      final temp = File('${target.path}.${_id()}.tmp');
      try {
        if (_blocked.contains(key))
          throw StateError('Profile deletion in progress');
        await temp.writeAsBytes(bytes, flush: true);
        if (_blocked.contains(key))
          throw StateError('Profile deletion in progress');
        await temp.rename(target.path);
      } finally {
        if (await temp.exists()) await temp.delete();
      }
      return List<SmartPlaylistDefinition>.unmodifiable(items);
    });
    // Queue completion must not propagate prior failed operations.
    final tail = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace __) {},
    );
    _pending[key] = tail;
    unawaited(
      tail.whenComplete(() {
        if (identical(_pending[key], tail)) _pending.remove(key);
      }),
    );
    return result;
  }
}
