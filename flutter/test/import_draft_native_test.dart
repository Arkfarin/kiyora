import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora/core/bridge/generated/api/edits.dart' as edits;
import 'package:kiyora/core/bridge/generated/api/imports.dart' as imports;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/features/imports/import_draft.dart';
import 'package:kiyora/features/imports/import_draft_store.dart';

const _vaultA = 'fd1a079e-c823-4867-a858-40c53925b963';
const _vaultB = '22c66c25-0f34-4bb7-9ed5-e9b02d639188';
const _draftId = 'e7ce4b2f-e0a0-43ea-a232-082079a78aa3';

class _NativeDraftApi extends RustLibApi {
  final rows = <String, Map<String, imports.DraftRow>>{};
  final artwork = <String, Map<String, Uint8List>>{};
  final deleted = <String, Set<String>>{};
  final applied =
      <
        ({
          String vault,
          List<imports.DraftRow> upserts,
          List<String> deletes,
          List<imports.DraftCover> covers,
        })
      >[];
  final migrations = <List<imports.DraftRow>>[];
  bool failMigration = false;
  bool failDelta = false;

  Map<String, imports.DraftRow> vault(String id) =>
      rows.putIfAbsent(id, () => {});

  @override
  Future<List<imports.DraftCover>> crateApiImportsDraftCovers({
    required String sessionId,
    required String vaultId,
    required List<String> digests,
  }) async {
    expect(sessionId, 'test-session');
    return [
      for (final digest in digests)
        imports.DraftCover(digest: digest, bytes: artwork[vaultId]![digest]!),
    ];
  }

  @override
  Future<List<imports.DraftRow>> crateApiImportsDraftRows({
    required String sessionId,
    required String vaultId,
  }) async {
    expect(sessionId, 'test-session');
    return vault(vaultId).values.toList();
  }

  @override
  Future<void> crateApiImportsApplyDraftDelta({
    required String sessionId,
    required String vaultId,
    required List<imports.DraftRow> upserts,
    required List<String> deletes,
    required List<imports.DraftCover> covers,
  }) async {
    expect(sessionId, 'test-session');
    if (failDelta) throw const FileSystemException('SQLITE_FULL');
    applied.add((
      vault: vaultId,
      upserts: upserts,
      deletes: deletes,
      covers: covers,
    ));
    for (final cover in covers) {
      artwork.putIfAbsent(vaultId, () => {})[cover.digest] = cover.bytes;
    }
    for (final id in deletes) {
      vault(vaultId).remove(id);
      deleted.putIfAbsent(vaultId, () => {}).add(id);
    }
    for (final row in upserts) {
      vault(vaultId)[row.id] = row;
      deleted.putIfAbsent(vaultId, () => {}).remove(row.id);
    }
  }

