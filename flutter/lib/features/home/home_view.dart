import 'package:material_ui/material_ui.dart';
import 'package:kiyora_ui/kiyora_ui.dart';
import 'package:flutter/foundation.dart' show listEquals;

import '../../core/bridge/generated/api/content.dart' as content;
import '../../core/bridge/generated/api/edits.dart' as edits;
import '../../core/bridge/generated/api.dart' as api;
import '../../core/notifications/user_error.dart';
import '../../core/routing/navigation.dart';
import '../../core/state/backend_controller.dart';
import '../../core/widgets/artwork.dart';
import '../library/track_actions.dart';

class HomeView extends StatefulWidget {
  const HomeView({
    super.key,
    required this.backend,
    required this.navigation,
    this.mobile = false,
    this.onOpenLibraryTracks,
    this.pinnedPlaylistIds = const [],
    this.onPinnedPlaylistIdsChanged,
  });
  final BackendController backend;
  final MusicNavigation navigation;
  final bool mobile;
  final VoidCallback? onOpenLibraryTracks;
  final List<String> pinnedPlaylistIds;
  final ValueChanged<List<String>>? onPinnedPlaylistIdsChanged;
  @override
  State<HomeView> createState() => _HomeViewState();
}

enum _HomeTracksContext { library, favorites, listeningHistory }

class _HomeViewState extends State<HomeView> {
  api.Session? _session;
  int _generation = 0;
  late List<String> _pinnedIds;

  // Sliver children may subscribe after a request has already failed.
  // Attach an error handler immediately; FutureBuilder still sees the error.
  Future<T> _request<T>(Future<T> Function() load) {
    final future = Future<T>.sync(load);
    future.ignore();
    return future;
  }

  late Future<List<api.Track>> _tracksFuture;
  late Future<List<content.Playlist>> _playlistsFuture;
  late Future<List<api.Track>> _recentFuture;
  late Future<List<api.Track>> _likedFuture;
  late Future<List<content.Album>> _albumsFuture;
  late Future<List<content.Artist>> _artistsFuture;
  @override
  void initState() {
    super.initState();
    _pinnedIds = List.of(widget.pinnedPlaylistIds);
    _refresh();
    _subscribe(widget.backend);
  }

  @override
  void dispose() {
    _unsubscribe(widget.backend);
    super.dispose();
  }

  void _subscribe(BackendController backend) {
    backend.addListener(_sessionChanged);
    backend.libraryRevision.addListener(_refresh);
    backend.favoriteRevision.addListener(_favoriteChanged);
  }

  void _unsubscribe(BackendController backend) {
    backend.removeListener(_sessionChanged);
    backend.libraryRevision.removeListener(_refresh);
    backend.favoriteRevision.removeListener(_favoriteChanged);
  }

