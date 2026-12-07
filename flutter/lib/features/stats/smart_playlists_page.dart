import 'package:material_ui/material_ui.dart';

import '../../core/bridge/generated/api.dart' as api;
import '../../core/bridge/generated/api/intelligence_stats.dart' as stats;
import '../../core/state/backend_controller.dart';
import 'smart_playlist_definitions_store.dart';
import 'smart_playlists_view.dart';

/// Queries the local SQLite projection through Rust. No whole-catalogue rows
/// are materialized in Flutter and no external music provider is contacted.
class SmartPlaylistsPage extends StatelessWidget {
  const SmartPlaylistsPage({
    super.key,
    required this.backend,
    this.storageDirectory,
  });

  final BackendController backend;

  /// Read from the parent route before pushing to Navigator's overlay.
  final String? storageDirectory;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Умные плейлисты')),
    body: AnimatedBuilder(
      animation: backend,
      builder: (context, _) {
        final session = backend.session;
        final sessionId = session?.sessionId;
        if (sessionId == null || !backend.hasLibrary) {
          return const Center(
            child: Padding(
              padding: EdgeInsets.all(24),
              child: Text(
                'Откройте профиль с медиатекой, чтобы составить умный плейлист.',
              ),
            ),
          );
        }
        return SmartPlaylistsView(
          sessionKey: sessionId,
          definitions:
              session != null &&
                  storageDirectory != null &&
                  storageDirectory!.isNotEmpty &&
                  SmartPlaylistDefinitionsStore.isUuid(session.profileId)
              ? SmartPlaylistDefinitionsStore(
                  directory: storageDirectory!,
                  profileId: session.profileId,
                )
              : null,
          load: (rules, offset, limit) =>
              _load(sessionId, rules, offset, limit),
          onPlayCollection: (rules, shuffle, current, installing) =>
              _playCollection(sessionId, rules, shuffle, current, installing),
          onTrackTap: (trackId) {
            if (backend.session?.sessionId != sessionId ||
                !backend.hasLibrary ||
                backend.switchingProfile)
              return;
            backend.play([trackId], 0);
          },
        );
      },
    ),
  );

  Future<SmartPlaylistPageUi> _load(
    String sessionId,
    SmartPlaylistRulesUi rules,
    int offset,
    int limit,
  ) async {
    final page = await stats.smartPlaylist(
      sessionId: sessionId,
      rules: stats.SmartPlaylistRules(
        genre: rules.genre,
        artist: rules.artist,
        minDurationMs: rules.minDurationMs == null
            ? null
            : BigInt.from(rules.minDurationMs!),
        maxDurationMs: rules.maxDurationMs == null
            ? null
            : BigInt.from(rules.maxDurationMs!),
        minPlays: rules.minPlays == null ? null : BigInt.from(rules.minPlays!),
        lastListenedSinceMs: rules.lastListenedSinceMs == null
            ? null
            : BigInt.from(rules.lastListenedSinceMs!),
        favoriteSet: rules.favoriteSet,
        offlineOnly: rules.offlineOnly,
      ),
      offset: offset,
      limit: limit,
    );
    return SmartPlaylistPageUi(
      tracks: [
        for (final track in page.tracks)
          SmartPlaylistTrackUi(
            id: track.id,
            title: track.title,
            artist: track.artist,
            album: track.album,
            durationMs: track.durationMs.toInt(),
          ),
      ],
      nextOffset: page.nextOffset,
      playHistoryBounded: page.playHistoryBounded,
      scanLimitReached: page.scanLimitReached,
    );
  }

  Future<int> _playCollection(
    String sessionId,
    SmartPlaylistRulesUi rules,
    bool shuffle,
    bool Function() current,
    VoidCallback installing,
  ) async {
    final queue = backend.queue.value;
    final playback = backend.playback.value;
    final libraryRevision = backend.libraryRevision.value;
    final favoriteRevision = backend.favoriteRevision.value;
    bool valid() =>
        current() &&
        backend.session?.sessionId == sessionId &&
        backend.hasLibrary &&
        !backend.switchingProfile &&
        backend.queue.value?.id == queue?.id &&
        backend.queue.value?.revision == queue?.revision &&
        playbackTrackId(backend.playback.value) == playbackTrackId(playback) &&
        playbackWantsAudio(backend.playback.value) ==
            playbackWantsAudio(playback) &&
        backend.libraryRevision.value == libraryRevision &&
        backend.favoriteRevision.value == favoriteRevision;
    final ids = await collectSmartPlaylistIds(
      (offset, limit) => _load(sessionId, rules, offset, limit),
      valid,
    );
    if (!valid())
      throw const SmartPlaylistPlaybackException(
        'Коллекция или очередь изменилась. Повторите запуск.',
      );
    if (ids.isEmpty) return 0;
    if (shuffle) ids.shuffle();
    var installed = false;
    await backend.playContext((activeSession) async {
      if (activeSession != sessionId || !valid()) {
        throw const SmartPlaylistPlaybackException(
          'Коллекция или очередь изменилась. Повторите запуск.',
        );
      }
      installing();
      final result = await api.play(
        sessionId: sessionId,
        trackIds: ids,
        position: 0,
      );
      installed = true;
      return result;
    });
    if (!installed)
      throw const SmartPlaylistPlaybackException(
        'Не удалось запустить коллекцию. Повторите попытку.',
      );
    return ids.length;
  }
}
