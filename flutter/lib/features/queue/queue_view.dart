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
  String? _session;
  int _generation = 0;
  bool _initialized = false;

  bool _sameRevision(api.Queue? a, api.Queue? b) =>
      a?.id == b?.id && a?.revision == b?.revision;

  void _edit(int generation, api.Queue? expected, api.QueueEdit edit) {
    if (mounted &&
        generation == _generation &&
        _session != null &&
        _session == widget.backend.session?.sessionId &&
        !_page.loading &&
        _page.error == null &&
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
    widget.backend.queue.addListener(_changed);
    widget.backend.addListener(_changed);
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
      widget.backend.queue.addListener(_changed);
      widget.backend.addListener(_changed);
      _initialized = false;
      _changed();
    }
  }

  @override
  void dispose() {
    _scroll.removeListener(_prefetchOnScroll);
    _scroll.dispose();
    widget.backend.queue.removeListener(_changed);
    widget.backend.removeListener(_changed);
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
      final generation = _generation;
      final editable =
          !_page.loading && _page.error == null && revision != null;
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
          if (revision != null) Text('Всего: ${revision.total}'),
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
              child: Center(child: Text('Добавьте музыку в очередь')),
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
                footer: _hasMore ? const SizedBox(height: 16) : null,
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
                          PopupMenuButton<String>(
                            enabled: editable,
                            tooltip: 'Действия с композицией',
                            onSelected: (action) =>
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
                            enabled: editable,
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