  @override
  void didUpdateWidget(covariant HomeView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!listEquals(oldWidget.pinnedPlaylistIds, widget.pinnedPlaylistIds)) {
      _pinnedIds = List.of(widget.pinnedPlaylistIds);
    }
    if (oldWidget.backend != widget.backend) {
      _unsubscribe(oldWidget.backend);
      _subscribe(widget.backend);
      _session = null;
      _generation++;
      _refresh();
    } else {
      _sessionChanged();
    }
  }

  void _sessionChanged() {
    if (_session != widget.backend.session) _refresh();
  }

  void _favoriteChanged() {
    if (_session != widget.backend.session) {
      _refresh();
    } else if (_session != null) {
      _retryLiked();
    }
  }

  void _refresh() {
    setState(() {
      final session = widget.backend.session;
      if (_session != session) {
        _session = session;
        _generation++;
      }
      if (session == null) return;
      _loadTracks();
      _loadPlaylists();
      _loadRecent();
      _loadLiked();
      _loadAlbums();
      _loadArtists();
    });
  }

  String get _id => _session!.sessionId;

  void _loadTracks() {
    final id = _id;
    _tracksFuture = _request(
      () => api.library_(sessionId: id, query: null, offset: 0, limit: 12),
    );
  }

  void _loadPlaylists() {
    final id = _id;
    _playlistsFuture = _request(
      // Show a bounded set of actual playlists while allowing useful pins.
      () => content.playlists(sessionId: id, query: null, offset: 0, limit: 60),
    );
  }

  void _loadRecent() {
    final id = _id;
    _recentFuture = _request(
      () => content.recentlyPlayed(sessionId: id, limit: 12),
    );
  }

  void _loadLiked() {
    final id = _id;
    _likedFuture = _request(
      () async => (await edits.favorites(
        sessionId: id,
        setName: 'liked',
        offset: 0,
        limit: 12,
      )).tracks,
    );
  }

  void _loadAlbums() {
    final id = _id;
    _albumsFuture = _request(
      () => content.albums(sessionId: id, query: '', offset: 0, limit: 12),
    );
  }

  void _loadArtists() {
    final id = _id;
    _artistsFuture = _request(
      () => content.artists(sessionId: id, query: '', offset: 0, limit: 12),
    );
  }

  void _retry(void Function() load) {
    if (_session != widget.backend.session) {
      _refresh();
    } else if (_session != null) {
      setState(load);
    }
  }

  void _retryTracks() => _retry(_loadTracks);
  void _retryPlaylists() => _retry(_loadPlaylists);
  void _retryRecent() => _retry(_loadRecent);
  void _retryLiked() => _retry(_loadLiked);
  void _retryAlbums() => _retry(_loadAlbums);
  void _retryArtists() => _retry(_loadArtists);

  Widget _loadingSection(String title) => SliverToBoxAdapter(
    child: Padding(
      padding: EdgeInsets.fromLTRB(widget.mobile ? 16 : 24, 16, 16, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 12),
          const LinearProgressIndicator(minHeight: 2),
        ],
      ),
    ),
  );

  Widget _failedSection(String title, Object? error, VoidCallback retry) =>
      SliverToBoxAdapter(
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: widget.mobile ? 16 : 24,
            vertical: 12,
          ),
          child: Row(
            children: [
              Expanded(child: Text('$title: ${userErrorMessage(error)}')),
              ObsidianButton(onPressed: retry, label: 'Повторить'),
            ],
          ),
        ),
      );

  void _togglePlaylistPin(String id) {
    if (widget.onPinnedPlaylistIdsChanged == null) return;
    final next = List<String>.of(_pinnedIds);
    if (next.contains(id)) {
      next.remove(id);
    } else {
      if (next.length >= 20) return;
      next.add(id);
    }
    setState(() => _pinnedIds = next);
    widget.onPinnedPlaylistIdsChanged?.call(List.unmodifiable(next));
  }

  Widget _continueListening() => SliverToBoxAdapter(
    child: ValueListenableBuilder<content.TrackDetail?>(
      valueListenable: widget.backend.currentTrack,
      builder: (context, detail, _) {
        final session = _session;
        if (detail == null ||
            session == null ||
            widget.backend.session?.sessionId != session.sessionId) {
          return const SizedBox.shrink();
        }
        final metadata = detail.metadata;
        return Padding(
          padding: EdgeInsets.symmetric(
            horizontal: widget.mobile
                ? KiyoraMetrics.space16
                : KiyoraMetrics.space24,
            vertical: KiyoraMetrics.space12,
          ),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: KiyoraColors.of(context).card,
              borderRadius: BorderRadius.circular(KiyoraMetrics.surfaceRadius),
            ),
            child: Padding(
              padding: const EdgeInsets.all(KiyoraMetrics.space12),
              child: Row(
                children: [
                  SizedBox(
                    width: 80,
                    height: 80,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(
                        KiyoraMetrics.controlRadius,
                      ),
                      child: MusicArtwork(
                        sessionId: session.sessionId,
                        trackId: detail.id,
                        digest: metadata.artworkDigest,
                        artist: metadata.artist,
                        album: metadata.album,
                        size: 80,
                      ),
                    ),
                  ),
                  const SizedBox(width: KiyoraMetrics.space12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          'Продолжить прослушивание',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.labelMedium,
                        ),
                        Text(
                          metadata.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        if (metadata.artist.isNotEmpty)
                          Text(
                            metadata.artist,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                      ],
                    ),
                  ),
                  ValueListenableBuilder<api.Playback>(
                    valueListenable: widget.backend.playback,
                    builder: (context, playback, _) => KiyoraIconButton(
                      tooltip: playbackWantsAudio(playback)
                          ? 'Пауза'
                          : 'Продолжить воспроизведение',
                      icon: playbackWantsAudio(playback)
                          ? Icons.pause_rounded
                          : Icons.play_arrow_rounded,
                      onPressed: widget.backend.switchingProfile
                          ? null
                          : widget.backend.togglePlayback,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    ),
  );

  Widget _section<T>({
    required String title,
    required Future<List<T>> future,
    required Widget Function(List<T>) buildSection,
    required VoidCallback retry,
  }) => FutureBuilder<List<T>>(
    future: future,
    builder: (context, snapshot) {
      if (snapshot.connectionState == ConnectionState.done &&
          snapshot.hasError) {
        return _failedSection(title, snapshot.error, retry);
      }
      final items = snapshot.data;
      if (items == null) return _loadingSection(title);
      if (items.isEmpty)
        return const SliverToBoxAdapter(child: SizedBox.shrink());
      return buildSection(items);
    },
  );

  @override
  Widget build(BuildContext context) {
    if (_session == null) return const SizedBox.shrink();
    final nav = widget.navigation;
    final hour = DateTime.now().hour;
    final greeting = hour < 6
        ? 'Доброй ночи'
        : hour < 12
        ? 'Доброе утро'
        : hour < 18
        ? 'Добрый день'
        : 'Добрый вечер';
    final scroll = CustomScrollView(
      key: PageStorageKey(('home', _session!.profileId, _session!.sessionId)),
      physics: widget.mobile ? const AlwaysScrollableScrollPhysics() : null,
      slivers: [
        _continueListening(),
        SliverPadding(
          padding: widget.mobile
              ? const EdgeInsets.fromLTRB(16, 12, 16, 16)
              : const EdgeInsets.fromLTRB(24, 24, 24, 16),
          sliver: SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                AdaptiveToolbar(title: greeting),
                const SizedBox(height: KiyoraMetrics.space16),
                ActionGroup(
                  minActionWidth: 160,
                  children: [
                    ObsidianButton(
                      label: widget.mobile ? 'Любимое' : 'Любимые композиции',
                      icon: Icons.favorite,
                      onPressed: () =>
                          nav.go(const MusicLocation(Destination.favorites)),
                    ),
                    ObsidianButton(
                      label: 'Добавить музыку',
                      icon: Icons.add,
                      variant: ObsidianButtonVariant.primary,
                      onPressed: () =>
                          nav.go(const MusicLocation(Destination.imports)),
                    ),
                  ],
                ),
                const SizedBox(height: KiyoraMetrics.space20),
                _playlistTiles(nav),
              ],
            ),
          ),
        ),
        _section<api.Track>(
          title: 'Недавно прослушанное',
          future: _recentFuture,
          retry: _retryRecent,
          buildSection: (items) => _tracks(
            'Недавно прослушанное',
            items,
            playbackContext: _HomeTracksContext.listeningHistory,
          ),
        ),
        _section<api.Track>(
          title: 'Любимые композиции',
          future: _likedFuture,
          retry: _retryLiked,
          buildSection: (items) => _tracks(
            'Любимые композиции',
            items,
            playbackContext: _HomeTracksContext.favorites,
            open: () => nav.go(const MusicLocation(Destination.favorites)),
          ),
        ),
        FutureBuilder<List<api.Track>>(
          future: _tracksFuture,
          builder: (context, snapshot) {
            if (snapshot.connectionState == ConnectionState.done &&
                snapshot.hasError) {
              return _failedSection(
                'Моя медиатека',
                snapshot.error,
                _retryTracks,
              );
            }
            final tracks = snapshot.data;
            if (tracks == null) return _loadingSection('Моя медиатека');
            if (tracks.isEmpty) return _emptyLibrary(nav);
            return _tracks(
              'В вашей медиатеке',
              tracks,
              open:
                  widget.onOpenLibraryTracks ??
                  () => nav.go(const MusicLocation(Destination.library)),
            );
          },
        ),
        _section<content.Album>(
          title: 'Альбомы',
          future: _albumsFuture,
          retry: _retryAlbums,
          buildSection: (albums) => _collection(
            'Альбомы',
            albums
                .map(
                  (album) => _CatalogCard(
                    title: album.title,
                    subtitle: album.artist,
                    icon: Icons.album_outlined,
                    mobile: widget.mobile,
                    onTap: () => nav.go(
                      MusicLocation(
                        Destination.album,
                        title: album.title,
                        artist: album.artist,
                      ),
                    ),
                  ),
                )
                .toList(),
          ),
        ),
        _section<content.Artist>(
          title: 'Исполнители',
          future: _artistsFuture,
          retry: _retryArtists,
          buildSection: (artists) => _collection(
            'Исполнители',
            artists
                .map(
                  (artist) => _CatalogCard(
                    title: artist.name,
                    subtitle: 'Исполнитель',
                    icon: Icons.person_outline,
                    mobile: widget.mobile,
                    round: true,
                    onTap: () => nav.go(
                      MusicLocation(
                        Destination.artist,
                        title: artist.name,
                        artist: artist.name,
                      ),
                    ),
                  ),
                )
                .toList(),
          ),
        ),
        const SliverToBoxAdapter(child: SizedBox(height: 24)),
      ],
    );
    return KeyedSubtree(
      key: ValueKey(_generation),
      child: widget.mobile
          ? RefreshIndicator(
              onRefresh: () async {
                // The independent sections continue loading after the gesture.
                _refresh();
              },
              child: scroll,
            )
          : scroll,
    );
  }

  Widget _playlistTiles(MusicNavigation nav) =>
      FutureBuilder<List<content.Playlist>>(
        future: _playlistsFuture,
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.done &&
              snapshot.hasError) {
            return Row(
              children: [
                Expanded(child: Text(userErrorMessage(snapshot.error))),
                ObsidianButton(onPressed: _retryPlaylists, label: 'Повторить'),
              ],
            );
          }
          final playlists = snapshot.data;
          if (playlists == null) {
            return const Padding(
              padding: EdgeInsets.symmetric(vertical: 12),
              child: LinearProgressIndicator(minHeight: 2),
            );
          }
          if (playlists.isEmpty) return const SizedBox.shrink();
          final pinned = <content.Playlist>[];
          final others = <content.Playlist>[];
          for (final playlist in playlists) {
            (_pinnedIds.contains(playlist.id) ? pinned : others).add(playlist);
          }
          pinned.sort(
            (a, b) =>
                _pinnedIds.indexOf(a.id).compareTo(_pinnedIds.indexOf(b.id)),
          );
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (pinned.isNotEmpty) ...[
                const KiyoraSectionHeader(title: 'Закреплённые плейлисты'),
                const SizedBox(height: KiyoraMetrics.space12),
                _playlistGrid(nav, pinned),
                const SizedBox(height: KiyoraMetrics.space16),
              ],
              if (others.isNotEmpty) ...[
                const KiyoraSectionHeader(title: 'Ваши плейлисты'),
                const SizedBox(height: KiyoraMetrics.space12),
                _playlistGrid(nav, others.take(6).toList()),
              ],
            ],
          );
        },
      );

  Widget _playlistGrid(MusicNavigation nav, List<content.Playlist> playlists) =>
      ResponsiveGrid(
        minItemWidth:
            180 * MediaQuery.textScalerOf(context).scale(1).clamp(1, 1.5),
        maxColumns: 3,
        children: [
          for (final playlist in playlists)
            Material(
              color: KiyoraColors.of(context).card,
              borderRadius: BorderRadius.circular(KiyoraMetrics.surfaceRadius),
              child: Row(
                children: [
                  Expanded(
                    child: KiyoraPlaylistRow(
                      title: playlist.title,
                      artwork: const ObsidianArtwork(
                        child: Icon(Icons.playlist_play),
                      ),
                      onTap: () => nav.go(
                        MusicLocation(
                          Destination.playlist,
                          id: playlist.id,
                          title: playlist.title,
                        ),
                      ),
                    ),
                  ),
                  if (widget.onPinnedPlaylistIdsChanged != null)
                    KiyoraIconButton(
                      tooltip: _pinnedIds.contains(playlist.id)
                          ? 'Открепить плейлист'
                          : 'Закрепить плейлист',
                      icon: _pinnedIds.contains(playlist.id)
                          ? Icons.push_pin_rounded
                          : Icons.push_pin_outlined,
                      onPressed: () => _togglePlaylistPin(playlist.id),
                    ),
                ],
              ),
            ),
        ],
      );

  Widget _emptyLibrary(MusicNavigation nav) => SliverToBoxAdapter(
    child: KiyoraEmptyState(
      title: 'Начните со своей любимой музыки',
      message:
          'Добавьте файлы — KIYORA сохранит их в вашей библиотеке Telegram.',
      action: KiyoraPrimaryButton(
        label: 'Добавить музыку',
        icon: Icons.add,
        onPressed: () => nav.go(const MusicLocation(Destination.imports)),
      ),
    ),
  );
  Future<void> _playFromContext(
    _HomeTracksContext collection,
    api.Track selected,
  ) {
    final b = widget.backend;
    return b.playContext(
      (session) => switch (collection) {
        _HomeTracksContext.library => content.playLibraryContext(
          sessionId: session,
          downloadedOnly: false,
          sort: api.TrackSort.existing,
          selectedTrackId: selected.id,
        ),
        _HomeTracksContext.favorites => content.playFavoritesContext(
          sessionId: session,
          setName: 'liked',
          selectedTrackId: selected.id,
        ),
        _HomeTracksContext.listeningHistory =>
          content.playListeningHistoryContext(
            sessionId: session,
            selectedTrackId: selected.id,
          ),
      },
    );
  }

  Widget _tracks(
    String title,
    List<api.Track> tracks, {
    VoidCallback? open,
    _HomeTracksContext playbackContext = _HomeTracksContext.library,
  }) {
    final backend = widget.backend;
    final session = _session!;
    final generation = _generation;
    bool isCurrent() =>
        mounted &&
        identical(widget.backend, backend) &&
        backend.session == session &&
        _generation == generation;
    return _collection(title, [
      for (final track in tracks)
        _TrackCard(
          key: ValueKey(track.id),
          sessionId: session.sessionId,
          track: track,
          mobile: widget.mobile,
          onTap: () {
            if (isCurrent()) _playFromContext(playbackContext, track);
          },
          onMenu: () {
            if (isCurrent()) {
              showTrackActions(context, backend, widget.navigation, track);
            }
          },
        ),
    ], open: open);
  }

  Widget _collection(String title, List<Widget> cards, {VoidCallback? open}) =>
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.only(top: 12, bottom: 20),
          child: Column(
            children: [
              Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: widget.mobile ? 16 : 24,
                ),
                child: KiyoraSectionHeader(
                  title: title,
                  action: open == null ? null : 'Показать всё',
                  onAction: open,
                ),
              ),
              const SizedBox(height: 12),
              SizedBox(
                height:
                    (widget.mobile
                        ? KiyoraMetrics.artworkGridMobile
                        : KiyoraMetrics.artworkGridDesktop) +
                    KiyoraMetrics.space24 +
                    MediaQuery.textScalerOf(context).scale(82),
                child: ListView.separated(
                  key: PageStorageKey((
                    'home-collection',
                    _session!.sessionId,
                    title,
                  )),
                  primary: false,
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  scrollDirection: Axis.horizontal,
                  itemCount: cards.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 4),
                  itemBuilder: (_, i) => cards[i],
                ),
              ),
            ],
          ),
        ),
      );
}

