import 'dart:convert';
import 'dart:io';

/// Bounded, device-local enrichment cache. It contains only lyrics voluntarily
/// fetched for tracks opened by the user or explicitly edited in KIYORA.
/// Entries never participate in the synced Telegram projection.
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
  LyricsCacheStore({required this.directory, required this.profileId})
    : assert(_uuid.hasMatch(profileId), 'Invalid profile ID');

  static final RegExp _uuid = RegExp(r'^[0-9a-fA-F-]{36}$');
  static const int maxEntries = 250;
  static const int maxFileBytes = 8 * 1024 * 1024;
  static const Duration providerTtl = Duration(days: 7);
  static final Map<String, Future<void>> _pending = {};

  final String directory;
  final String profileId;

  File get file => File('$directory/enrichment/lyrics-$profileId.json');

  Future<Map<String, CachedLyrics>> _readAll() async {
    try {
      final target = file;
      if (!await target.exists() || await target.length() > maxFileBytes) {
        return {};
      }
      final json = jsonDecode(await target.readAsString());
      if (json is! Map<String, dynamic>) return {};
      final entries = <String, CachedLyrics>{};
      for (final entry in json.entries.take(maxEntries)) {
        if (!_uuid.hasMatch(entry.key) ||
            entry.value is! Map<String, dynamic>) {
          continue;
        }
        final candidate = CachedLyrics.fromJson(
          entry.value as Map<String, dynamic>,
        );
        if (candidate.isValid) entries[entry.key] = candidate;
      }
      return entries;
    } on FileSystemException {
      return {};
    } on FormatException {
      return {};
    }
  }

  Future<CachedLyrics?> read(
    String trackId, {
    bool includeExpired = false,
  }) async {
    if (!_uuid.hasMatch(trackId)) return null;
    final data = (await _readAll())[trackId];
    if (data == null) return null;
    if (!includeExpired &&
        !data.userOverride &&
        DateTime.now().difference(data.fetchedAt) > providerTtl) {
      return null;
    }
    return data;
  }

  Future<void> put(String trackId, CachedLyrics value) =>
      _mutate(trackId, value: value);

  /// External requests can finish after a user has edited the same song.
  /// Serialize the decision with all other cache writes so an older network
  /// response never replaces explicitly entered lyrics.
  Future<bool> putExternalIfUnmodified(
    String trackId,
    CachedLyrics value,
  ) async {
    if (!_uuid.hasMatch(trackId) || !value.isValid || value.userOverride) {
      throw const FormatException('Invalid external lyrics cache entry');
    }
    var stored = false;
    await _edit((data) {
      if (data[trackId]?.userOverride == true) return;
      data[trackId] = value;
      stored = true;
    });
    return stored;
  }

  Future<void> remove(String trackId) => _mutate(trackId);

  Future<void> clearExternalOnly() => _edit((current) {
    current.removeWhere((_, value) => !value.userOverride);
  });

  Future<void> _mutate(String trackId, {CachedLyrics? value}) {
    if (!_uuid.hasMatch(trackId) || (value != null && !value.isValid)) {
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

  Future<void> _edit(void Function(Map<String, CachedLyrics>) change) {
    final key = file.path;
    final previous = _pending[key] ?? Future<void>.value();
    final next = previous.catchError((Object _) {}).then((_) async {
      final data = await _readAll();
      change(data);
      // Evict automatically fetched entries first. A manual edit is user data
      // and must not disappear simply because many songs were opened later.
      final external =
          data.entries.where((entry) => !entry.value.userOverride).toList()
            ..sort((a, b) => a.value.fetchedAt.compareTo(b.value.fetchedAt));
      if (data.length > maxEntries) {
        for (final entry in external) {
          if (data.length <= maxEntries) break;
          data.remove(entry.key);
        }
      }
      if (data.length > maxEntries) {
        throw const FormatException('Manual lyrics cache capacity reached');
      }
      final target = file;
      await target.parent.create(recursive: true);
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
        throw const FormatException('Manual lyrics cache too large');
      final temp = File('${target.path}.tmp');
      await temp.writeAsBytes(bytes, flush: true);
      await temp.rename(target.path);
    });
    _pending[key] = next;
    return next.whenComplete(() {
      if (identical(_pending[key], next)) _pending.remove(key);
    });
  }
}
