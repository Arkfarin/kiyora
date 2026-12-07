import 'package:material_ui/material_ui.dart';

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
}
