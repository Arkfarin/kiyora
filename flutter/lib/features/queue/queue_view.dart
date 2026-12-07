import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/theme/kiyora_theme.dart';
import '../../core/bridge/generated/api/content.dart' as content;
import '../../core/bridge/generated/api/edits.dart' as edits;
import '../../core/bridge/generated/api.dart' as api;
import '../../core/state/backend_controller.dart';
import '../../core/state/paged_query.dart';
import '../../core/state/sync_capabilities.dart';
import '../../core/widgets/artwork.dart';
import '../../core/widgets/equalizer_indicator.dart';
import '../../core/widgets/selected_builder.dart';
import '../library/track_actions.dart' show setTrackFavorite;
import '../library/track_details.dart';

class QueueView extends StatefulWidget {
  const QueueView({super.key, required this.backend});
  final BackendController backend;
  @override
  State<QueueView> createState() => _QueueViewState();
}

class _QueueViewState extends State<QueueView> {
  static const double _itemExtent = KiyoraMetrics.playlistRowHeight;
  final ScrollController _scroll = ScrollController();
  late final PagedQuery<(int, String, content.TrackDetail?)> _page;
  api.Queue? _revision;
  String? _session;
  int _generation = 0;
  bool _initialized = false;
  final _favoriteStates = <String, bool>{};
  final _favoritePending = <String, int>{};
  int _favoriteFetchEpoch = 0;
  int _favoriteEditToken = 0;
  String? _favoriteQueryKey;

  /// One indexed lookup per visible window, including duplicate occurrences.
  /// Existing rows stay interactive while the favorite membership is fetched.
  void _refreshFavorites() {
    final session = _session;
    if (!mounted ||
        session == null ||
        !widget.backend.hasLibrary ||
        widget.backend.session?.sessionId != session ||
        _page.loading ||
        _page.error != null ||
        _page.items.isEmpty) {
      return;
    }
    final uniqueIds = _page.items.map((entry) => entry.$2).toSet();
    final ids = uniqueIds.toList();
    if (ids.isEmpty) return;
    final fingerprint =
        '$session:$_generation:${_page.firstOffset}:'
        '${_page.items.length}:${widget.backend.favoriteRevision.value}:'
        '${widget.backend.libraryRevision.value}';
    if (_favoriteQueryKey == fingerprint) return;
    _favoriteQueryKey = fingerprint;
    final fetchEpoch = ++_favoriteFetchEpoch;
    // Native membership accepts at most 500 IDs; the bounded paging window
    // holds at most 640 and is split into two batches when necessary.
    final chunks = <List<String>>[
      for (var i = 0; i < ids.length; i += 500)
        ids.sublist(i, i + 500 < ids.length ? i + 500 : ids.length),
    ];
    unawaited(
      Future.wait([
            for (final chunk in chunks)
              Future.sync(
                () => edits.favoriteMembership(
                  sessionId: session,
                  setName: 'liked',
                  trackIds: chunk,
                ),
              ),
          ])
          .then((results) {
            final flags = results.expand((flags) => flags).toList();
            if (!mounted ||
                session != _session ||
                fetchEpoch != _favoriteFetchEpoch ||
                flags.length != ids.length) {
              return;
            }
            setState(() {
              _favoriteStates.removeWhere(
                (id, _) =>
                    !uniqueIds.contains(id) &&
                    !_favoritePending.containsKey(id),
              );
              for (var i = 0; i < ids.length; i++) {
                if (!_favoritePending.containsKey(ids[i])) {
                  _favoriteStates[ids[i]] = flags[i];
                }
              }
            });
          })
          .catchError((Object _) {
            if (mounted && fetchEpoch == _favoriteFetchEpoch)
              _favoriteQueryKey = null;
            // The queue is local and remains visible even if favorites cannot be read.
          }),
    );
  }

  void _toggleFavorite(String trackId) {
    if (_favoritePending.containsKey(trackId)) return;
    final current = _favoriteStates[trackId];
    if (current == null) return;
    final session = _session;
    final backend = widget.backend;
    if (session == null ||
        session != backend.session?.sessionId ||
        !canEditLocalFavorite(backend))
      return;
    final token = ++_favoriteEditToken;
    _favoritePending[trackId] = token;
    setState(() => _favoriteStates[trackId] = !current);
    unawaited(() async {
      bool? resolved;
      try {
        await setTrackFavorite(backend, trackId, !current);
        resolved = await backend.isFavorite(trackId);
      } catch (_) {
        // The controller has the actual error; resync the affected row only.
      } finally {
        if (mounted &&
            backend == widget.backend &&
            session == _session &&
            session == backend.session?.sessionId &&
            _favoritePending[trackId] == token) {
          // Membership fetched during this write may still contain its old
          // value. Invalidate that read before unlocking the duplicate rows.
          _favoriteFetchEpoch++;
          _favoriteQueryKey = null;
          setState(() {
            _favoritePending.remove(trackId);
            if (resolved == null) {
              _favoriteStates.remove(trackId);
            } else {
              _favoriteStates[trackId] = resolved;
            }
          });
          _refreshFavorites();
        }
      }
    }());
  }

