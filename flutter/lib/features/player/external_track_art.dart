import 'package:material_ui/material_ui.dart';

import '../../core/bridge/generated/api/content.dart' as content;
import '../../core/bridge/generated/api/music_intelligence.dart' as mi;
import '../../core/state/backend_controller.dart';
import '../../core/state/enrichment_cache.dart';
import '../../core/state/music_data_preferences.dart';
import '../../core/state/music_data_scope.dart';
import '../../core/state/music_network_policy.dart';
import '../../core/widgets/artwork.dart';

/// On-demand Cover Art Archive fallback for the current playing track.
/// Library rows never instantiate this widget: no collection-wide image crawl.
/// Private embedded artwork always takes precedence.
class CurrentTrackArtwork extends StatefulWidget {
  const CurrentTrackArtwork({
    super.key,
    required this.backend,
    required this.track,
    required this.size,
  });

  final BackendController backend;
  final content.TrackDetail track;
  final double size;

  @override
  State<CurrentTrackArtwork> createState() => _CurrentTrackArtworkState();
}

class _CurrentTrackArtworkState extends State<CurrentTrackArtwork> {
  String? _lookupKey;
  Future<mi.ExternalArtwork?>? _lookupFuture;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _configure();
  }

  @override
  void didUpdateWidget(covariant CurrentTrackArtwork oldWidget) {
    super.didUpdateWidget(oldWidget);
    _configure();
  }

  void _configure() {
    final session = widget.backend.session;
    final scope = MusicDataScope.maybeOf(context);
    final prefs = scope?.preferences;
    final enabled =
        prefs != null &&
        prefs.albumArt &&
        prefs.providerEnabled(MusicDataProvider.musicBrainz) &&
        prefs.providerEnabled(MusicDataProvider.coverArtArchive);
    if (widget.track.metadata.artworkDigest?.isNotEmpty == true ||
        session == null ||
        !enabled) {
      _lookupKey = null;
      _lookupFuture = null;
      return;
    }
    final key =
        '${session.sessionId}/${widget.track.id}/${widget.track.revision}/'
        '${widget.track.metadata.title}/${widget.track.metadata.artist}/'
        '${widget.track.metadata.album}/${widget.track.metadata.durationMs}/'
        '${scope?.cacheDirectory}/${prefs.allowMobileData}/'
        '${prefs.disabledProviders.join(',')}';
    if (key == _lookupKey) return;
    _lookupKey = key;
    _lookupFuture = _load(
      key: key,
      sessionId: session.sessionId,
      profileId: session.profileId,
      vaultId: session.vaultId,
      directory: scope?.cacheDirectory,
      prefs: prefs,
    );
  }

  Future<mi.ExternalArtwork?> _load({
    required String key,
    required String sessionId,
    required String profileId,
    required String? vaultId,
    required String? directory,
    required MusicDataPreferences prefs,
  }) async {
    bool current() =>
        mounted &&
        _lookupKey == key &&
        widget.backend.session?.sessionId == sessionId &&
        widget.backend.currentTrack.value?.id == widget.track.id;
    EnrichmentCacheStore? store;
    EnrichmentCacheKey? cacheKey;
    if (directory != null && vaultId != null) {
      cacheKey = EnrichmentCacheKey(
        vaultId: vaultId,
        track: widget.track,
        wikidata: prefs.providerEnabled(MusicDataProvider.wikidata),
        commons: prefs.providerEnabled(MusicDataProvider.commons),
      );
      store = EnrichmentCacheStore(directory: directory, profileId: profileId);
      try {
        final cached = await store.read(
          cacheKey,
          artist: false,
          recording: false,
        );
        if (!current()) return null;
        if (cached.artwork case final artwork?) return artwork;
      } catch (_) {
        // An unavailable device cache cannot prevent playback or enrichment.
      }
    }
    if (!await MusicNetworkPolicy.allowsExternalLookup(prefs) || !current()) {
      return null;
    }
    try {
      final image = await mi.lookupExternalCover(
        sessionId: sessionId,
        trackId: widget.track.id,
        priority: mi.LookupPriority.current,
      );
      if (!current()) return null;
      if (image != null && store != null && cacheKey != null) {
        await store.put(
          cacheKey,
          CachedEnrichment(artwork: image),
          isCurrent: current,
        );
      }
      return current() ? image : null;
    } catch (_) {
      // Provider connectivity and matching are optional, never audio errors.
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final activeSession = widget.backend.session?.sessionId;
    Widget fallback() => MusicArtwork(
      sessionId: activeSession ?? '',
      trackId: activeSession == null ? null : widget.track.id,
      digest: activeSession == null
          ? null
          : widget.track.metadata.artworkDigest,
      artist: widget.track.metadata.artist,
      album: widget.track.metadata.album,
      size: widget.size,
    );
    final pending = _lookupFuture;
    if (pending == null) return fallback();
    return FutureBuilder<mi.ExternalArtwork?>(
      future: pending,
      builder: (context, snapshot) {
        final art = snapshot.data;
        if (art == null ||
            widget.backend.currentTrack.value?.id != widget.track.id) {
          return fallback();
        }
        return SizedBox.square(
          dimension: widget.size,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: Image.memory(
              art.bytes,
              fit: BoxFit.cover,
              cacheWidth: (widget.size * MediaQuery.devicePixelRatioOf(context))
                  .ceil(),
              excludeFromSemantics: true,
              errorBuilder: (_, _, _) => fallback(),
            ),
          ),
        );
      },
    );
  }
}
