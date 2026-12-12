import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora/core/bridge/generated/api/content.dart' as content;
import 'package:kiyora/core/bridge/generated/api/music_intelligence.dart' as mi;
import 'package:kiyora/core/state/enrichment_cache.dart';

const profile = '10000000-0000-4000-8000-000000000001';
const otherProfile = '10000000-0000-4000-8000-000000000002';
const vault = '20000000-0000-4000-8000-000000000001';
const otherVault = '20000000-0000-4000-8000-000000000002';
const trackId = '30000000-0000-4000-8000-000000000001';
const artistId = '40000000-0000-4000-8000-000000000001';
const releaseId = '40000000-0000-4000-8000-000000000002';
const recordingId = '40000000-0000-4000-8000-000000000003';

const artistSource = mi.EnrichmentSource(
  provider: 'MusicBrainz',
  url: 'https://musicbrainz.org/artist/$artistId',
  attribution: 'MusicBrainz',
  license: 'CC0 (core metadata)',
);
const coverSource = mi.EnrichmentSource(
  provider: 'CoverArtArchive',
  url: 'https://musicbrainz.org/release/$releaseId/cover-art',
  attribution: 'Cover Art Archive',
);
const recordingSource = mi.EnrichmentSource(
  provider: 'MusicBrainz',
  url: 'https://musicbrainz.org/recording/$recordingId',
  attribution: 'MusicBrainz',
  license: 'CC0 (core metadata)',
);
const licenseUrl = 'https://creativecommons.org/licenses/by-sa/4.0/';

content.TrackDetail detail({
  String id = trackId,
  String revision = '42',
  String title = 'PRIVATE_QUERY_TITLE',
  String artist = 'Local artist',
}) => content.TrackDetail(
  id: id,
  revision: revision,
  sources: [],
  metadata: content.Metadata(
    title: title,
    artist: artist,
    album: 'Local album',
    albumArtist: '',
    durationMs: BigInt.from(120000),
    year: 2024,
    genre: '',
    trackNumber: 0,
      trackTotal: 0,
    discNumber: 0,
    bitrate: 0,
    codec: '',
    composer: '',
    comment: '/private/path',
    copyright: '',
      publisher: '',
      language: '',
  ),
);

EnrichmentCacheKey key({
  String vaultId = vault,
  String id = trackId,
  String revision = '42',
  String title = 'PRIVATE_QUERY_TITLE',
  bool wikidata = true,
  bool commons = true,
}) => EnrichmentCacheKey(
  vaultId: vaultId,
  track: detail(id: id, revision: revision, title: title),
  wikidata: wikidata,
  commons: commons,
);

final recording = mi.ExternalRecording(
  title: 'Matched recording',
  artist: 'Matched performer',
  durationMs: BigInt.from(120000),
  releaseId: releaseId,
  artistId: artistId,
  source: recordingSource,
);

mi.ExternalArtist artistWith(Uint8List? image) => mi.ExternalArtist(
  name: 'Matched performer',
  country: 'GB',
  disambiguation: 'band',
  description: 'Public artist description',
  image: image,
  imageMime: image == null ? null : 'image/png',
  imageAuthor: image == null ? null : 'Public photographer',
  imageLicense: image == null ? null : 'CC BY-SA 4.0',
  imageLicenseUrl: image == null ? null : licenseUrl,
  source: artistSource,
);

