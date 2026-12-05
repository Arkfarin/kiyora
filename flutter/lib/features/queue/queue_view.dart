import 'package:material_ui/material_ui.dart';

import '../../core/bridge/generated/api/content.dart' as content;
import '../../core/bridge/generated/api.dart' as api;
import '../../core/state/backend_controller.dart';
import '../../core/state/paged_query.dart';
import '../../core/widgets/artwork.dart';

class QueueView extends StatefulWidget {
  const QueueView({super.key, required this.backend});
  final BackendController backend;
  @override
  State<QueueView> createState() => _QueueViewState();
}

class _QueueViewState extends State<QueueView> {
  static const double _itemExtent = 76;
  final ScrollController _scroll = ScrollController();
  late final PagedQuery<(int, String, content.TrackDetail?)> _page;
  api.Queue? _revision;
  int _generation = 0;
  bool _initialized = false;

  bool _sameRevision(api.Queue? a, api.Queue? b) =>
      a?.id == b?.id && a?.revision == b?.revision;

  void _edit(api.Queue? expected, api.QueueEdit edit) {
    if (mounted &&
        !_page.loading &&
        expected != null &&
        _sameRevision(expected, widget.backend.queue.value)) {
      widget.backend.editQueue(edit);
    }
  }

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_prefetchOnScroll);
    _page = PagedQuery((offset, limit) async {
      final generation = _generation;
      final backend = widget.backend;
      final session = backend.sessionId;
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
        backend.queue.value = page.queue;
        return [];
      }
      return [
        for (var i = 0; i < page.trackIds.length; i++)
          (page.offset + i, page.trackIds[i], page.details[i]),
      ];
    });
    widget.backend.queue.addListener(_changed);
    _changed();
  }

  void _prefetchOnScroll() {
    if (!_scroll.hasClients || _page.loading || _page.error != null) return;
    final position = _scroll.position;
    if (_page.firstOffset > 0 &&
        position.pixels <= _page.firstOffset * _itemExtent + 400) {
      _page.previous();
    } else if (_page.hasMore && position.extentAfter < 800) {
      _page.next();
    }
  }

  void _changed() {
    final latest = widget.backend.queue.value;
    if (!_initialized || !_sameRevision(latest, _revision)) {
      final preserve =
          _initialized &&
          latest != null &&
          latest.id == _revision?.id &&
          BigInt.from(_page.firstOffset) < latest.total;
      _initialized = true;
      _generation++;
      _revision = latest;
      _page.reset(preserveItems: preserve);
    }
  }

  @override
  void didUpdateWidget(covariant QueueView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.backend != widget.backend) {
      oldWidget.backend.queue.removeListener(_changed);
      widget.backend.queue.addListener(_changed);
      _initialized = false;
      _changed();
    }
  }

  @override
  void dispose() {
    _scroll.removeListener(_prefetchOnScroll);
    _scroll.dispose();
    widget.backend.queue.removeListener(_changed);
    _page.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _page,
    builder: (context, _) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _prefetchOnScroll();
      });
      final revision = _revision;
      final items = _page.items;
      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(20),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                'Очередь',
                style: Theme.of(context).textTheme.titleLarge,
              ),
            ),
          ),
          if (_page.loading) const LinearProgressIndicator(),
          if (_page.error != null)
            TextButton(
              onPressed: _page.reset,
              child: const Text('Не удалось загрузить очередь. Повторить'),
            ),
          if (_page.items.isEmpty && !_page.loading && _page.error == null)
            const Expanded(
              child: Center(child: Text('Добавьте музыку в очередь')),
            )
          else
            Expanded(
              child: ReorderableListView.builder(
                buildDefaultDragHandles: false,
                scrollController: _scroll,
                itemExtent: _itemExtent,
                header: _page.firstOffset > 0
                    ? SizedBox(height: _page.firstOffset * _itemExtent)
                    : null,
                footer: _page.hasMore ? const SizedBox(height: 16) : null,
                itemCount: items.length,
                onReorderItem: (from, to) {
                  if (from == to) return;
                  if (from < 0 ||
                      to < 0 ||
                      from >= items.length ||
                      to >= items.length)
                    return;
                  _edit(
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
                      onJump: () =>
                          _edit(revision, api.QueueEdit.jump(index: position)),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          PopupMenuButton<String>(
                            tooltip: 'Действия с композицией',
                            onSelected: (action) =>
                                _edit(revision, switch (action) {
                                  'up' => api.QueueEdit.move(
                                    from: position,
                                    to: position - 1,
                                  ),
                                  'down' => api.QueueEdit.move(
                                    from: position,
                                    to: position + 1,
                                  ),
                                  _ => api.QueueEdit.remove(index: position),
                                }),
                            itemBuilder: (_) => [
                              if (position > 0)
                                const PopupMenuItem(
                                  value: 'up',
                                  child: Text('Переместить выше'),
                                ),
                              if (position + 1 < (revision?.total.toInt() ?? 0))
                                const PopupMenuItem(
                                  value: 'down',
                                  child: Text('Переместить ниже'),
                                ),
                              const PopupMenuItem(
                                value: 'remove',
                                child: Text('Убрать из очереди'),
                              ),
                            ],
                          ),
                          ReorderableDragStartListener(
                            index: i,
                            child: const Padding(
                              padding: EdgeInsets.all(12),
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
    selected: selected,
    leading: MusicArtwork(
      sessionId: backend.sessionId,
      trackId: track?.id,
      digest: track?.metadata.artworkDigest,
      size: 40,
    ),
    title: Text(
      track?.metadata.title ?? 'Композиция недоступна',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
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
