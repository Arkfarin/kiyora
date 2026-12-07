import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora/core/state/lyrics_cache.dart';

const _oneProfile = 'b965ad1e-254a-4f33-a4f7-e5c7bc89a100';
const _otherProfile = 'fd1a079e-c823-4867-a858-40c53925b963';
const _track = '22c66c25-0f34-4bb7-9ed5-e9b02d639188';

void main() {
  test(
    'external lyrics persist offline and remain isolated by profile',
    () async {
      final root = await Directory.systemTemp.createTemp('kiyora-enrichment-');
      addTearDown(() => root.delete(recursive: true));
      final first = LyricsCacheStore(
        directory: root.path,
        profileId: _oneProfile,
      );
      final second = LyricsCacheStore(
        directory: root.path,
        profileId: _otherProfile,
      );
      final value = CachedLyrics(
        format: 'lrc',
        text: '[00:01.00]Line',
        source: 'LRCLIB',
        fetchedAt: DateTime.now(),
        sourceUrl: 'https://lrclib.net/api/get',
        attribution: 'LRCLIB',
      );
      await first.put(_track, value);
      final restored = await LyricsCacheStore(
        directory: root.path,
        profileId: _oneProfile,
      ).read(_track);
      expect(restored?.text, '[00:01.00]Line');
      expect(restored?.source, 'LRCLIB');
      expect(await second.read(_track), isNull);
    },
  );

  test(
    'expired external data remains available for offline playback',
    () async {
      final root = await Directory.systemTemp.createTemp('kiyora-old-lyrics-');
      addTearDown(() => root.delete(recursive: true));
      final store = LyricsCacheStore(
        directory: root.path,
        profileId: _oneProfile,
      );
      await store.put(
        _track,
        CachedLyrics(
          format: 'plain',
          text: 'Old saved lyrics',
          source: 'LRCLIB',
          fetchedAt: DateTime.now().subtract(const Duration(days: 11)),
        ),
      );
      expect(await store.read(_track), isNull);
      expect(
        (await store.read(_track, includeExpired: true))?.text,
        'Old saved lyrics',
      );
    },
  );

  test(
    'user text keeps priority, external clear never deletes manual edits',
    () async {
      final root = await Directory.systemTemp.createTemp('kiyora-user-lyrics-');
      addTearDown(() => root.delete(recursive: true));
      final store = LyricsCacheStore(
        directory: root.path,
        profileId: _oneProfile,
      );
      await store.put(
        _track,
        CachedLyrics(
          format: 'lrc',
          text: '[00:02.00]Manual lyrics',
          source: 'Ваш текст',
          fetchedAt: DateTime.now().subtract(const Duration(days: 90)),
          userOverride: true,
          offsetMs: 450,
        ),
      );
      await store.clearExternalOnly();
      final saved = await store.read(_track);
      expect(saved?.userOverride, isTrue);
      expect(saved?.offsetMs, 450);
      await store.remove(_track);
      expect(await store.read(_track), isNull);
    },
  );

  test(
    'bad JSON, oversized files and traversal IDs are rejected safely',
    () async {
      final root = await Directory.systemTemp.createTemp('kiyora-bad-lyrics-');
      addTearDown(() => root.delete(recursive: true));
      final store = LyricsCacheStore(
        directory: root.path,
        profileId: _oneProfile,
      );
      await store.file.parent.create(recursive: true);
      await store.file.writeAsString('{INVALID');
      expect(await store.read(_track), isNull);
      await expectLater(
        store.put(
          '../malicious',
          CachedLyrics(
            format: 'lrc',
            text: 'Sample',
            source: 'Test',
            fetchedAt: DateTime.now(),
          ),
        ),
        throwsFormatException,
      );
      await expectLater(
        store.put(
          _track,
          CachedLyrics(
            format: 'lrc',
            text: 'A' * (128 * 1024 + 1),
            source: 'Test',
            fetchedAt: DateTime.now(),
          ),
        ),
        throwsFormatException,
      );
    },
  );

  test(
    'two writes to same profile serialize without losing a record',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'kiyora-lyrics-writes-',
      );
      addTearDown(() => root.delete(recursive: true));
      final store = LyricsCacheStore(
        directory: root.path,
        profileId: _oneProfile,
      );
      final other = 'd0e02930-091e-4510-b3c6-e8b5baee1492';
      await Future.wait([
        store.put(
          _track,
          CachedLyrics(
            format: 'plain',
            text: 'First',
            source: 'Test',
            fetchedAt: DateTime.now(),
          ),
        ),
        store.put(
          other,
          CachedLyrics(
            format: 'plain',
            text: 'Second',
            source: 'Test',
            fetchedAt: DateTime.now(),
          ),
        ),
      ]);
      expect((await store.read(_track))?.text, 'First');
      expect((await store.read(other))?.text, 'Second');
    },
  );

  test('external result cannot replace a newer user edit', () async {
    final root = await Directory.systemTemp.createTemp('kiyora-lyrics-race-');
    addTearDown(() => root.delete(recursive: true));
    final first = LyricsCacheStore(
      directory: root.path,
      profileId: _oneProfile,
    );
    final second = LyricsCacheStore(
      directory: root.path,
      profileId: _oneProfile,
    );
    final manual = CachedLyrics(
      format: 'lrc',
      text: '[00:01.00]My corrected lyrics',
      source: 'Ваш текст',
      fetchedAt: DateTime.now(),
      userOverride: true,
    );
    final external = CachedLyrics(
      format: 'plain',
      text: 'Outdated network response',
      source: 'LRCLIB',
      fetchedAt: DateTime.now(),
    );
    await first.put(_track, manual);
    expect(await second.putExternalIfUnmodified(_track, external), isFalse);
    expect((await first.read(_track))?.text, manual.text);
    await first.remove(_track);
    expect(await second.putExternalIfUnmodified(_track, external), isTrue);
    expect((await first.read(_track))?.text, external.text);
  });

  test('automatic eviction never drops an older manual edit', () async {
    final root = await Directory.systemTemp.createTemp('kiyora-lyrics-evict-');
    addTearDown(() => root.delete(recursive: true));
    final store = LyricsCacheStore(
      directory: root.path,
      profileId: _oneProfile,
    );
    String id(int n) =>
        '22c66c25-0f34-4bb7-9ed5-${n.toRadixString(16).padLeft(12, '0')}';
    final now = DateTime.now();
    final data = <String, Object>{
      id(0): CachedLyrics(
        format: 'plain',
        text: 'Keep the oldest manual edit',
        source: 'Ваш текст',
        fetchedAt: now.subtract(const Duration(days: 500)),
        userOverride: true,
      ).toJson(),
      for (var i = 1; i < LyricsCacheStore.maxEntries; i++)
        id(i): CachedLyrics(
          format: 'plain',
          text: 'Network $i',
          source: 'LRCLIB',
          fetchedAt: now.subtract(Duration(days: 250 - i)),
        ).toJson(),
    };
    await store.file.parent.create(recursive: true);
    await store.file.writeAsString(jsonEncode(data));
    await store.putExternalIfUnmodified(
      id(250),
      CachedLyrics(
        format: 'plain',
        text: 'New',
        source: 'LRCLIB',
        fetchedAt: now,
      ),
    );
    expect((await store.read(id(0)))?.text, 'Keep the oldest manual edit');
    expect(await store.read(id(1), includeExpired: true), isNull);
    expect((await store.read(id(250)))?.text, 'New');
  });
}