class _TrackCard extends StatefulWidget {
  const _TrackCard({
    super.key,
    required this.sessionId,
    required this.track,
    required this.onTap,
    required this.onMenu,
    required this.mobile,
  });
  final String sessionId;
  final api.Track track;
  final VoidCallback onTap, onMenu;
  final bool mobile;
  @override
  State<_TrackCard> createState() => _TrackCardState();
}

class _TrackCardState extends State<_TrackCard> {
  bool _hover = false;
  @override
  Widget build(BuildContext context) => MouseRegion(
    onEnter: (_) => setState(() => _hover = true),
    onExit: (_) => setState(() => _hover = false),
    child: GestureDetector(
      onLongPress: widget.onMenu,
      child: KiyoraMediaCard(
        width: widget.mobile ? 144 : 176,
        title: widget.track.title,
        subtitle: widget.track.artist,
        onTap: widget.onTap,
        artwork: Stack(
          fit: StackFit.expand,
          children: [
            MusicArtwork(
              sessionId: widget.sessionId,
              trackId: widget.track.id,
              digest: widget.track.artworkDigest,
              artist: widget.track.artist,
              album: widget.track.album,
              size: widget.mobile
                  ? KiyoraMetrics.artworkGridMobile
                  : KiyoraMetrics.artworkGridDesktop,
            ),
            if (widget.mobile || _hover)
              Positioned(
                right: KiyoraMetrics.space4,
                bottom: KiyoraMetrics.space4,
                child: Material(
                  color: KiyoraColors.of(context).panel,
                  borderRadius: BorderRadius.circular(
                    KiyoraMetrics.controlRadius,
                  ),
                  child: KiyoraIconButton(
                    tooltip: widget.mobile
                        ? 'Действия с композицией'
                        : 'Воспроизвести',
                    onPressed: widget.mobile ? widget.onMenu : widget.onTap,
                    icon: widget.mobile ? Icons.more_horiz : Icons.play_arrow,
                  ),
                ),
              ),
          ],
        ),
      ),
    ),
  );
}

class _CatalogCard extends StatelessWidget {
  const _CatalogCard({
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.onTap,
    required this.mobile,
    this.round = false,
  });
  final String title, subtitle;
  final IconData icon;
  final VoidCallback onTap;
  final bool round, mobile;
  @override
  Widget build(BuildContext context) => KiyoraMediaCard(
    width: mobile ? 144 : 176,
    title: title,
    subtitle: subtitle,
    onTap: onTap,
    artwork: Container(
      decoration: BoxDecoration(
        color: KiyoraColors.of(context).card,
        shape: round ? BoxShape.circle : BoxShape.rectangle,
        borderRadius: round
            ? null
            : BorderRadius.circular(KiyoraMetrics.surfaceRadius),
      ),
      child: Icon(icon, size: KiyoraMetrics.space48),
    ),
  );
}
