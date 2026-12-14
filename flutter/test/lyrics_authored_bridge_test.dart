import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora/core/bridge/generated/api/content.dart' as content;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/state/lyrics_cache.dart';

const _profile = 'b965ad1e-254a-4f33-a4f7-e5c7bc89a100';
const _track = '22c66c25-0f34-4bb7-9ed5-e9b02d639188';

class _LyricsBridgeApi extends RustLibApi {
  final saved = <String, content.UserLyricsRecord>{};
  final removed = <String>{};
  final calls = <String>[];
  String? failure;

  void ensureSession(String sessionId) {
    if (sessionId != 'session-owned-by-profile') {
      throw StateError('wrong session');
    }
  }

  @override
  Future<content.UserLyricsRecord?> crateApiContentReadUserLyrics({
    required String sessionId,
    required String trackId,
  }) async {
    ensureSession(sessionId);
    calls.add('read');
    return saved[trackId];
  }

  @override
  Future<void> crateApiContentSaveUserLyrics({
    required String sessionId,
    required content.UserLyricsRecord record,
  }) async {
    ensureSession(sessionId);
    calls.add('save');
    if (failure == 'save') throw StateError('SQLite write failed');
    removed.remove(record.trackId);
    saved[record.trackId] = record;
  }

  @override
  Future<void> crateApiContentRemoveUserLyrics({
    required String sessionId,
    required String trackId,
  }) async {
    ensureSession(sessionId);
    calls.add('remove');
    saved.remove(trackId);
    removed.add(trackId);
  }

  @override
  Future<void> crateApiContentImportUserLyrics({
    required String sessionId,
    required List<content.UserLyricsRecord> records,
  }) async {
    ensureSession(sessionId);
    calls.add('import');
    if (failure == 'import') throw StateError('SQLite import failed');
    for (final record in records) {
      if (!removed.contains(record.trackId)) {
        saved.putIfAbsent(record.trackId, () => record);
      }
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory root;
  late _LyricsBridgeApi api;
  late LyricsCacheStore cache;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('kiyora-authored-bridge-');
    api = _LyricsBridgeApi();
    RustLib.initMock(api: api);
    cache = LyricsCacheStore(
      directory: root.path,
      profileId: _profile,
      sessionId: 'session-owned-by-profile',
    );
  });

  tearDown(() async {
    RustLib.dispose();
    await root.delete(recursive: true);
  });

  test('edit and timing offset go through generated Rust API', () async {
    await cache.put(
      _track,
      CachedLyrics(
        format: 'lrc',
        text: '[00:01.00]Corrected text',
        source: 'Ваш текст',
        fetchedAt: DateTime.utc(2026, 12, 14),
        userOverride: true,
        offsetMs: 450,
      ),
    );
    expect(api.calls, contains('save'));
    expect(api.saved[_track]?.offsetMs, 450);
    expect(
      api.saved[_track]?.fetchedAtMs,
      DateTime.utc(2026, 12, 14).millisecondsSinceEpoch,
    );
    await cache.clearExternalOnly();
    final restored = await cache.read(_track);
    expect(restored?.text, '[00:01.00]Corrected text');
    expect(restored?.offsetMs, 450);
    expect(restored?.userOverride, isTrue);
    expect(api.calls, contains('read'));
    expect(await cache.file.exists(), isTrue);
    expect(await cache.file.readAsString(), '{}');
  });

  test(
    'Rust failure reports save error without creating a JSON fallback',
    () async {
      api.failure = 'save';
      await expectLater(
        cache.put(
          _track,
          CachedLyrics(
            format: 'plain',
            text: 'Write must be durable',
            source: 'Ваш текст',
            fetchedAt: DateTime.now(),
            userOverride: true,
          ),
        ),
        throwsStateError,
      );
      expect(api.saved[_track], isNull);
      expect(await cache.file.exists(), isFalse);
    },
  );

  test(
    'legacy migration retries through FRB and then removes manual JSON',
    () async {
      await cache.file.parent.create(recursive: true);
      await cache.file.writeAsString(
        '{"$_track":{"format":"lrc","text":"[00:02.00]Old",'
        '"source":"Ваш текст","fetchedAt":"2026-12-14T00:00:00Z",'
        '"userOverride":true,"offsetMs":-600}}',
      );
      api.failure = 'import';
      await expectLater(cache.read(_track), throwsStateError);
      expect((await cache.file.readAsString()).contains('Old'), isTrue);
      api.failure = null;
      final lyrics = await cache.read(_track);
      expect(lyrics?.offsetMs, -600);
      expect(api.saved[_track]?.text, '[00:02.00]Old');
      expect(await cache.file.readAsString(), '{}');
      expect(api.calls.where((call) => call == 'import'), hasLength(2));

      await cache.remove(_track);
      expect(api.saved[_track], isNull);
      expect(api.removed, contains(_track));
    },
  );
}