Future<Uint8List> png({int size = 2, bool noise = false}) async {
  final bytes = Uint8List(size * size * 4);
  final random = Random(1234);
  for (var i = 0; i < bytes.length; i += 4) {
    bytes[i] = noise ? random.nextInt(256) : 40;
    bytes[i + 1] = noise ? random.nextInt(256) : 70;
    bytes[i + 2] = noise ? random.nextInt(256) : 90;
    bytes[i + 3] = 255;
  }
  final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
  final descriptor = ui.ImageDescriptor.raw(
    buffer,
    width: size,
    height: size,
    pixelFormat: ui.PixelFormat.rgba8888,
  );
  final codec = await descriptor.instantiateCodec();
  final frame = await codec.getNextFrame();
  final data = (await frame.image.toByteData(format: ui.ImageByteFormat.png))!;
  final result = Uint8List.fromList(
    data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
  );
  frame.image.dispose();
  codec.dispose();
  descriptor.dispose();
  buffer.dispose();
  return result;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late DateTime now;
  EnrichmentCacheStore store([String id = profile]) => EnrichmentCacheStore(
    directory: root.path,
    profileId: id,
    clock: () => now,
  );

  setUp(() async {
    root = await Directory.systemTemp.createTemp('kiyora-public-enrichment-');
    now = DateTime.utc(2026, 12, 7);
  });
  tearDown(() async => root.delete(recursive: true));

  test(
    'restart restores all public components, provenance and image license',
    () async {
      final image = await png();
      await store().put(
        key(),
        CachedEnrichment(
          artist: artistWith(image),
          artwork: mi.ExternalArtwork(
            bytes: image,
            mime: 'image/png',
            source: coverSource,
          ),
          recording: recording,
        ),
      );
      final restored = await store().read(key());
      expect(restored.artist?.name, 'Matched performer');
      expect(restored.artist?.description, 'Public artist description');
      expect(restored.artist?.country, 'GB');
      expect(restored.artist?.disambiguation, 'band');
      expect(restored.artist?.image, orderedEquals(image));
      expect(restored.artist?.imageMime, 'image/png');
      expect(restored.artist?.imageAuthor, 'Public photographer');
      expect(restored.artist?.imageLicense, 'CC BY-SA 4.0');
      expect(restored.artist?.imageLicenseUrl, licenseUrl);
      expect(restored.artist?.source, artistSource);
      expect(restored.artwork?.bytes, orderedEquals(image));
      expect(restored.artwork?.source, coverSource);
      expect(restored.artwork?.source.license, isNull);
      expect(restored.recording, recording);
      expect((await store(otherProfile).read(key())).empty, isTrue);
      expect((await store().read(key(vaultId: otherVault))).empty, isTrue);
      expect((await store().read(key(revision: '43'))).empty, isTrue);
      expect(
        (await store().read(key(title: 'Changed without revision'))).empty,
        isTrue,
      );
      expect(
        (await store().read(key(), artist: false, artwork: false)).recording,
        recording,
      );
      final json = await store().file.readAsString();
      expect(json, isNot(contains('PRIVATE_QUERY_TITLE')));
      expect(json, isNot(contains('/private/path')));
      expect(json, isNot(contains(root.path)));
    },
  );

  test('provider policy separates artist variants, filters description and portrait', () async {
    final image = await png();
    await store().put(
      key(),
      CachedEnrichment(artist: artistWith(image), recording: recording),
    );
    final limited = key(wikidata: false, commons: false);
    final before = await store().read(limited);
    expect(before.artist, isNull);
    expect(before.recording, recording);
    await store().put(limited, CachedEnrichment(artist: artistWith(image)));
    final after = await store().read(limited);
    expect(after.artist?.name, 'Matched performer');
    expect(after.artist?.description, isNull);
    expect(after.artist?.image, isNull);
    expect(after.artist?.imageLicenseUrl, isNull);
    expect((await store().read(key())).artist?.image, orderedEquals(image));
  });

  test(
    'components expire independently; missing results never extend TTL',
    () async {
      await store().put(
        key(),
        CachedEnrichment(artist: artistWith(null), recording: recording),
      );
      now = now.add(const Duration(days: 6));
      await store().put(key(), CachedEnrichment(recording: recording));
      await store().put(key(), const CachedEnrichment());
      now = now.add(const Duration(days: 1));
      final hit = await store().read(key());
      expect(hit.artist, isNull);
      expect(hit.recording, recording);
      now = now.add(const Duration(days: 7));
      expect((await store().read(key())).empty, isTrue);
      // Reversed system clock cannot turn a future-dated record into a permanent hit.
      now = DateTime.utc(2026, 12, 1);
      expect((await store().read(key())).empty, isTrue);
    },
  );

  test(
    'concurrent writes are ordered; clear is isolated and fences stale stores',
    () async {
      final old = store();
      final secondKey = key(revision: '43');
      await Future.wait([
        old.put(key(), CachedEnrichment(recording: recording)),
        store().put(secondKey, CachedEnrichment(artist: artistWith(null))),
        store(otherProfile).put(key(), CachedEnrichment(recording: recording)),
      ]);
      expect((await store().read(key())).recording, recording);
      expect((await store().read(secondKey)).artist?.name, 'Matched performer');
      final pending = old.put(
        key(),
        CachedEnrichment(artist: artistWith(await png())),
      );
      await store().clear();
      await pending;
      await old.put(key(), CachedEnrichment(recording: recording));
      expect((await store().read(key())).empty, isTrue);
      expect((await store().read(secondKey)).empty, isTrue);
      expect((await store(otherProfile).read(key())).recording, recording);
      await store().put(
        key(),
        CachedEnrichment(recording: recording),
        isCurrent: () => false,
      );
      expect((await store().read(key())).empty, isTrue);
      await store().put(key(), CachedEnrichment(recording: recording));
      expect((await store().read(key())).recording, recording);
    },
  );

  test('corrupt, swapped, forged provider URLs and oversized files are cache misses', () async {
    final cache = store();
    await cache.put(
      key(),
      CachedEnrichment(artist: artistWith(null), recording: recording),
    );
    final raw =
        jsonDecode(await cache.file.readAsString()) as Map<String, dynamic>;
    final entries = raw['entries'] as Map<String, dynamic>;
    final artistKey = key().entry('artist');
    final entry = entries[artistKey] as Map<String, dynamic>;
    final data = entry['data'] as Map<String, dynamic>;
    data['name'] = 'Corrupt artist';
    await cache.file.writeAsString(jsonEncode(raw));
    final partial = await store().read(key());
    expect(partial.artist, isNull);
    expect(partial.recording, recording);

    // Even a self-consistent checksum cannot bypass provider/domain validation.
    (data['source'] as Map<String, dynamic>)['url'] =
        'https://musicbrainz.org.evil.invalid/artist/$artistId';
    entry['checksum'] = sha256
        .convert(
          utf8.encode(jsonEncode([profile, artistKey, entry['time'], data])),
        )
        .toString();
    await cache.file.writeAsString(jsonEncode(raw));
    expect((await store().read(key())).artist, isNull);

    await store(otherProfile).file.writeAsString(jsonEncode(raw));
    expect((await store(otherProfile).read(key())).empty, isTrue);
    await cache.file.writeAsString('{broken');
    expect((await store().read(key())).empty, isTrue);
    await cache.file.writeAsBytes(
      Uint8List(EnrichmentCacheStore.maxFileBytes + 1),
    );
    expect((await store().read(key())).empty, isTrue);
    await cache.put(key(), CachedEnrichment(recording: recording));
    expect((await store().read(key())).recording, recording);
  });

  test(
    'invalid image, path and provenance cannot poison a good component',
    () async {
      final image = await png();
      final bad = mi.ExternalArtist(
        name: 'Unlicensed portrait',
        image: image,
        imageMime: 'image/png',
        source: artistSource,
      );
      await store().put(
        key(),
        CachedEnrichment(
          artist: bad,
          artwork: mi.ExternalArtwork(
            bytes: Uint8List(100),
            mime: 'image/png',
            source: coverSource,
          ),
          recording: recording,
        ),
      );
      final hit = await store().read(key());
      expect(hit.artist, isNull);
      expect(hit.artwork, isNull);
      expect(hit.recording, recording);
      final invalidProfile = store('../escape');
      await invalidProfile.put(key(), CachedEnrichment(recording: recording));
      expect((await invalidProfile.read(key())).empty, isTrue);
      final invalidTrack = key(id: '../escape');
      await store().put(invalidTrack, CachedEnrichment(recording: recording));
      expect((await store().read(invalidTrack)).empty, isTrue);
      expect(publicEnrichmentSourceUri(artistSource)?.host, 'musicbrainz.org');
      expect(
        publicEnrichmentSourceUri(coverSource)?.path,
        '/release/$releaseId/cover-art',
      );
      expect(
        publicEnrichmentSourceUri(
          const mi.EnrichmentSource(
            provider: 'MusicBrainz',
            url: 'https://user@musicbrainz.org/artist/$artistId',
            attribution: 'MusicBrainz',
            license: 'CC0 (core metadata)',
          ),
        ),
        isNull,
      );
      expect(
        publicEnrichmentLicenseUri(licenseUrl)?.host,
        'creativecommons.org',
      );
      expect(
        publicEnrichmentLicenseUri(
          'https://creativecommons.org/licenses/by/4.0/?token=private',
        ),
        isNull,
      );
      expect(publicEnrichmentLicenseUri('file:///private/file'), isNull);
    },
  );

  test('entry cap evicts oldest independently of library size', () async {
    final cache = store();
    for (var i = 1; i <= EnrichmentCacheStore.maxEntries + 2; i++) {
      now = now.add(const Duration(seconds: 1));
      await cache.put(
        key(revision: '$i'),
        CachedEnrichment(recording: recording),
      );
    }
    expect((await cache.read(key(revision: '1'))).empty, isTrue);
    expect(
      (await cache.read(
        key(revision: '${EnrichmentCacheStore.maxEntries + 2}'),
      )).recording,
      recording,
    );
    final raw =
        jsonDecode(await cache.file.readAsString()) as Map<String, dynamic>;
    expect((raw['entries'] as Map).length, EnrichmentCacheStore.maxEntries);
    expect(
      await cache.file.length(),
      lessThanOrEqualTo(EnrichmentCacheStore.maxFileBytes),
    );
  });

  test(
    'byte budget evicts old images before reaching the file limit',
    () async {
      final image = await png(size: 740, noise: true);
      expect(
        image.length,
        lessThanOrEqualTo(EnrichmentCacheStore.maxImageBytes),
      );
      expect(image.length, greaterThan(1024 * 1024));
      final cache = store();
      final art = mi.ExternalArtwork(
        bytes: image,
        mime: 'image/png',
        source: coverSource,
      );
      for (var i = 1; i <= 5; i++) {
        now = now.add(const Duration(seconds: 1));
        await cache.put(key(revision: '$i'), CachedEnrichment(artwork: art));
      }
      expect(
        await cache.file.length(),
        lessThanOrEqualTo(EnrichmentCacheStore.maxFileBytes),
      );
      expect((await cache.read(key(revision: '1'))).artwork, isNull);
      expect(
        (await cache.read(key(revision: '5'))).artwork?.bytes,
        orderedEquals(image),
      );
    },
  );

  test(
    'cache does not follow a symlink or overwrite its external target',
    () async {
      final cache = store();
      final external = File('${root.path}/unrelated.json');
      await external.writeAsString('leave untouched');
      await cache.file.parent.create(recursive: true);
      await Link(cache.file.path).create(external.path);
      await cache.put(key(), CachedEnrichment(recording: recording));
      expect((await cache.read(key())).empty, isTrue);
      expect(await external.readAsString(), 'leave untouched');
    },
  );
}
