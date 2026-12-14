import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora/core/state/lyrics_authored_store.dart';
import 'package:kiyora/core/state/lyrics_cache.dart';

const _oneProfile = 'b965ad1e-254a-4f33-a4f7-e5c7bc89a100';
const _otherProfile = 'fd1a079e-c823-4867-a858-40c53925b963';
const _track = '22c66c25-0f34-4bb7-9ed5-e9b02d639188';

class MemoryAuthoredLyrics implements AuthoredLyricsStorage {
  final records = <String, AuthoredLyricsRecord>{};
  final removed = <String>{};
  bool failImport = false;

  @override
  Future<AuthoredLyricsRecord?> read(String trackId) async => records[trackId];

  @override
  Future<void> save(AuthoredLyricsRecord record) async {
    removed.remove(record.trackId);
    records[record.trackId] = record;
  }

  @override
  Future<void> remove(String trackId) async {
    records.remove(trackId);
    removed.add(trackId);
  }

  @override
  Future<void> importIfAbsent(List<AuthoredLyricsRecord> values) async {
    if (failImport) throw StateError('Injected SQLite transaction failure');
    for (final value in values) {
      if (removed.contains(value.trackId)) continue;
      records.putIfAbsent(value.trackId, () => value);
    }
  }
}

void main() {
  test('profile deletion drains in-flight lyrics writes and permanently fences late saves', () async {
    final root = await Directory.systemTemp.createTemp('kiyora-delete-lyrics-');
    addTearDown(() async {
      LyricsCacheStore.unblockProfile(root.path, _oneProfile);
      await root.delete(recursive: true);
    });
    final target = LyricsCacheStore(
      directory: root.path,
      profileId: _oneProfile,
    );
    final sameProfile = LyricsCacheStore(
      directory: root.path,
      profileId: _oneProfile,
    );
    final other = LyricsCacheStore(
      directory: root.path,
      profileId: _otherProfile,
    );
    CachedLyrics external(String text) => CachedLyrics(
      format: 'plain',
      text: text,
      source: 'LRCLIB',
      fetchedAt: DateTime.now(),
    );

    await target.put(_track, external('old target'));
    await other.put(_track, external('keep other'));
    final inFlight = target.put(_track, external('queued before deletion'));
    LyricsCacheStore.blockProfile(root.path, _oneProfile);
    await expectLater(
      sameProfile.put(_track, external('late network result')),
      throwsStateError,
    );
    try {
      await inFlight;
    } on StateError {
      // The prior queued operation may not have entered its critical section.
    }
    await LyricsCacheStore.deleteProfile(root.path, _oneProfile);
    expect(await target.file.exists(), isFalse);
    expect(await other.file.exists(), isTrue);
    expect((await other.read(_track))?.text, 'keep other');
    await expectLater(target.read(_track), throwsStateError);
    await expectLater(
      LyricsCacheStore(
        directory: root.path,
        profileId: _oneProfile,
      ).put(_track, external('resurrection attempt')),
      throwsStateError,
    );
    expect(await target.file.exists(), isFalse);
  });

  test(
    'profile cleanup removes only matching staging and legacy recovery files',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'kiyora-delete-lyrics-stages-',
      );
      addTearDown(() async {
        LyricsCacheStore.unblockProfile(root.path, _oneProfile);
        await root.delete(recursive: true);
      });
      final target = LyricsCacheStore(
        directory: root.path,
        profileId: _oneProfile,
      );
      await target.file.parent.create(recursive: true);
      await target.file.writeAsString('legacy authored backup');
      await File('${target.file.path}.tmp').writeAsString('legacy temp backup');
      final stagedTarget = Directory(
        '${target.file.parent.path}/.lyrics-provider-$_oneProfile-recover',
      );
      final stagedOther = Directory(
        '${target.file.parent.path}/.lyrics-provider-$_otherProfile-staged',
      );
      await stagedTarget.create();
      await stagedOther.create();
      await File('${stagedTarget.path}/lyrics.json').writeAsString('private');
      await File('${stagedOther.path}/lyrics.json').writeAsString('other');

      await LyricsCacheStore.deleteProfile(root.path, _oneProfile);
      expect(await target.file.exists(), isFalse);
      expect(await File('${target.file.path}.tmp').exists(), isFalse);
      expect(await stagedTarget.exists(), isFalse);
      expect(await stagedOther.exists(), isTrue);
      expect(
        await File('${stagedOther.path}/lyrics.json').readAsString(),
        'other',
      );
    },
  );

  test('unsafe symlink recovery file never deletes another file', () async {
    final root = await Directory.systemTemp.createTemp(
      'kiyora-delete-lyrics-link-',
    );
    addTearDown(() async {
      LyricsCacheStore.unblockProfile(root.path, _oneProfile);
      await root.delete(recursive: true);
    });
    final target = LyricsCacheStore(
      directory: root.path,
      profileId: _oneProfile,
    );
    await target.file.parent.create(recursive: true);
    final protected = File('${root.path}/user-source.txt');
    await protected.writeAsString('do not touch');
    await Link(target.file.path).create(protected.path);
    await expectLater(
      LyricsCacheStore.deleteProfile(root.path, _oneProfile),
      throwsA(isA<FileSystemException>()),
    );
    expect(await protected.readAsString(), 'do not touch');
    expect(await Link(target.file.path).exists(), isTrue);
  });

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
      final manual = MemoryAuthoredLyrics();
      final store = LyricsCacheStore(
        directory: root.path,
        profileId: _oneProfile,
        authoredStorage: manual,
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
      expect(
        () => LyricsCacheStore(directory: root.path, profileId: '../escape'),
        throwsArgumentError,
      );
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
    final authored = MemoryAuthoredLyrics();
    final first = LyricsCacheStore(
      directory: root.path,
      profileId: _oneProfile,
      authoredStorage: authored,
    );
    final second = LyricsCacheStore(
      directory: root.path,
      profileId: _oneProfile,
      authoredStorage: authored,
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
      authoredStorage: MemoryAuthoredLyrics(),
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
    // Provider data has its own 250-entry allowance; the migrated manual
    // entry no longer uses one of those slots.
    expect((await store.read(id(1), includeExpired: true))?.text, 'Network 1');
    await store.putExternalIfUnmodified(
      id(251),
      CachedLyrics(
        format: 'plain',
        text: 'Newest',
        source: 'LRCLIB',
        fetchedAt: now.add(const Duration(milliseconds: 1)),
      ),
    );
    expect((await store.read(id(0)))?.text, 'Keep the oldest manual edit');
    expect(await store.read(id(1), includeExpired: true), isNull);
    expect((await store.read(id(250)))?.text, 'New');
    expect((await store.read(id(251)))?.text, 'Newest');
  });

  test(
    'migrates every manual JSON record beyond 250 into durable storage',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'kiyora-lyrics-upgrade-',
      );
      addTearDown(() => root.delete(recursive: true));
      final authored = MemoryAuthoredLyrics();
      final store = LyricsCacheStore(
        directory: root.path,
        profileId: _oneProfile,
        authoredStorage: authored,
      );
      String id(int n) =>
          '22c66c25-0f34-4bb7-9ed5-${n.toRadixString(16).padLeft(12, '0')}';
      final now = DateTime.now();
      final legacy = <String, Object>{
        for (var i = 0; i < 310; i++)
          id(i): CachedLyrics(
            format: 'lrc',
            text: '[00:01.00]Manual $i',
            source: 'Ваш текст',
            fetchedAt: now,
            userOverride: true,
            offsetMs: i - 155,
          ).toJson(),
        id(310): CachedLyrics(
          format: 'plain',
          text: 'From provider',
          source: 'LRCLIB',
          fetchedAt: now,
        ).toJson(),
      };
      await store.file.parent.create(recursive: true);
      await store.file.writeAsString(jsonEncode(legacy));
      expect((await store.read(id(309)))?.text, '[00:01.00]Manual 309');
      expect(authored.records.length, 310);
      expect(authored.records[id(309)]?.offsetMs, 154);
      final compacted = jsonDecode(await store.file.readAsString()) as Map;
      expect(compacted, contains(id(310)));
      expect(compacted, isNot(contains(id(0))));
      expect(compacted, isNot(contains(id(309))));

      await store.clearExternalOnly();
      expect(await store.read(id(310)), isNull);
      expect((await store.read(id(309)))?.text, '[00:01.00]Manual 309');
      expect(await store.file.readAsString(), '{}');
    },
  );

  test(
    'failed migration leaves legacy JSON untouched and retries safely',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'kiyora-lyrics-replay-',
      );
      addTearDown(() => root.delete(recursive: true));
      final authored = MemoryAuthoredLyrics()..failImport = true;
      final store = LyricsCacheStore(
        directory: root.path,
        profileId: _oneProfile,
        authoredStorage: authored,
      );
      await store.file.parent.create(recursive: true);
      final original = jsonEncode({
        _track: CachedLyrics(
          format: 'lrc',
          text: '[00:02.00]Old personal edit',
          source: 'Ваш текст',
          fetchedAt: DateTime.now(),
          userOverride: true,
          offsetMs: 400,
        ).toJson(),
      });
      await store.file.writeAsString(original);
      await expectLater(store.read(_track), throwsStateError);
      expect(await store.file.readAsString(), original);

      // A crash after SQL commit but before JSON compaction can replay an old
      // record. INSERT OR IGNORE keeps the newer user edit.
      authored.failImport = false;
      authored.records[_track] = AuthoredLyricsRecord(
        trackId: _track,
        format: 'lrc',
        text: '[00:03.00]Newer edit',
        source: 'Ваш текст',
        fetchedAt: DateTime.now(),
        offsetMs: -800,
      );
      final recovered = await LyricsCacheStore(
        directory: root.path,
        profileId: _oneProfile,
        authoredStorage: authored,
      ).read(_track);
      expect(recovered?.text, '[00:03.00]Newer edit');
      expect(recovered?.offsetMs, -800);
      expect(await store.file.readAsString(), '{}');
    },
  );

  test(
    'manual writes cannot silently fall back into disposable JSON',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'kiyora-no-native-lyrics-',
      );
      addTearDown(() => root.delete(recursive: true));
      final store = LyricsCacheStore(
        directory: root.path,
        profileId: _oneProfile,
      );
      await expectLater(
        store.put(
          _track,
          CachedLyrics(
            format: 'plain',
            text: 'User authored',
            source: 'Ваш текст',
            userOverride: true,
            fetchedAt: DateTime.now(),
          ),
        ),
        throwsStateError,
      );
      expect(await store.file.exists(), isFalse);
    },
  );

  test('saved manual text survives a corrupt provider JSON cache', () async {
    final root = await Directory.systemTemp.createTemp(
      'kiyora-lyrics-corrupt-provider-',
    );
    addTearDown(() => root.delete(recursive: true));
    final store = LyricsCacheStore(
      directory: root.path,
      profileId: _oneProfile,
      authoredStorage: MemoryAuthoredLyrics(),
    );
    await store.put(
      _track,
      CachedLyrics(
        format: 'lrc',
        text: '[00:03.00]Saved',
        source: 'Ваш текст',
        fetchedAt: DateTime.now(),
        userOverride: true,
        offsetMs: -400,
      ),
    );
    await store.file.parent.create(recursive: true);
    await store.file.writeAsString('{damaged');
    expect((await store.read(_track))?.text, '[00:03.00]Saved');
    await store.put(
      _track,
      CachedLyrics(
        format: 'plain',
        text: 'Newer manual text',
        source: 'Ваш текст',
        fetchedAt: DateTime.now(),
        userOverride: true,
        offsetMs: 750,
      ),
    );
    expect((await store.read(_track))?.offsetMs, 750);
    expect(await store.file.readAsString(), '{damaged');
  });

  test('malformed manual legacy timing is retained for recovery', () async {
    final root = await Directory.systemTemp.createTemp(
      'kiyora-lyrics-invalid-manual-',
    );
    addTearDown(() => root.delete(recursive: true));
    final authored = MemoryAuthoredLyrics();
    final store = LyricsCacheStore(
      directory: root.path,
      profileId: _oneProfile,
      authoredStorage: authored,
    );
    await store.file.parent.create(recursive: true);
    final original = jsonEncode({
      _track: {
        'format': 'lrc',
        'text': '[00:01.00]Keep',
        'source': 'Ваш текст',
        'fetchedAt': '2026-12-14T00:00:00Z',
        'userOverride': true,
        'offsetMs': 'invalid',
      },
    });
    await store.file.writeAsString(original);
    await expectLater(store.read(_track), throwsFormatException);
    expect(authored.records, isEmpty);
    expect(await store.file.readAsString(), original);
  });

  test(
    'provider eviction remains limited to 250 without affecting edits',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'kiyora-lyrics-independent-',
      );
      addTearDown(() => root.delete(recursive: true));
      final authored = MemoryAuthoredLyrics();
      final store = LyricsCacheStore(
        directory: root.path,
        profileId: _oneProfile,
        authoredStorage: authored,
      );
      String id(int n) =>
          '22c66c25-0f34-4bb7-9ed5-${n.toRadixString(16).padLeft(12, '0')}';
      for (var i = 0; i < 320; i++) {
        await store.put(
          id(i),
          CachedLyrics(
            format: 'plain',
            text: 'User $i',
            source: 'Ваш текст',
            fetchedAt: DateTime.now(),
            userOverride: true,
            offsetMs: i - 160,
          ),
        );
      }
      expect(authored.records.length, 320);
      for (var i = 320; i < 580; i++) {
        await store.putExternalIfUnmodified(
          id(i),
          CachedLyrics(
            format: 'plain',
            text: 'LRCLIB $i',
            source: 'LRCLIB',
            fetchedAt: DateTime.now().add(Duration(milliseconds: i)),
          ),
        );
      }
      expect((await store.read(id(0)))?.text, 'User 0');
      expect((await store.read(id(319)))?.offsetMs, 159);
      expect(await store.read(id(320)), isNull);
      expect((await store.read(id(579)))?.text, 'LRCLIB 579');
      expect(authored.records.length, 320);
    },
  );
}