  @override
  Future<void> crateApiImportsMigrateDraftRows({
    required String sessionId,
    required String vaultId,
    required List<imports.DraftRow> rows,
  }) async {
    expect(sessionId, 'test-session');
    migrations.add(rows);
    if (failMigration) throw const FileSystemException('SQLITE_FULL');
    for (final row in rows) {
      if (deleted[vaultId]?.contains(row.id) ?? false) continue;
      vault(vaultId).putIfAbsent(row.id, () => row);
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

ImportDraft _draft() {
  final draft = ImportDraft(
    id: _draftId,
    trackId: '61204e64-1eba-45c1-8dd2-9506637a9236',
    sourceId: '637a039b-4e04-40d1-8e30-900858c271b4',
    path: '/media/song.flac',
    filename: 'song.flac',
  );
  draft.fields = {'title': 'Original', 'artist': 'Artist'};
  draft.artwork = Uint8List.fromList([1, 2, 3, 4]);
  draft.request = PreparedRequest(
    edits.MetadataEdit(
      title: 'Frozen title',
      clearArtwork: false,
      artwork: Uint8List.fromList([1, 2, 3, 4]),
      clearLyrics: false,
    ),
    true,
  );
  return draft;
}

void main() {
  late Directory root;
  late File legacy;
  late _NativeDraftApi api;
  late ImportDraftStore store;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('kiyora-native-drafts-');
    legacy = File('${root.path}/drafts.json');
    api = _NativeDraftApi();
    RustLib.initMock(api: api);
    store = ImportDraftStore(
      legacy,
      sessionId: 'test-session',
      vaultId: _vaultA,
    );
  });
  tearDown(() async {
    RustLib.dispose();
    await root.delete(recursive: true);
  });

  test('frozen IDs and exact request are sent before backend commit', () async {
    final draft = _draft();
    await store.writeDelta([draft.toJson()], deleted: []);
    expect(api.applied, hasLength(1));
    expect(api.applied.single.upserts.single.id, _draftId);
    expect(api.applied.single.covers, hasLength(1));
    final persisted = jsonDecode(api.applied.single.upserts.single.json) as Map;
    expect(persisted['artwork'], isNull);
    expect((persisted['request'] as Map)['artwork'], isNull);
    expect(
      persisted['artworkDigest'],
      (persisted['request'] as Map)['artworkDigest'],
    );
    final restored = ImportDraft.fromJson((await store.read()).single);
    expect(restored.id, draft.id);
    expect(restored.trackId, draft.trackId);
    expect(restored.sourceId, draft.sourceId);
    expect(restored.request!.edit.title, 'Frozen title');
    expect(restored.request!.edit.artwork, [1, 2, 3, 4]);
    expect(restored.request!.writeTags, true);
    expect(await legacy.exists(), false);
    draft.dispose();
    restored.dispose();
  });

  test('native transaction failure never replaces committed draft', () async {
    final draft = _draft();
    await store.writeDelta([draft.toJson()], deleted: []);
    api.failDelta = true;
    draft.fields['title'] = 'Uncommitted';
    await expectLater(
      store.writeDelta([draft.toJson()], deleted: []),
      throwsA(isA<FileSystemException>()),
    );
    expect(
      ImportDraft.fromJson((await store.read()).single).fields['title'],
      'Original',
    );
    api.failDelta = false;
    await store.writeDelta([draft.toJson()], deleted: []);
    expect(
      ImportDraft.fromJson((await store.read()).single).fields['title'],
      'Uncommitted',
    );
    draft.dispose();
  });

  test(
    'legacy JSON remains until native migration commits, retries safely',
    () async {
      final draft = _draft();
      await legacy.writeAsString(
        jsonEncode({
          'version': 1,
          'drafts': [draft.toJson()],
        }),
      );
      api.failMigration = true;
      await expectLater(store.read(), throwsA(isA<FileSystemException>()));
      expect(await legacy.exists(), true);
      expect(api.vault(_vaultA), isEmpty);
      api.failMigration = false;
      final restored = await store.read();
      expect(restored.single['id'], _draftId);
      expect(await legacy.exists(), false);
      expect(api.migrations, hasLength(2));

      // A crash after native commit but before deleting JSON must not downgrade
      // the newer persisted edit or resurrect an explicitly discarded draft.
      final newer = _draft()..fields['title'] = 'Newer';
      await store.writeDelta([newer.toJson()], deleted: []);
      await legacy.writeAsString(
        jsonEncode({
          'version': 1,
          'drafts': [draft.toJson()],
        }),
      );
      expect((await store.read()).single['fields']['title'], 'Newer');
      await store.writeDelta([], deleted: [_draftId]);
      await legacy.writeAsString(
        jsonEncode({
          'version': 1,
          'drafts': [draft.toJson()],
        }),
      );
      expect(await store.read(), isEmpty);
      expect(await legacy.exists(), false);
      draft.dispose();
      newer.dispose();
    },
  );

  test('concurrent stores migrate one legacy snapshot a single time', () async {
    final draft = _draft();
    await Directory('${root.path}/nested').create();
    await legacy.writeAsString(
      jsonEncode({
        'version': 1,
        'drafts': [draft.toJson()],
      }),
    );
    final otherInstance = ImportDraftStore(
      File('${root.path}/nested/../drafts.json'),
      sessionId: 'test-session',
      vaultId: _vaultA,
    );
    final loaded = await Future.wait([store.read(), otherInstance.read()]);
    expect(loaded[0].single['id'], _draftId);
    expect(loaded[1].single['id'], _draftId);
    expect(api.migrations, hasLength(1));
    expect(await legacy.exists(), isFalse);
    draft.dispose();
  });

  test('same UUID across vaults is independently scoped', () async {
    final original = _draft();
    await store.writeDelta([original.toJson()], deleted: []);
    final vaultB = ImportDraftStore(
      legacy,
      sessionId: 'test-session',
      vaultId: _vaultB,
    );
    expect(await vaultB.read(), isEmpty);
    final different = _draft()..fields['title'] = 'Vault B';
    await vaultB.writeDelta([different.toJson()], deleted: []);
    expect((await vaultB.read()).single['fields']['title'], 'Vault B');
    expect((await store.read()).single['fields']['title'], 'Original');
    await vaultB.writeDelta([], deleted: [_draftId]);
    expect(await vaultB.read(), isEmpty);
    expect(await store.read(), hasLength(1));
    original.dispose();
    different.dispose();
  });

  test(
    'one cover BLOB serves 1000 restored drafts without repeated Base64',
    () async {
      const count = 1000;
      final shared = Uint8List.fromList(List.filled(8 * 1024 * 1024, 0x32));
      final digest = sha256.convert(shared).toString();
      api.artwork[_vaultA] = {digest: shared};
      final records = api.vault(_vaultA);
      for (var i = 0; i < count; i++) {
        final id =
            'e7ce4b2f-e0a0-43ea-a232-${i.toRadixString(16).padLeft(12, '0')}';
        records[id] = imports.DraftRow(
          id: id,
          json: jsonEncode({
            'id': id,
            'trackId': _vaultB,
            'sourceId': _vaultA,
            'path': '/fixture/song-$i.flac',
            'filename': 'song-$i.flac',
            'fields': {'title': 'Track $i'},
            'artwork': null,
            'artworkDigest': digest,
            'request': {
              'title': 'Frozen',
              'writeTags': false,
              'artwork': null,
              'artworkDigest': digest,
            },
          }),
        );
      }
      final restored = await store.read();
      expect(restored, hasLength(count));
      expect(restored[0]['artwork'], isA<Uint8List>());
      expect(identical(restored[0]['artwork'], restored[999]['artwork']), true);
      final first = restored[0]['request'] as Map<String, dynamic>;
      final last = restored[999]['request'] as Map<String, dynamic>;
      expect(identical(first['artwork'], last['artwork']), true);
      expect(identical(first['artwork'], shared), true);
    },
  );

  test(
    'outgoing native batch hashes shared image once and sends one BLOB',
    () async {
      final shared = Uint8List.fromList(List.filled(1024 * 1024, 0x15));
      final drafts = <Map<String, Object?>>[];
      for (var i = 0; i < 1000; i++) {
        final id =
            'e7ce4b2f-e0a0-43ea-a232-${i.toRadixString(16).padLeft(12, '0')}';
        final draft = ImportDraft(
          id: id,
          trackId: _vaultB,
          sourceId: _vaultA,
          path: '/fixture/song-$i.flac',
          filename: 'song-$i.flac',
        )..artwork = shared;
        draft.request = PreparedRequest(
          edits.MetadataEdit(
            title: 'Frozen',
            artwork: shared,
            clearArtwork: false,
            clearLyrics: false,
          ),
          false,
        );
        drafts.add(draft.toJson(forNative: true));
        draft.dispose();
      }
      await store.writeDelta(drafts, deleted: []);
      expect(api.applied, hasLength(1));
      expect(api.applied.single.upserts, hasLength(1000));
      expect(api.applied.single.covers, hasLength(1));
      expect(api.applied.single.covers.single.bytes.length, shared.length);
      final first = jsonDecode(api.applied.single.upserts.first.json) as Map;
      expect(first['artworkDigest'], sha256.convert(shared).toString());
      expect(first['request']['artworkDigest'], first['artworkDigest']);
      expect(api.applied.single.upserts.first.json.length, lessThan(2000));
    },
  );
}