  bool _sameRevision(api.Queue? a, api.Queue? b) =>
      a?.id == b?.id && a?.revision == b?.revision;

  void _edit(int generation, api.Queue? expected, api.QueueEdit edit) {
    if (mounted &&
        generation == _generation &&
        _session != null &&
        _session == widget.backend.session?.sessionId &&
        !widget.backend.switchingProfile &&
        !_page.loading &&
        _page.error == null &&
        expected != null &&
        _sameRevision(expected, widget.backend.queue.value)) {
      final backend = widget.backend;
      final session = _session;
      // The interactive lane may wait behind a transport command. Bind
      // occurrence indices to the snapshot that supplied them.
      backend.playContext((sessionId) async {
        if (sessionId != session ||
            backend.switchingProfile ||
            !_sameRevision(expected, backend.queue.value)) {
          throw StateError('Queue changed before edit');
        }
        try {
          final result = await api.editQueue(
            sessionId: sessionId,
            queueId: expected.id,
            revision: expected.revision,
            edit: edit,
          );
          final latest = backend.queue.value;
          if (latest != null &&
              (latest.id != expected.id || latest.revision > result.revision)) {
            return latest;
          }
          return result;
        } catch (_) {
          if (backend.session?.sessionId == sessionId) {
            final fresh = await api.queue(
              sessionId: sessionId,
              offset: 0,
              limit: 1,
            );
            if (backend.session?.sessionId == sessionId) {
              final latest = backend.queue.value;
              if (latest == null ||
                  _sameRevision(latest, expected) ||
                  (latest.id == fresh.queue.id &&
                      latest.revision <= fresh.queue.revision)) {
                backend.queue.value = fresh.queue;
              }
            }
          }
          rethrow;
        }
      });
    }
  }

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_prefetchOnScroll);
    _page = PagedQuery((offset, limit) async {
      final generation = _generation;
      final backend = widget.backend;
      final session = _session;
      if (session == null) return [];
      final page = await api.queue(
        sessionId: session,
        offset: offset,
        limit: limit,
      );
      if (!mounted ||
          generation != _generation ||
          backend != widget.backend ||
          backend.session?.sessionId != session) {
        return [];
      }
      if (!_sameRevision(_revision, page.queue)) {
        final expected = _revision;
        if (expected?.id == page.queue.id &&
            page.queue.revision < expected!.revision) {
          throw StateError('Stale queue page');
        }
        backend.queue.value = page.queue;
        return [];
      }
      final expectedCount = (page.queue.total.toInt() - offset).clamp(0, limit);
      if (page.offset != offset ||
          page.trackIds.length != expectedCount ||
          page.details.length != page.trackIds.length) {
        throw StateError('Incomplete queue page');
      }
      return [
        for (var i = 0; i < page.trackIds.length; i++)
          (page.offset + i, page.trackIds[i], page.details[i]),
      ];
    });
    _page.addListener(_refreshFavorites);
    widget.backend.queue.addListener(_changed);
    widget.backend.addListener(_changed);
    widget.backend.favoriteRevision.addListener(_refreshFavorites);
    widget.backend.libraryRevision.addListener(_refreshFavorites);
    _changed();
  }

  void _prefetchOnScroll() {
    if (!_scroll.hasClients || _page.loading || _page.error != null) return;
    final position = _scroll.position;
    if (_page.firstOffset > 0 &&
        position.pixels <= _page.firstOffset * _itemExtent + 400) {
      _page.previous();
    } else if (_hasMore && position.extentAfter < 800) {
      _page.next();
    }
  }

  bool get _hasMore =>
      _page.hasMore &&
      _page.firstOffset + _page.items.length < (_revision?.total.toInt() ?? 0);

  void _retry() {
    _generation++;
    _favoriteQueryKey = null;
    _favoriteFetchEpoch++;
    _page.reset(preserveItems: true);
  }

  void _changed() {
    final session = widget.backend.session?.sessionId;
    final latest = widget.backend.queue.value;
    final sameSession = session == _session;
    if (!_initialized || !sameSession || !_sameRevision(latest, _revision)) {
      final preserve =
          _initialized &&
          sameSession &&
          latest != null &&
          latest.id == _revision?.id &&
          BigInt.from(_page.firstOffset) < latest.total;
      _initialized = true;
      _generation++;
      _favoriteQueryKey = null;
      _favoriteFetchEpoch++;
      if (!sameSession) {
        _favoriteStates.clear();
        _favoritePending.clear();
      }
      _session = session;
      _revision = latest;
      _page.reset(preserveItems: preserve);
    } else if (latest != _revision) {
      setState(() => _revision = latest);
    }
  }

  @override
  void didUpdateWidget(covariant QueueView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.backend != widget.backend) {
      oldWidget.backend.queue.removeListener(_changed);
      oldWidget.backend.removeListener(_changed);
      oldWidget.backend.favoriteRevision.removeListener(_refreshFavorites);
      oldWidget.backend.libraryRevision.removeListener(_refreshFavorites);
      widget.backend.queue.addListener(_changed);
      widget.backend.addListener(_changed);
      widget.backend.favoriteRevision.addListener(_refreshFavorites);
      widget.backend.libraryRevision.addListener(_refreshFavorites);
      _initialized = false;
      _session = null;
      _favoriteStates.clear();
      _favoritePending.clear();
      _changed();
    }
  }

  @override
  void dispose() {
    _scroll.removeListener(_prefetchOnScroll);
    _scroll.dispose();
    widget.backend.queue.removeListener(_changed);
    widget.backend.removeListener(_changed);
    widget.backend.favoriteRevision.removeListener(_refreshFavorites);
    widget.backend.libraryRevision.removeListener(_refreshFavorites);
    _page.removeListener(_refreshFavorites);
    _page.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([_page, widget.backend]),
    builder: (context, _) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _prefetchOnScroll();
      });
      final revision = _revision;
      final items = _page.items;
      final generation = _generation;
      final editable =
          !widget.backend.switchingProfile &&
          !_page.loading &&
          _page.error == null &&
          revision != null;
      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: KiyoraMetrics.space16,
              vertical: KiyoraMetrics.space8,
            ),
            child: Row(
              children: [
                Expanded(
                  child: Semantics(
                    header: true,
                    child: Text(
                      'Очередь',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                ),
                if (revision != null)
                  Flexible(
                    child: Text(
                      'Всего: ${revision.total}',
                      textAlign: TextAlign.end,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
              ],
            ),
          ),
          if (_page.loading) const LinearProgressIndicator(),
          if (_page.error != null)
            TextButton(
              onPressed: _retry,
              child: const Text('Не удалось загрузить очередь. Повторить'),
            ),
          if (revision?.total == BigInt.zero &&
              items.isEmpty &&
              !_page.loading &&
              _page.error == null)
            const Expanded(
              child: Center(
                child: Padding(
                  padding: EdgeInsets.all(KiyoraMetrics.space16),
                  child: Text(
                    'Добавьте музыку в очередь',
                    textAlign: TextAlign.center,
                  ),
                ),
              ),
            )
          else
            Expanded(
              child: ReorderableListView.builder(
                key: ValueKey((generation, _page.firstOffset, items.length)),
                buildDefaultDragHandles: false,
                scrollController: _scroll,
                itemExtent: _itemExtent,
                header: _page.firstOffset > 0
                    ? SizedBox(height: _page.firstOffset * _itemExtent)
                    : null,
                footer: _hasMore
                    ? const SizedBox(height: KiyoraMetrics.space16)
                    : null,
                itemCount: items.length,
                onReorderItem: (from, to) {
                  if (!identical(items, _page.items) || from == to) return;
                  if (from < 0 ||
                      to < 0 ||
                      from >= items.length ||
                      to >= items.length)
                    return;
                  _edit(
                    generation,
                    revision,
                    api.QueueEdit.move(from: items[from].$1, to: items[to].$1),
                  );
                },
                itemBuilder: (context, i) {
                  final (position, id, track) = items[i];
                  final current = revision?.position?.toInt();
                  return KeyedSubtree(
                    key: ValueKey('${revision?.id}:$position:$id'),
                    child: _QueueRow(
                      backend: widget.backend,
                      id: id,
                      track: track,
                      position: position,
                      selected: position == current,
                      status: position == current
                          ? 'Сейчас играет'
                          : position == (current ?? -2) + 1
                          ? 'Далее в очереди'
                          : null,
                      onJump: () => _edit(
                        generation,
                        revision,
                        api.QueueEdit.jump(index: position),
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            tooltip: _favoriteStates[id] == true
                                ? 'Убрать из избранного'
                                : 'Добавить в избранное',
                            onPressed:
                                canEditLocalFavorite(widget.backend) &&
                                    _favoriteStates.containsKey(id) &&
                                    !_favoritePending.containsKey(id)
                                ? () => _toggleFavorite(id)
                                : null,
                            constraints: const BoxConstraints(
                              minWidth: KiyoraMetrics.interactiveTarget,
                              minHeight: KiyoraMetrics.interactiveTarget,
                            ),
                            padding: EdgeInsets.zero,
                            icon: Icon(
                              _favoriteStates[id] == true
                                  ? Icons.favorite
                                  : Icons.favorite_border,
                              size: KiyoraMetrics.iconNormal,
                              color: _favoriteStates[id] == true
                                  ? Theme.of(context).colorScheme.primary
                                  : null,
                            ),
                          ),
                          PopupMenuButton<String>(
                            enabled: editable || track != null,
                            tooltip: 'Действия с композицией',
                            onSelected: (action) {
                              if (action == 'details') {
                                if (track != null &&
                                    _session ==
                                        widget.backend.session?.sessionId) {
                                  showTrackDetailsSheet(
                                    context,
                                    widget.backend,
                                    track,
                                    onFavorite: (liked) => setTrackFavorite(
                                      widget.backend,
                                      id,
                                      liked,
                                    ),
                                  );
                                }
                                return;
                              }
                              if (!editable) return;
                              _edit(generation, revision, switch (action) {
                                'up' => api.QueueEdit.move(
                                  from: position,
                                  to: position - 1,
                                ),
                                'down' => api.QueueEdit.move(
                                  from: position,
                                  to: position + 1,
                                ),
                                _ => api.QueueEdit.remove(index: position),
                              });
                            },
                            itemBuilder: (_) => [
                              if (track != null)
                                const PopupMenuItem(
                                  value: 'details',
                                  child: Text('Сведения'),
                                ),
                              if (position > 0)
                                PopupMenuItem(
                                  value: 'up',
                                  enabled: editable,
                                  child: Text('Переместить выше'),
                                ),
                              if (position + 1 < (revision?.total.toInt() ?? 0))
                                PopupMenuItem(
                                  value: 'down',
                                  enabled: editable,
                                  child: Text('Переместить ниже'),
                                ),
                              PopupMenuItem(
                                value: 'remove',
                                enabled: editable,
                                child: Text('Убрать из очереди'),
                              ),
                            ],
                          ),
                          ReorderableDragStartListener(
                            enabled: editable,
                            index: i,
                            child: const Padding(
                              padding: EdgeInsets.all(KiyoraMetrics.space12),
                              child: Tooltip(
                                message: 'Перетащить',
                                child: Icon(Icons.drag_handle),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
        ],
      );
    },
  );
}

class _QueueRow extends StatelessWidget {
  const _QueueRow({
    required this.backend,
    required this.id,
    required this.track,
    required this.position,
    required this.selected,
    required this.status,
    required this.onJump,
    required this.trailing,
  });
  final BackendController backend;
  final String id;
  final content.TrackDetail? track;
  final int position;
  final bool selected;
  final String? status;
  final VoidCallback onJump;
  final Widget trailing;
  @override
  Widget build(BuildContext context) => ListTile(
    contentPadding: const EdgeInsets.symmetric(
      horizontal: KiyoraMetrics.space8,
    ),
    horizontalTitleGap: KiyoraMetrics.space8,
    minLeadingWidth: KiyoraMetrics.artworkSmall,
    selected: selected,
    selectedTileColor: KiyoraColors.of(context).raised,
    selectedColor: Theme.of(context).colorScheme.onSurface,
    leading: MusicArtwork(
      sessionId: backend.sessionId,
      trackId: track?.id,
      digest: track?.metadata.artworkDigest,
      size: KiyoraMetrics.artworkSmall,
    ),
    title: Row(
      children: [
        if (selected) ...[
          SelectedBuilder(
            listenable: backend.playback,
            select: () => playbackWantsAudio(backend.playback.value),
            builder: (context, active) =>
                KiyoraEqualizerIndicator(active: active),
          ),
          const SizedBox(width: KiyoraMetrics.space8),
        ],
        Expanded(
          child: Text(
            track?.metadata.title ?? 'Композиция недоступна',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    ),
    subtitle: Text(
      status == null
          ? (track?.metadata.artist ?? '')
          : '$status${track?.metadata.artist.isNotEmpty == true ? ' · ${track!.metadata.artist}' : ''}',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    ),
    trailing: trailing,
    onTap: onJump,
  );
}
