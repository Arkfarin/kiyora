import 'dart:io';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora/core/state/lyrics_cache.dart';
import 'package:kiyora/core/state/profile_local_deletion.dart';
import 'package:kiyora/core/state/ui_preferences.dart';
import 'package:kiyora/features/imports/import_draft_store.dart';
import 'package:kiyora/features/stats/smart_playlist_definitions_store.dart';

const target = '123e4567-e89b-42d3-a456-426614174000';
const other = '123e4567-e89b-42d3-a456-426614174001';

String encoded(String value) =>
    base64Url.encode(utf8.encode(value)).replaceAll('=', '');

void main() {
  late Directory root;
  late UiPreferencesStore preferences;
  late ProfileLocalDeletion cleanup;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('kiyora-profile-cleanup-');
    preferences = UiPreferencesStore(File('${root.path}/ui-preferences.json'));
    cleanup = ProfileLocalDeletion(preferences);
    for (final id in [target, other]) {
      await preferences.setDesktopLayout(
        id,
        const DesktopLayout(page: 'library'),
      );
      await preferences.setSearchHistory(id, ['music for $id']);
      await preferences.setLastAudibleVolume(id, 0.4);
      await Directory('${root.path}/enrichment').create();
      await File('${root.path}/enrichment/track-$id.json').writeAsString(id);
    }
  });

  tearDown(() async => root.delete(recursive: true));

  test(
    'committed deletion removes only target UI state and public cache',
    () async {
      await cleanup.begin(target);
      // A disposed route may still deliver an old write callback.
      await preferences.setSearchHistory(target, ['stale callback']);
      await cleanup.reconcile([other]);

      expect(preferences.value.desktopLayouts, contains(other));
      expect(preferences.value.desktopLayouts, isNot(contains(target)));
      expect(preferences.value.searchHistory, contains(other));
      expect(preferences.value.searchHistory, isNot(contains(target)));
      expect(preferences.value.lastAudibleVolume, contains(other));
      expect(preferences.value.lastAudibleVolume, isNot(contains(target)));
      expect(
        await File('${root.path}/enrichment/track-$target.json').exists(),
        isFalse,
      );
      expect(
        await File('${root.path}/enrichment/track-$other.json').readAsString(),
        other,
      );
      await preferences.setDesktopLayout(
        target,
        const DesktopLayout(page: 'home'),
      );
      expect(preferences.value.desktopLayouts, isNot(contains(target)));

      final restored = UiPreferencesStore(preferences.file);
      await restored.load();
      expect(restored.value.searchHistory, contains(other));
      expect(restored.value.searchHistory, isNot(contains(target)));
      expect(
        await File('${root.path}/.profile-deletion-$target.pending').exists(),
        isFalse,
      );
    },
  );

  test('deletion fences pending import drafts and preserves other Vaults/profiles', () async {
    ImportDraftStore draft(
      String profileId,
      String vaultId,
    ) => ImportDraftStore(
      File(
        '${root.path}/flutter-import-drafts/${encoded(profileId)}-${encoded(vaultId)}.json',
      ),
    );
    final targetA = draft(target, 'vault-a');
    final targetB = draft(target, 'vault-b');
    final preserved = draft(other, 'vault-b');
    await targetA.write([
      {'title': 'private draft A'},
    ]);
    await targetB.write([
      {'title': 'private draft B'},
    ]);
    await preserved.write([
      {'title': 'keep this draft'},
    ]);
    final oldPendingWrite = targetB.write([
      {'title': 'queued before deletion'},
    ]);

    await cleanup.begin(target);
    await expectLater(
      targetA.write([
        {'title': 'late write'},
      ]),
      throwsStateError,
    );
    try {
      await oldPendingWrite;
    } on StateError {
      // A queued write may already be in flight, but cleanup drains it.
    }
    await cleanup.reconcile([other]);

    expect(await targetA.file.exists(), isFalse);
    expect(await targetB.file.exists(), isFalse);
    expect(await preserved.read(), [
      {'title': 'keep this draft'},
    ]);
    expect(await File('${targetB.file.path}.tmp').exists(), isFalse);
    await expectLater(targetB.write([]), throwsStateError);
  });

  test('Linux state root may differ from UI configuration root', () async {
    final state = Directory('${root.path}/separate-state');
    await state.create();
    final localCleanup = ProfileLocalDeletion(
      preferences,
      importDraftRoot: state.path,
    );
    ImportDraftStore draft(String profileId) => ImportDraftStore(
      File(
        '${state.path}/flutter-import-drafts/${encoded(profileId)}-${encoded('vault')}.json',
      ),
    );
    final private = draft(target);
    final retained = draft(other);
    await private.write([
      {'title': 'target'},
    ]);
    await retained.write([
      {'title': 'retained'},
    ]);

    await localCleanup.begin(target);
    await localCleanup.reconcile([other]);

    expect(await private.file.exists(), isFalse);
    expect(await retained.read(), [
      {'title': 'retained'},
    ]);
    expect(preferences.value.searchHistory, isNot(contains(target)));
    expect(preferences.value.searchHistory, contains(other));
  });

  test(
    'smart playlist cleanup is profile-scoped and fences late writes',
    () async {
      SmartPlaylistDefinitionsStore store(String id) =>
          SmartPlaylistDefinitionsStore(directory: root.path, profileId: id);
      final private = store(target);
      final retained = store(other);
      const entry = SmartPlaylistDefinition(id: '', name: 'My tracks');
      await private.create(entry);
      await retained.create(entry);
      final queued = private.rename(
        (await private.read()).single.id,
        'Changed',
      );

      await cleanup.begin(target);
      await expectLater(private.create(entry), throwsStateError);
      try {
        await queued;
      } on StateError {
        // The queued operation started before deletion and may be fenced.
      }
      await cleanup.reconcile([other]);
      expect(await private.file.exists(), isFalse);
      expect((await retained.read()).single.name, 'My tracks');
      await expectLater(private.create(entry), throwsStateError);
    },
  );

  test(
    'startup resumes interrupted local cleanup after Rust deletion',
    () async {
      await cleanup.begin(target);
      // Simulate process termination immediately after native removal, before
      // Flutter performs any local cleanup.
      final restarted = UiPreferencesStore(preferences.file);
      await restarted.load();
      final resumedCleanup = ProfileLocalDeletion(restarted);
      await resumedCleanup.reconcile([other]);

      expect(restarted.value.desktopLayouts, isNot(contains(target)));
      expect(restarted.value.searchHistory, isNot(contains(target)));
      expect(restarted.value.lastAudibleVolume, isNot(contains(target)));
      expect(restarted.value.searchHistory, contains(other));
      expect(
        await File('${root.path}/enrichment/track-$target.json').exists(),
        isFalse,
      );
      await resumedCleanup.reconcile([other]); // Idempotent.
    },
  );

  test(
    'deletion removes provider lyrics and fences stale lyric writes',
    () async {
      final ownLyrics = LyricsCacheStore(
        directory: root.path,
        profileId: target,
      );
      final otherLyrics = LyricsCacheStore(
        directory: root.path,
        profileId: other,
      );
      const trackId = '5a24768c-55db-4d0a-a359-2dd09b5f2ff4';
      final value = CachedLyrics(
        format: 'plain',
        text: 'Provider response, not a user override',
        source: 'provider',
        fetchedAt: DateTime.now().toUtc(),
      );
      await ownLyrics.put(trackId, value);
      await otherLyrics.put(trackId, value);
      expect(await ownLyrics.file.exists(), isTrue);
      expect(await otherLyrics.file.exists(), isTrue);

      await cleanup.begin(target);
      await expectLater(ownLyrics.put(trackId, value), throwsStateError);
      await cleanup.reconcile([other]);

      expect(await ownLyrics.file.exists(), isFalse);
      expect(await otherLyrics.file.exists(), isTrue);
      expect((await otherLyrics.read(trackId))?.text, value.text);
      await expectLater(ownLyrics.put(trackId, value), throwsStateError);
      await cleanup.reconcile([other]); // No resurrection on a second startup.
      expect(await ownLyrics.file.exists(), isFalse);
    },
  );

  test(
    'native rejection preserves the live profile and unblocks writes',
    () async {
      await cleanup.begin(target);
      await cleanup.reconcile([target, other]);

      expect(preferences.value.desktopLayouts, contains(target));
      expect(
        await File('${root.path}/enrichment/track-$target.json').exists(),
        isTrue,
      );
      await preferences.setSearchHistory(target, ['new query']);
      expect(preferences.value.searchHistory[target], ['new query']);
      expect(
        await File('${root.path}/.profile-deletion-$target.pending').exists(),
        isFalse,
      );
    },
  );

  test(
    'invalid ids cannot create or remove files outside profile storage',
    () async {
      await expectLater(cleanup.begin('../escape'), throwsArgumentError);
      await expectLater(
        cleanup.begin(other.toUpperCase()),
        throwsArgumentError,
      );
      expect(
        await File('${root.path}/.profile-deletion-../escape.pending').exists(),
        isFalse,
      );
    },
  );

  test('rejects a symbolic-link journal entry without following it', () async {
    final victim = File('${root.path}/victim.txt');
    await victim.writeAsString('keep');
    await Link('${root.path}/.profile-deletion-$target.pending')
        .create(victim.path);
    await cleanup.begin(other);
    await expectLater(
      cleanup.reconcile([]),
      throwsA(isA<FileSystemException>()),
    );
    expect(await victim.readAsString(), 'keep');
    // A bad marker does not prevent a valid, unrelated deletion from finishing.
    expect(preferences.value.desktopLayouts, isNot(contains(other)));
    expect(
      await File('${root.path}/enrichment/track-$other.json').exists(),
      isFalse,
    );
  });
}
