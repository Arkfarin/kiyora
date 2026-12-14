import 'dart:io';

import '../../features/imports/import_draft_store.dart';
import '../../features/stats/smart_playlist_definitions_store.dart';
import 'enrichment_cache.dart';
import 'lyrics_cache.dart';
import 'ui_preferences.dart';

/// Coordinates local Flutter data with Rust's durable profile tombstone.
///
/// The marker is created *before* invoking Rust deletion. If the process
/// exits after Rust commits its removal, reconciliation will finish clearing
/// the Flutter-owned data on the next startup.
class ProfileLocalDeletion {
  ProfileLocalDeletion(this.preferences, {String? importDraftRoot})
    : importDraftRoot = importDraftRoot ?? preferences.file.parent.path;

  final UiPreferencesStore preferences;
  final String importDraftRoot;

  static final _id = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
  );
  static const _prefix = '.profile-deletion-';
  static const _suffix = '.pending';

  Directory get _directory => preferences.file.parent;

  File _marker(String id) => File('${_directory.path}/$_prefix$id$_suffix');

  /// Make the local cleanup intent durable before removing the native profile.
  /// Refuse unexpected names and symbolic links to avoid touching user files.
  Future<void> begin(String id) async {
    if (!_id.hasMatch(id)) {
      throw ArgumentError.value(id, 'id', 'Expected a profile UUID');
    }
    await _directory.create(recursive: true);
    final marker = _marker(id);
    final type = await FileSystemEntity.type(marker.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      await marker.create(exclusive: true);
    } else if (type != FileSystemEntityType.file) {
      throw FileSystemException('Invalid profile-deletion marker', marker.path);
    }
    final handle = await marker.open(mode: FileMode.append);
    try {
      await handle.flush();
    } finally {
      await handle.close();
    }
    preferences.blockProfile(id);
    ImportDraftStore.blockProfile(importDraftRoot, id);
    SmartPlaylistDefinitionsStore.blockProfile(_directory.path, id);
    LyricsCacheStore.blockProfile(_directory.path, id);
  }

  /// Retain data for profiles Rust still reports as live; finish removal for
  /// profiles Rust no longer exposes, including interrupted native deletions.
  /// An unsuccessful cache cleanup keeps the marker for the next launch.
  Future<void> reconcile(Iterable<String> liveProfileIds) async {
    if (!await _directory.exists()) return;
    final live = liveProfileIds.toSet();
    final pending = <(String, File)>[];
    Object? firstFailure;
    StackTrace? firstStack;
    await for (final entity in _directory.list(followLinks: false)) {
      final name = entity.uri.pathSegments.last;
      if (!name.startsWith(_prefix) || !name.endsWith(_suffix)) continue;
      final id = name.substring(_prefix.length, name.length - _suffix.length);
      if (!_id.hasMatch(id)) continue;
      // Even an attacker-supplied symlink must never be followed or unlinked.
      if (await FileSystemEntity.type(entity.path, followLinks: false) !=
          FileSystemEntityType.file) {
        firstFailure ??= FileSystemException(
          'Invalid profile-deletion marker',
          entity.path,
        );
        firstStack ??= StackTrace.current;
        continue;
      }
      preferences.blockProfile(id);
      ImportDraftStore.blockProfile(importDraftRoot, id);
      SmartPlaylistDefinitionsStore.blockProfile(_directory.path, id);
      LyricsCacheStore.blockProfile(_directory.path, id);
      pending.add((id, File(entity.path)));
    }
    for (final (id, marker) in pending) {
      try {
        if (live.contains(id)) {
          // Rust never committed the removal. Preserve this profile's data.
          await marker.delete();
          preferences.unblockProfile(id);
          ImportDraftStore.unblockProfile(importDraftRoot, id);
          SmartPlaylistDefinitionsStore.unblockProfile(_directory.path, id);
          LyricsCacheStore.unblockProfile(_directory.path, id);
          continue;
        }
        await preferences.removeProfileData(id);
        await EnrichmentCacheStore(
          directory: _directory.path,
          profileId: id,
        ).clear();
        await ImportDraftStore.deleteProfile(importDraftRoot, id);
        await SmartPlaylistDefinitionsStore.deleteProfile(_directory.path, id);
        await LyricsCacheStore.deleteProfile(_directory.path, id);
        await marker.delete();
      } catch (error, stack) {
        firstFailure ??= error;
        firstStack ??= stack;
      }
    }
    if (firstFailure != null) {
      Error.throwWithStackTrace(firstFailure, firstStack!);
    }
  }
}
