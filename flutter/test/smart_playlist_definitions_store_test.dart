import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora/features/stats/smart_playlist_definitions_store.dart';

const a = '11111111-1111-4111-8111-111111111111';
const b = '22222222-2222-4222-8222-222222222222';
const draft = SmartPlaylistDefinition(
  id: '',
  name: 'Recent rock',
  genre: 'Rock',
  artist: 'Artist',
  minDurationMs: 1000,
  maxDurationMs: 3000,
  minPlays: 2,
  lastListenedDays: 7,
  favoriteSet: 'Liked',
  offlineOnly: true,
);

void main() {
  late Directory root;
  late SmartPlaylistDefinitionsStore store;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('kiyora-smart-test-');
    store = SmartPlaylistDefinitionsStore(directory: root.path, profileId: a);
  });
  tearDown(() => root.delete(recursive: true));

  test(
    'create, restart, update, rename and delete keep stable IDs and rules',
    () async {
      expect(await store.read(), isEmpty);
      expect(await store.file.exists(), isFalse);
      final created = (await store.create(draft)).single;
      expect(SmartPlaylistDefinitionsStore.isUuid(created.id), isTrue);
      final restarted = SmartPlaylistDefinitionsStore(
        directory: root.path,
        profileId: a,
      );
      expect((await restarted.read()).single.toJson(), created.toJson());
      final renamed = (await restarted.rename(created.id, 'New name')).single;
      expect(renamed.id, created.id);
      expect(renamed.genre, 'Rock');
      final changed = (await restarted.update(
        created.id,
        const SmartPlaylistDefinition(
          id: '',
          name: 'New name',
          genre: 'Jazz',
          lastListenedDays: 30,
        ),
      )).single;
      expect(changed.id, created.id);
      expect(changed.lastListenedDays, 30);
      expect((await store.read()).single.genre, 'Jazz');
      expect(await restarted.delete(created.id), isEmpty);
      expect(await store.read(), isEmpty);
    },
  );

  test('legacy unversioned arrays migrate only on explicit write', () async {
    final legacy = jsonEncode([draft.withIdentity(b, draft.name).toJson()]);
    await store.file.parent.create(recursive: true);
    await store.file.writeAsString(legacy);
    expect((await store.read()).single.id, b);
    expect(await store.file.readAsString(), legacy);
    await store.rename(b, 'Migrated');
    final decoded = jsonDecode(await store.file.readAsString()) as Map;
    expect(decoded['version'], 1);
    expect((await store.read()).single.name, 'Migrated');
  });

  test('profiles isolated, invalid UUID rejected, concurrent creates unique and bounded', () async {
    final other = SmartPlaylistDefinitionsStore(
      directory: root.path,
      profileId: b,
    );
    final another = SmartPlaylistDefinitionsStore(
      directory: root.path,
      profileId: a,
    );
    await Future.wait(
      List.generate(50, (i) => (i.isEven ? store : another).create(draft)),
    );
    final rows = await store.read();
    expect(rows, hasLength(50));
    expect(rows.map((r) => r.id).toSet(), hasLength(50));
    await expectLater(store.create(draft), throwsStateError);
    expect(await other.read(), isEmpty);
    await other.create(draft);
    expect(await other.read(), hasLength(1));
    expect(await store.read(), hasLength(50));
    expect(
      () => SmartPlaylistDefinitionsStore(
        directory: root.path,
        profileId: '../other',
      ),
      throwsArgumentError,
    );
  });

  test('malformed and unsupported files are not overwritten', () async {
    await store.file.parent.create(recursive: true);
    for (final bad in [
      '{',
      '{"version":9,"definitions":[]}',
      '{"version":1,"definitions":[{}]}',
      jsonEncode([
        draft.withIdentity(b, 'a').toJson(),
        draft.withIdentity(b, 'b').toJson(),
      ]),
      'x' * (SmartPlaylistDefinitionsStore.maxFileBytes + 1),
    ]) {
      await store.file.writeAsString(bad);
      await expectLater(store.read(), throwsFormatException);
      await expectLater(store.create(draft), throwsFormatException);
      expect(await store.file.readAsString(), bad);
    }
    await store.file.delete();
    expect(await store.create(draft), hasLength(1));
  });
}
