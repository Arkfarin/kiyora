import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';

import '../bridge/generated/api/content.dart' as content;
import '../bridge/generated/api/music_intelligence.dart' as mi;

final _uuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);
final _digest = RegExp(r'^[0-9a-f]{64}$');

String _sha(String value) => sha256.convert(utf8.encode(value)).toString();

/// Includes the exact inputs to Rust's track query. Local optimistic metadata
/// edits retain the authoritative revision, so revision alone is insufficient.
class EnrichmentCacheKey {
  EnrichmentCacheKey({
    required this.vaultId,
    required content.TrackDetail track,
    required this.wikidata,
    required this.commons,
  }) : trackId = track.id,
       revision = track.revision,
       queryDigest = _sha(
         jsonEncode([
           track.metadata.title,
           track.metadata.artist,
           track.metadata.album,
           (track.metadata.durationMs ~/ BigInt.from(1000)).toString(),
         ]),
       );

  final String vaultId, trackId, revision, queryDigest;
  final bool wikidata, commons;

  bool get valid =>
      _uuid.hasMatch(vaultId) &&
      _uuid.hasMatch(trackId) &&
      RegExp(r'^[0-9]{1,20}$').hasMatch(revision);

  String get identity => '$vaultId/$trackId/$revision/$queryDigest';

  String entry(String kind) =>
      '$identity/$kind${kind == 'artist' ? '/$wikidata/$commons' : ''}';
}

class CachedEnrichment {
  const CachedEnrichment({this.artist, this.artwork, this.recording});

  final mi.ExternalArtist? artist;
  final mi.ExternalArtwork? artwork;
  final mi.ExternalRecording? recording;

  bool get empty => artist == null && artwork == null && recording == null;
}

