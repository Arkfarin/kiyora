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
  late final PagedQuery<(int, String)> _page;
  api.Queue? _revision;
  int _generation = 0;
  bool _initialized = false;

  bool _sameRevision(api.Queue? a, api.Queue? b) =>
      a?.id == b?.id && a?.revision == b?.revision;

  void _edit(api.Queue? expected, api.QueueEdit edit) {
    if (mounted &&
        expected != null &&
        _sameRevision(expected, widget.backend.queue.value)) {
      widget.backend.editQueue(edit);
    }
  }

  @override
  void initState() {
    super.initState();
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
          (page.offset + i, page.trackIds[i]),
      ];
    });
    widget.backend.queue.addListener(_changed);
    _changed();
  }

  void _changed() {
    final latest = widget.backend.queue.value;
    if (!_initialized || !_sameRevision(latest, _revision)) {
      _initialized = true;
      _generation++;
      _revision = latest;
      _page.reset();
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
    widget.backend.queue.removeListener(_changed);
    _page.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _page,
    builder: (context, _) {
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
                header: _page.firstOffset > 0
                    ? TextButton(
                        onPressed: _page.previous,
                        child: const Text('Предыдущие композиции'),
                      )
                    : null,
                footer: _page.hasMore
                    ? TextButton(
                        onPressed: _page.next,
                        child: const Text('Показать ещё'),
                      )
                    : null,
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
                  final (position, id) = items[i];
                  final current = revision?.position?.toInt();
                  return Column(
                    key: ValueKey(
                      '${revision?.id}:${revision?.revision}:$position:$id',
                    ),
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (position == current ||
                          position == (current ?? -1) + 1)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
                          child: Text(
                            position == current
                                ? 'Сейчас играет'
                                : 'Далее в очереди',
                            style: Theme.of(context).textTheme.titleSmall,
                          ),
                        ),
                      _QueueRow(
                        backend: widget.backend,
                        id: id,
                        position: position,
                        selected: position == current,
                        onJump: () => _edit(
                          revision,
                          api.QueueEdit.jump(index: position),
                        ),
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
                                if (position + 1 <
                                    (revision?.total.toInt() ?? 0))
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
                    ],
                  );
                },
              ),
            ),
        ],
      );
    },
  );
}

class _QueueRow extends StatefulWidget {
  const _QueueRow({
    required this.backend,
    required this.id,
    required this.position,
    required this.selected,
    required this.onJump,
    required this.trailing,
  });
  final BackendController backend;
  final String id;
  final int position;
  final bool selected;
  final VoidCallback onJump;
  final Widget trailing;
  @override
  State<_QueueRow> createState() => _QueueRowState();
}

class _QueueRowState extends State<_QueueRow> {
  late Future<content.TrackDetail?> _track;
  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(_QueueRow old) {
    super.didUpdateWidget(old);
    if (old.id != widget.id || old.backend != widget.backend) _load();
  }

  void _load() {
    _track = content.track(
      sessionId: widget.backend.sessionId,
      trackId: widget.id,
    );
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _track,
    builder: (context, snapshot) {
      final track = snapshot.data;
      return ListTile(
        selected: widget.selected,
        leading: MusicArtwork(
          sessionId: widget.backend.sessionId,
          trackId: track?.id,
          digest: track?.metadata.artworkDigest,
          size: 40,
        ),
        title: Text(
          track?.metadata.title ??
              (snapshot.hasError
                  ? 'Не удалось загрузить композицию'
                  : 'Композиция недоступна'),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        subtitle: Text(
          track?.metadata.artist ?? '',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        trailing: widget.trailing,
        onTap: widget.onJump,
      );
    },
  );
}