/// Device-local optional provider results, never Telegram state or raw query
/// metadata. One bounded file per profile, independently expiring components.
/// Only the currently requested track is decoded; no library traversal.
class EnrichmentCacheStore {
  EnrichmentCacheStore({
    required this.directory,
    required this.profileId,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now,
       _generation =
           _generations[File('$directory/enrichment/track-$profileId.json')
               .absolute
               .path] ??
           0;

  static const maxEntries = 96;
  static const maxFileBytes = 8 * 1024 * 1024;
  static const maxImageBytes = 2 * 1024 * 1024;
  static const providerTtl = Duration(days: 7);
  static final _pending = <String, Future<void>>{};
  static final _generations = <String, int>{};

  final String directory, profileId;
  final DateTime Function() _clock;
  final int _generation;
  bool get _valid => directory.isNotEmpty && _uuid.hasMatch(profileId);
  bool supports(EnrichmentCacheKey key) => _valid && key.valid;
  File get file => File('$directory/enrichment/track-$profileId.json');
  String get _path => file.absolute.path;
  bool get _current => (_generations[_path] ?? 0) == _generation;

  Future<CachedEnrichment> read(
    EnrichmentCacheKey key, {
    bool artist = true,
    bool artwork = true,
    bool recording = true,
  }) async {
    if (!_valid || !key.valid || !_current) return const CachedEnrichment();
    await _pending[_path];
    final entries = await _readAll();
    Future<T?> get<T>(
      String kind,
      T Function(Map<String, dynamic>) decode,
    ) async {
      final raw = entries[key.entry(kind)];
      if (raw == null) return null;
      try {
        final value = decode(raw['data'] as Map<String, dynamic>);
        if (value is mi.ExternalArtist && value.image != null) {
          if (!key.wikidata ||
              !key.commons ||
              !await _safeImage(value.image!, value.imageMime!))
            return null;
        }
        if (value is mi.ExternalArtist &&
            !key.wikidata &&
            value.description != null)
          return null;
        if (value is mi.ExternalArtwork &&
            !await _safeImage(value.bytes, value.mime))
          return null;
        return value;
      } catch (_) {
        return null;
      }
    }

    final result = CachedEnrichment(
      artist: artist ? await get('artist', _artistFromJson) : null,
      artwork: artwork ? await get('artwork', _artworkFromJson) : null,
      recording: recording ? await get('recording', _recordingFromJson) : null,
    );
    return _current ? result : const CachedEnrichment();
  }

  /// Only successful Rust responses are passed here. Null/error responses
  /// never create negative entries or refresh an existing component's TTL.
  Future<void> put(
    EnrichmentCacheKey key,
    CachedEnrichment value, {
    bool Function()? isCurrent,
  }) async {
    bool current() => _current && (isCurrent?.call() ?? true);
    if (!_valid || !key.valid || value.empty || !current()) return;
    final additions = <String, Map<String, dynamic>>{};
    final now = _clock().toUtc().millisecondsSinceEpoch;
    void add(String kind, Map<String, dynamic> data) {
      final id = key.entry(kind);
      additions[id] = {
        'time': now,
        'data': data,
        'checksum': _sha(jsonEncode([profileId, id, now, data])),
      };
    }

    // Validate independently so malformed/oversized content cannot discard
    // another provider's valid result.
    if (value.artist case final artist?) {
      try {
        final data = _artistJson(artist, key);
        final parsed = _artistFromJson(data);
        if (parsed.image == null ||
            await _safeImage(parsed.image!, parsed.imageMime!)) {
          add('artist', data);
        }
      } catch (_) {
        // Optional cache, not a source of UI failures.
      }
    }
    if (value.artwork case final artwork?) {
      try {
        if (await _safeImage(artwork.bytes, artwork.mime)) {
          final data = _artworkJson(artwork);
          _artworkFromJson(data);
          add('artwork', data);
        }
      } catch (_) {}
    }
    if (value.recording case final recording?) {
      try {
        final data = _recordingJson(recording);
        _recordingFromJson(data);
        add('recording', data);
      } catch (_) {}
    }
    if (additions.isEmpty || !current()) return;
    await _serialize(() async {
      if (!current()) return;
      final entries = await _readAll();
      entries.addAll(additions);
      await _write(entries, current);
    });
  }

  /// Explicit profile-local deletion. Invalidate stores that were created
  /// before clearing, including requests still waiting on a Rust response.
  Future<void> clear() async {
    if (!_valid) return;
    _generations[_path] = (_generations[_path] ?? 0) + 1;
    await _serialize(() async {
      if (await _safeParent(create: false) &&
          await FileSystemEntity.type(file.path, followLinks: false) ==
              FileSystemEntityType.file) {
        await file.delete();
      }
    });
  }

  Future<void> _serialize(Future<void> Function() action) {
    final path = _path;
    final next = (_pending[path] ?? Future<void>.value()).then((_) => action());
    final settled = next.catchError((Object _) {});
    _pending[path] = settled;
    settled.then((_) {
      if (identical(_pending[path], settled)) _pending.remove(path);
    });
    return next;
  }

  Future<bool> _safeParent({required bool create}) async {
    final type = await FileSystemEntity.type(
      file.parent.path,
      followLinks: false,
    );
    if (type == FileSystemEntityType.directory) return true;
    if (type != FileSystemEntityType.notFound || !create) return false;
    await file.parent.create(recursive: true);
    return await FileSystemEntity.type(file.parent.path, followLinks: false) ==
        FileSystemEntityType.directory;
  }

  Future<Map<String, Map<String, dynamic>>> _readAll() async {
    try {
      if (!await _safeParent(create: false) ||
          await FileSystemEntity.type(file.path, followLinks: false) !=
              FileSystemEntityType.file)
        return {};
      final handle = await file.open();
      late Uint8List bytes;
      try {
        if (await handle.length() > maxFileBytes) return {};
        bytes = await handle.read(maxFileBytes + 1);
      } finally {
        await handle.close();
      }
      if (bytes.length > maxFileBytes) return {};
      final profile = profileId;
      final now = _clock().toUtc().millisecondsSinceEpoch;
      // An 8 MiB cache can otherwise make a details-panel frame miss its
      // deadline while decoding JSON and verifying all entry checksums.
      return bytes.length > 128 * 1024
          ? await Isolate.run(() => _decodeFile(bytes, profile, now))
          : _decodeFile(bytes, profile, now);
    } catch (_) {
      return {};
    }
  }

  static Map<String, Map<String, dynamic>> _decodeFile(
    Uint8List bytes,
    String profile,
    int now,
  ) {
    final root = jsonDecode(utf8.decode(bytes));
    if (root is! Map<String, dynamic> ||
        root['version'] != 1 ||
        root['profile'] != profile ||
        root['entries'] is! Map<String, dynamic>) {
      return {};
    }
    final raw = root['entries'] as Map<String, dynamic>;
    if (raw.length > maxEntries) return {};
    final result = <String, Map<String, dynamic>>{};
    for (final entry in raw.entries) {
      final value = entry.value;
      if (!_validEntryKey(entry.key) || value is! Map<String, dynamic>)
        continue;
      final time = value['time'];
      final data = value['data'];
      if (time is! int ||
          time > now ||
          now - time >= providerTtl.inMilliseconds ||
          data is! Map<String, dynamic> ||
          value['checksum'] !=
              _sha(jsonEncode([profile, entry.key, time, data]))) {
        continue;
      }
      // Reject arbitrary additional fields instead of carrying unknown data
      // (e.g. a local path injected into the cache) into the next write.
      if (!_validFields(entry.key.split('/')[4], data)) continue;
      result[entry.key] = {
        'time': time,
        'data': data,
        'checksum': value['checksum'],
      };
    }
    return result;
  }

  static bool _validFields(String kind, Map<String, dynamic> data) {
    final fields = switch (kind) {
      'artist' => const {
        'name',
        'country',
        'disambiguation',
        'description',
        'image',
        'imageMime',
        'imageAuthor',
        'imageLicense',
        'imageLicenseUrl',
        'source',
      },
      'artwork' => const {'bytes', 'mime', 'source'},
      'recording' => const {
        'title',
        'artist',
        'durationMs',
        'releaseId',
        'artistId',
        'source',
      },
      _ => const <String>{},
    };
    if (data.keys.any((field) => !fields.contains(field))) return false;
    final source = data['source'];
    if (source is! Map<String, dynamic> ||
        source.keys.any(
          (field) => !const {
            'provider',
            'url',
            'attribution',
            'license',
          }.contains(field),
        )) {
      return false;
    }
    try {
      _sourceFromJson(source, kind);
      for (final field in data.entries) {
        if (field.key == 'source') continue;
        if (field.value == null) continue;
        if (field.value is! String) return false;
        final max = field.key == 'image' || field.key == 'bytes'
            ? ((maxImageBytes + 2) ~/ 3) * 4
            : 4096;
        if ((field.value as String).length > max) return false;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  static bool _validEntryKey(String key) {
    final parts = key.split('/');
    if (parts.length < 5 ||
        !_uuid.hasMatch(parts[0]) ||
        !_uuid.hasMatch(parts[1]) ||
        !RegExp(r'^[0-9]{1,20}$').hasMatch(parts[2]) ||
        !_digest.hasMatch(parts[3]))
      return false;
    return switch (parts[4]) {
      'artist' =>
        parts.length == 7 &&
            ['true', 'false'].contains(parts[5]) &&
            ['true', 'false'].contains(parts[6]),
      'artwork' || 'recording' => parts.length == 5,
      _ => false,
    };
  }

  Future<void> _write(
    Map<String, Map<String, dynamic>> entries,
    bool Function() current,
  ) async {
    final profile = profileId;
    // Serialization of the bounded cache is also off the UI isolate.
    final bytes = await Isolate.run(() => _encodeFile(entries, profile));
    if (bytes.length > maxFileBytes ||
        !current() ||
        !await _safeParent(create: true))
      return;
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type != FileSystemEntityType.file &&
        type != FileSystemEntityType.notFound)
      return;
    final temporary = await file.parent.createTemp('.track-enrichment-');
    try {
      final staged = File('${temporary.path}/cache.json');
      await staged.writeAsBytes(bytes, flush: true);
      if (current()) await staged.rename(file.path);
    } finally {
      await temporary.delete(recursive: true);
    }
  }

  static List<int> _encodeFile(
    Map<String, Map<String, dynamic>> entries,
    String profile,
  ) {
    // Encode each entry once; remove oldest fetches until both limits hold.
    final sorted = entries.entries.toList()
      ..sort(
        (a, b) => (b.value['time'] as int).compareTo(a.value['time'] as int),
      );
    final selected = <String, Map<String, dynamic>>{};
    var size = utf8
        .encode(jsonEncode({'version': 1, 'profile': profile, 'entries': {}}))
        .length;
    for (final entry in sorted) {
      if (selected.length == maxEntries) break;
      final cost =
          utf8.encode(jsonEncode(entry.key)).length +
          1 +
          utf8.encode(jsonEncode(entry.value)).length +
          1;
      if (size + cost > maxFileBytes) continue;
      selected[entry.key] = entry.value;
      size += cost;
    }
    final bytes = utf8.encode(
      jsonEncode({'version': 1, 'profile': profile, 'entries': selected}),
    );
    return bytes;
  }
}

String _text(Object? raw, {int max = 4096}) {
  if (raw is! String ||
      raw.trim().isEmpty ||
      raw.length > max ||
      RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]').hasMatch(raw))
    throw const FormatException('Invalid text');
  return raw;
}

String? _optional(Object? raw, {int max = 4096}) =>
    raw == null ? null : _text(raw, max: max);

String _id(Object? raw) {
  final id = _text(raw, max: 36);
  if (!_uuid.hasMatch(id)) throw const FormatException('Invalid identifier');
  return id;
}

/// The user-initiated source actions use the same allowlist as disk reads.
Uri? publicEnrichmentSourceUri(mi.EnrichmentSource source) {
  try {
    final url = Uri.parse(source.url);
    final kind = source.provider == 'CoverArtArchive'
        ? 'artwork'
        : url.pathSegments.first == 'artist'
        ? 'artist'
        : 'recording';
    return Uri.parse(_sourceFromJson(_sourceJson(source), kind).url);
  } catch (_) {
    return null;
  }
}

Uri? publicEnrichmentLicenseUri(String? raw) {
  try {
    if (raw == null) return null;
    final uri = Uri.parse(
      _https(raw, {'creativecommons.org', 'www.creativecommons.org'}),
    );
    if (uri.pathSegments.length < 3 ||
        !{'licenses', 'publicdomain'}.contains(uri.pathSegments.first) ||
        uri.pathSegments.any((segment) => segment == '..' || segment == '.'))
      return null;
    return uri;
  } catch (_) {
    return null;
  }
}

String _https(Object? raw, Set<String> hosts) {
  final value = _text(raw, max: 2048);
  final uri = Uri.tryParse(value);
  if (uri == null ||
      uri.scheme != 'https' ||
      !hosts.contains(uri.host) ||
      uri.userInfo.isNotEmpty ||
      uri.hasPort ||
      uri.hasQuery ||
      uri.hasFragment)
    throw const FormatException('Invalid source URL');
  return value;
}

Map<String, dynamic> _sourceJson(mi.EnrichmentSource source) => {
  'provider': source.provider,
  'url': source.url,
  'attribution': source.attribution,
  'license': source.license,
};

mi.EnrichmentSource _sourceFromJson(Object? raw, String kind) {
  final data = raw as Map<String, dynamic>;
  final expected = kind == 'artwork' ? 'CoverArtArchive' : 'MusicBrainz';
  final label = kind == 'artwork' ? 'Cover Art Archive' : 'MusicBrainz';
  if (data['provider'] != expected || data['attribution'] != label)
    throw const FormatException('Invalid provider');
  final url = _https(data['url'], {'musicbrainz.org'});
  final segments = Uri.parse(url).pathSegments;
  final type = switch (kind) {
    'artwork' => 'release',
    'artist' => 'artist',
    _ => 'recording',
  };
  if (segments.length != (kind == 'artwork' ? 3 : 2) ||
      segments[0] != type ||
      !_uuid.hasMatch(segments[1]) ||
      (kind == 'artwork' && segments[2] != 'cover-art'))
    throw const FormatException('Invalid source identity');
  final license = _optional(data['license'], max: 256);
  if (kind != 'artwork' && license != 'CC0 (core metadata)')
    throw const FormatException('Invalid metadata license');
  if (kind == 'artwork' && license != null)
    throw const FormatException('Unexpected artwork license');
  return mi.EnrichmentSource(
    provider: expected,
    url: url,
    attribution: label,
    license: license,
  );
}

String _encodeImage(Uint8List bytes) {
  if (bytes.isEmpty || bytes.length > EnrichmentCacheStore.maxImageBytes)
    throw const FormatException('Image too large');
  return base64Encode(bytes);
}

Uint8List _decodeImage(Object? raw) {
  if (raw is! String ||
      raw.length > ((EnrichmentCacheStore.maxImageBytes + 2) ~/ 3) * 4)
    throw const FormatException('Image too large');
  final bytes = base64Decode(raw);
  if (bytes.isEmpty || bytes.length > EnrichmentCacheStore.maxImageBytes)
    throw const FormatException('Image too large');
  return bytes;
}

String _mime(Object? raw) {
  if (raw != 'image/png' && raw != 'image/jpeg')
    throw const FormatException('Invalid image MIME');
  return raw as String;
}

Future<bool> _safeImage(Uint8List bytes, String mime) async {
  if (bytes.length < 12 || bytes.length > EnrichmentCacheStore.maxImageBytes)
    return false;
  if (mime == 'image/png') {
    if (bytes[0] != 137 ||
        bytes[1] != 80 ||
        bytes[2] != 78 ||
        bytes[3] != 71 ||
        bytes[4] != 13 ||
        bytes[5] != 10 ||
        bytes[6] != 26 ||
        bytes[7] != 10)
      return false;
  } else if (mime == 'image/jpeg') {
    if (bytes[0] != 255 || bytes[1] != 216 || bytes[2] != 255) return false;
  } else {
    return false;
  }
  // Rust normalizes to static PNG/JPEG. Validate the descriptor again when
  // reading disk so corrupt data cannot request an unbounded decoded image.
  ui.ImmutableBuffer? buffer;
  ui.ImageDescriptor? descriptor;
  ui.Codec? codec;
  ui.Image? frame;
  try {
    buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    if (descriptor.width <= 0 ||
        descriptor.height <= 0 ||
        descriptor.width > 2048 ||
        descriptor.height > 2048) {
      return false;
    }
    // A plausible header alone is not sufficient. A corrupt or animated
    // cached image should be refetched rather than passed into Image.memory.
    codec = await descriptor.instantiateCodec(targetWidth: 32);
    if (codec.frameCount != 1) return false;
    frame = (await codec.getNextFrame()).image;
    return true;
  } catch (_) {
    return false;
  } finally {
    frame?.dispose();
    codec?.dispose();
    descriptor?.dispose();
    buffer?.dispose();
  }
}

Map<String, dynamic> _artistJson(
  mi.ExternalArtist value,
  EnrichmentCacheKey key,
) => {
  'name': value.name,
  'country': value.country,
  'disambiguation': value.disambiguation,
  if (key.wikidata) 'description': value.description,
  if (key.wikidata && key.commons && value.image != null) ...{
    'image': _encodeImage(value.image!),
    'imageMime': value.imageMime,
    'imageAuthor': value.imageAuthor,
    'imageLicense': value.imageLicense,
    'imageLicenseUrl': value.imageLicenseUrl,
  },
  'source': _sourceJson(value.source),
};

mi.ExternalArtist _artistFromJson(Map<String, dynamic> data) {
  final image = data['image'] == null ? null : _decodeImage(data['image']);
  final mime = image == null ? null : _mime(data['imageMime']);
  final author = image == null ? null : _optional(data['imageAuthor']);
  final license = image == null ? null : _text(data['imageLicense'], max: 256);
  final licenseUrl = image == null || data['imageLicenseUrl'] == null
      ? null
      : publicEnrichmentLicenseUri(data['imageLicenseUrl'] as String)
            ?.toString();
  if (image != null && data['imageLicenseUrl'] != null && licenseUrl == null) {
    throw const FormatException('Invalid license URL');
  }
  if (image != null) {
    final publicDomain =
        license!.toLowerCase() == 'public domain' ||
        license.toLowerCase() == 'cc0';
    if (!publicDomain &&
        (!(license.startsWith('CC BY ') || license.startsWith('CC BY-SA ')) ||
            author == null ||
            licenseUrl == null))
      throw const FormatException('Unlicensed image');
  }
  return mi.ExternalArtist(
    name: _text(data['name']),
    country: _optional(data['country'], max: 64),
    disambiguation: _optional(data['disambiguation']),
    description: _optional(data['description']),
    image: image,
    imageMime: mime,
    imageAuthor: author,
    imageLicense: license,
    imageLicenseUrl: licenseUrl,
    source: _sourceFromJson(data['source'], 'artist'),
  );
}

Map<String, dynamic> _artworkJson(mi.ExternalArtwork value) => {
  'bytes': _encodeImage(value.bytes),
  'mime': value.mime,
  'source': _sourceJson(value.source),
};

mi.ExternalArtwork _artworkFromJson(Map<String, dynamic> data) =>
    mi.ExternalArtwork(
      bytes: _decodeImage(data['bytes']),
      mime: _mime(data['mime']),
      source: _sourceFromJson(data['source'], 'artwork'),
    );

Map<String, dynamic> _recordingJson(mi.ExternalRecording value) => {
  'title': value.title,
  'artist': value.artist,
  'durationMs': value.durationMs.toString(),
  'releaseId': value.releaseId,
  'artistId': value.artistId,
  'source': _sourceJson(value.source),
};

mi.ExternalRecording _recordingFromJson(Map<String, dynamic> data) {
  final duration = BigInt.parse(_text(data['durationMs'], max: 20));
  if (duration < BigInt.zero ||
      duration > BigInt.from(0xffffffff) * BigInt.from(1000))
    throw const FormatException('Invalid duration');
  return mi.ExternalRecording(
    title: _text(data['title']),
    artist: _text(data['artist']),
    durationMs: duration,
    releaseId: data['releaseId'] == null ? null : _id(data['releaseId']),
    artistId: data['artistId'] == null ? null : _id(data['artistId']),
    source: _sourceFromJson(data['source'], 'recording'),
  );
}
