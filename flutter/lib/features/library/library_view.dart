import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/bridge/generated/api/content.dart' as content;
import '../../core/bridge/generated/api/auth.dart' as auth;
import '../../core/bridge/generated/api/offline.dart' as offline;
import '../../core/bridge/generated/api/edits.dart' as edits;
import '../../core/bridge/generated/api.dart' as api;
import '../../core/notifications/user_error.dart';
import '../../core/routing/navigation.dart';
import '../../core/state/backend_controller.dart';
import '../../core/state/music_data_scope.dart';
import '../../core/state/paged_query.dart';
import '../../core/state/sync_capabilities.dart';
import '../../core/widgets/artwork.dart';
import '../../core/theme/kiyora_theme.dart';
import '../../core/widgets/kiyora_controls.dart';
import '../player/player.dart';
import '../stats/smart_playlists_page.dart';
import 'track_actions.dart';
import 'track_enrichment.dart';

enum LibraryFilter { tracks, playlists, albums, artists, downloaded }

String filterLabel(LibraryFilter filter) => switch (filter) {
  LibraryFilter.tracks => 'Композиции',
  LibraryFilter.playlists => 'Плейлисты',
  LibraryFilter.albums => 'Альбомы',
  LibraryFilter.artists => 'Исполнители',
  LibraryFilter.downloaded => 'Скачанные',
};

String _sortLabel(api.TrackSort sort) => switch (sort) {
  api.TrackSort.existing => 'По умолчанию',
  api.TrackSort.title => 'По названию',
  api.TrackSort.artist => 'По исполнителю',
  api.TrackSort.album => 'По альбому',
};

class LibraryView extends StatefulWidget {
  const LibraryView({
    super.key,
    required this.backend,
    required this.navigation,
    required this.location,
    this.initialFilter = LibraryFilter.tracks,
    this.search = '',
    this.mobile = false,
    this.compactSidebar = false,
    this.externalSearch = false,
    this.onFilterChanged,
    this.onLocalSearchChanged,
  });
  final BackendController backend;
  final MusicNavigation navigation;
  final MusicLocation location;
  final LibraryFilter initialFilter;
  final String search;
  final bool mobile, compactSidebar, externalSearch;
  final ValueChanged<LibraryFilter>? onFilterChanged;
  final ValueChanged<String>? onLocalSearchChanged;
  @override
  State<LibraryView> createState() => _LibraryViewState();
}

// A retry is a continuation of the original user action, not a new batch.
class _DownloadBatch {
  _DownloadBatch(this.backend, this.session, Iterable<String> ids)
    : remaining = ids.toSet();
  final BackendController backend;
  final api.Session session;
  final Set<String> remaining;
  // For full-collection jobs the Rust snapshot verifies the profile/vault
  // binding before every admitted chunk. A normal selected-row batch uses
  // the original session-only bridge operation instead.
  String? collectionProfileId;
  String? collectionVaultId;
  int? occurrenceCount;
  String? id;
  int accepted = 0;
  int rejected = 0;
  int terminal = 0;
  bool unsafeToRetry = false;
  auth.Operation? operation;
}

class _LibraryViewState extends State<LibraryView> {
  static const double _rowExtent = KiyoraMetrics.playlistRowHeight;
  late LibraryFilter _filter;
  api.TrackSort _sort = api.TrackSort.existing;
  late final PagedQuery<Object> _page;
  late final TextEditingController _search;
  final _mobileScroll = ScrollController(keepScrollOffset: false);
  PageStorageBucket? _storage;
  bool _restoreScroll = true;
  bool _restoredSort = false;
  int _requestVersion = 0;
  Timer? _debounce;
  String _query = '';
  BigInt? _total;
  edits.PlaylistPage? _playlistHeader;
  final _favoriteStates = <String, bool>{};
  final _favoritePending = <String, int>{};
  String? _favoriteQueryKey;
  int _favoriteFetchEpoch = 0;
  int _favoriteEditToken = 0;
  BackendController get b => widget.backend;
  void _openSmartPlaylists() {
    if (!b.hasLibrary || b.switchingProfile) return;
    Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => SmartPlaylistsPage(
          backend: b,
          storageDirectory: MusicDataScope.maybeOf(context)?.cacheDirectory,
        ),
      ),
    );
  }

  String? _lastSession;
  api.Session? _owner;
  bool _selecting = false;
  bool _bulkBusy = false;
  _DownloadBatch? _downloadBatch;
  String? _downloadNotice;
  String? _bulkNotice;
  String? _selectionAnchor;
  int _selectionEpoch = 0;
  final _selected = <String, (int, String)>{};
  static const _selectionLimit = 640;
  bool get _detail => {
    Destination.playlist,
    Destination.album,
    Destination.artist,
    Destination.favorites,
  }.contains(widget.location.destination);
  @override
  void initState() {
    super.initState();
    _filter = widget.initialFilter;
    _query = widget.search;
    _search = TextEditingController(text: _query);
    _page = PagedQuery(_fetch);
    _page.addListener(_refreshVisibleFavorites);
    _mobileScroll.addListener(_prefetchOnScroll);
    _lastSession = b.session?.sessionId;
    _owner = b.session;
    b.addListener(_observeProfile);
    b.libraryRevision.addListener(_refresh);
    b.favoriteRevision.addListener(_refreshFavoriteCollection);
  }

  void _observeProfile() {
    if (_owner != b.session) {
      _refresh(preserveItems: false);
    } else if (b.switchingProfile &&
        (_selecting || _downloadBatch != null || _downloadNotice != null)) {
      setState(() {
        _invalidateDownloadBatch();
        _clearSelection();
      });
    }
  }

  void _clearSelection() {
    _selectionEpoch++;
    _selecting = false;
    _selected.clear();
    _selectionAnchor = null;
    _bulkNotice = null;
  }

  String? _rowIdentity(Object item) => switch (item) {
    edits.PlaylistEntry entry => 'entry:${entry.entryId}',
    api.Track track => 'track:${track.id}',
    _ => null,
  };

  String _trackId(Object item) =>
      item is edits.PlaylistEntry ? item.track.id : (item as api.Track).id;

  bool get _selectionAvailable =>
      (_detail || _trackFilter) &&
      _owner != null &&
      b.session == _owner &&
      !b.switchingProfile &&
      !_page.loading &&
      _page.error == null &&
      !_bulkBusy &&
      (_detail || _search.text == _query);

  void _selectRow(int index, {bool range = false}) {
    if (!_selectionAvailable || index >= _page.items.length) return;
    final id = _rowIdentity(_page.items[index]);
    if (id == null) return;
    setState(() {
      _selecting = true;
      _bulkNotice = null;
      final anchor = range && _selectionAnchor != null
          ? _page.items.indexWhere(
              (item) => _rowIdentity(item) == _selectionAnchor,
            )
          : -1;
      if (range && anchor < 0 && _selectionAnchor != null) {
        _bulkNotice = 'Начало диапазона вне загруженного списка. Изменён выбор только этой строки.';
      }
      if (anchor >= 0) {
        final start = anchor < index ? anchor : index;
        final end = anchor > index ? anchor : index;
        final additions = <String, (int, String)>{};
        for (var i = start; i <= end; i++) {
          final item = _page.items[i];
          final key = _rowIdentity(item);
          if (key != null)
            additions[key] = (_page.firstOffset + i, _trackId(item));
        }
        if ({..._selected.keys, ...additions.keys}.length <= _selectionLimit) {
          _selected.addAll(additions);
        } else {
          _bulkNotice =
              'Можно выбрать не более $_selectionLimit композиций за раз.';
        }
      } else {
        if (_selected.containsKey(id)) {
          _selected.remove(id);
        } else if (_selected.length < _selectionLimit) {
          _selected[id] = (
            _page.firstOffset + index,
            _trackId(_page.items[index]),
          );
        } else {
          _bulkNotice =
              'Можно выбрать не более $_selectionLimit композиций за раз.';
        }
        _selectionAnchor = id;
      }
    });
  }

  void _selectLoaded() {
    if (!_selectionAvailable) return;
    final additions = <String, (int, String)>{};
    for (var i = 0; i < _page.items.length; i++) {
      final item = _page.items[i];
      final key = _rowIdentity(item);
      if (key != null) additions[key] = (_page.firstOffset + i, _trackId(item));
    }
    setState(() {
      if ({..._selected.keys, ...additions.keys}.length > _selectionLimit) {
        _bulkNotice =
            'Можно выбрать не более $_selectionLimit композиций за раз.';
      } else {
        _selected.addAll(additions);
        _bulkNotice = null;
      }
    });
  }

  Future<void> _appendSelection({required bool next}) async {
    final session = _owner;
    if (session == null ||
        !_selectionAvailable ||
        _selected.isEmpty ||
        b.queue.value == null)
      return;
    final epoch = _selectionEpoch;
    final revision = _requestVersion;
    final entries = _selected.values.toList()
      ..sort((a, b) => a.$1.compareTo(b.$1));
    bool current() =>
        mounted &&
        _selectionEpoch == epoch &&
        _requestVersion == revision &&
        _owner == session &&
        (_detail || _search.text == _query);
    setState(() {
      _bulkBusy = true;
      _bulkNotice = null;
    });
    try {
      final applied = await appendSelectedTracks(
        b,
        session,
        entries.map((e) => e.$2).toList(),
        next: next,
        isCurrent: current,
      );
      if (current()) {
        setState(() {
          if (applied) {
            _clearSelection();
          } else {
            // No automatic retry after an ambiguous result. Keep the user
            // from accidentally duplicating an already appended selection.
            _clearSelection();
            _bulkNotice =
                'Добавление не подтверждено. Проверьте очередь перед повтором.';
          }
        });
      }
    } catch (_) {
      if (current()) {
        setState(() {
          // A timed-out bridge call might already have changed the queue.
          // Reconciliation is handled by appendSelectedTracks; clear the
          // selection so pressing again cannot accidentally append twice.
          _clearSelection();
          _bulkNotice =
              'Добавление не подтверждено. Проверьте очередь перед повтором.';
        });
      }
    } finally {
      if (mounted) setState(() => _bulkBusy = false);
    }
  }

  void _invalidateDownloadBatch() {
    final batch = _downloadBatch;
    _downloadBatch = null;
    _downloadNotice = null;
    final operation = batch?.operation;
    if (operation != null) {
      unawaited(operation.cancel().catchError((Object _) {}));
    }
  }

  bool _batchCurrent(_DownloadBatch batch) =>
      mounted &&
      identical(_downloadBatch, batch) &&
      identical(b, batch.backend) &&
      b.session == batch.session &&
      !b.switchingProfile;

  Future<void> _downloadSelection() async {
    final session = _owner;
    if (session == null ||
        !_selectionAvailable ||
        _selected.isEmpty ||
        !b.hasLibrary ||
        _downloadBatch != null)
      return;
    final sorted = _selected.values.toList()
      ..sort((a, b) => a.$1.compareTo(b.$1));
    final batch = _DownloadBatch(b, session, sorted.map((e) => e.$2));
    setState(() {
      _clearSelection();
      _downloadBatch = batch;
    });
    await _submitDownloadBatch(batch);
  }

  offline.DownloadCollection? _collectionDownloadSource() {
    final location = widget.location;
    return switch (location.destination) {
      Destination.playlist =>
        location.id == null
            ? null
            : offline.DownloadCollection.playlist(playlistId: location.id!),
      Destination.album =>
        location.title == null || location.artist == null
            ? null
            : offline.DownloadCollection.catalog(
                album: location.title!,
                artist: location.artist!,
              ),
      Destination.artist =>
        location.artist == null
            ? null
            : offline.DownloadCollection.catalog(artist: location.artist!),
      Destination.favorites => const offline.DownloadCollection.favorites(
        setName: 'liked',
      ),
      // "Скачанные" has a different membership. The bridge cannot yet
      // enumerate its complete verified cache-key snapshot; never offer a
      // button here that would accidentally download the whole library.
      _ =>
        _filter == LibraryFilter.tracks
            ? offline.DownloadCollection.library_(
                query: _query.trim().isEmpty ? null : _query,
                sort: _sort,
              )
            : null,
    };
  }

  bool get _collectionDownloadAvailable =>
      _collectionDownloadSource() != null &&
      _selectionAvailable &&
      _downloadBatch == null &&
      b.hasLibrary &&
      _page.items.isNotEmpty;

  Future<void> _downloadCollection() async {
    final session = _owner;
    final collection = _collectionDownloadSource();
    if (session == null ||
        collection == null ||
        !_collectionDownloadAvailable) {
      return;
    }
    final batch = _DownloadBatch(b, session, []);
    final version = _requestVersion;
    setState(() {
      // Whole-collection and selected-row downloads are distinct workflows.
      // Discard the old row selection so it cannot accidentally be submitted
      // a second time while the full collection is queued.
      _clearSelection();
      _downloadBatch = batch;
      _downloadNotice = null;
      _bulkBusy = true;
    });
    String? failure;
    try {
      final operation = await auth.Operation.newInstance();
      batch.operation = operation;
      try {
        if (!_batchCurrent(batch)) return;
        if (version != _requestVersion) {
          failure = 'Коллекция изменилась. Повторите выбор.';
          return;
        }
        final selection = await offline.downloadCollectionSelection(
          sessionId: session.sessionId,
          collection: collection,
          operation: operation,
        );
        if (!_batchCurrent(batch)) return;
        if (version != _requestVersion) {
          failure = 'Коллекция изменилась. Повторите выбор.';
          return;
        }
        if (selection.sessionId != session.sessionId ||
            selection.profileId != session.profileId ||
            selection.vaultId != session.vaultId ||
            selection.occurrenceCount < selection.trackIds.length) {
          throw StateError('Stale collection snapshot');
        }
        batch
          ..collectionProfileId = selection.profileId
          ..collectionVaultId = selection.vaultId
          ..occurrenceCount = selection.occurrenceCount;
        batch.remaining.addAll(selection.trackIds);
      } finally {
        batch.operation = null;
        await operation.cancel();
      }
    } catch (error) {
      failure =
          'Не удалось получить полную коллекцию: '
          '${userErrorMessage(error)}.';
    } finally {
      if (mounted && _batchCurrent(batch)) {
        setState(() {
          _bulkBusy = false;
          if (failure != null || batch.remaining.isEmpty) {
            _downloadNotice = failure ?? 'В этой коллекции нет композиций.';
            _downloadBatch = null;
          }
        });
      }
    }
    if (_batchCurrent(batch) && batch.remaining.isNotEmpty) {
      await _submitDownloadBatch(batch);
    }
  }

  static bool _retryableAdmission(String? code) => !const {
    'MissingTrack',
    'NoSource',
    'AmbiguousSource',
    'PreferredSourceMissing',
    'EmptySource',
    'InvalidInput',
    'Conflict',
    'Integrity',
    'MediaSourceMissing',
    'MediaUnavailable',
    'NoProfile',
    'NoVault',
  }.contains(code);

  Future<void> _submitDownloadBatch(_DownloadBatch batch) async {
    if (!_batchCurrent(batch) || _bulkBusy || batch.remaining.isEmpty) return;
    setState(() {
      _bulkBusy = true;
      _downloadNotice = null;
    });
    String? reason;
    try {
      // Retain the ID across ambiguous responses and backpressure, even if a
      // projection refresh clears selection. Accepted rows are never retried.
      batch.id ??= await api.newOperationId();
      if (!_batchCurrent(batch)) return;
      final operation = await auth.Operation.newInstance();
      batch.operation = operation;
      try {
        if (!_batchCurrent(batch)) return;
        final snapshot = batch.remaining.toList(growable: false);
        for (var offset = 0; offset < snapshot.length; offset += 64) {
          if (!_batchCurrent(batch)) return;
          final slice = snapshot.skip(offset).take(64).toList();
          final result =
              batch.collectionProfileId != null &&
                  batch.collectionVaultId != null
              ? await offline.downloadCollectionBatch(
                  sessionId: batch.session.sessionId,
                  profileId: batch.collectionProfileId!,
                  vaultId: batch.collectionVaultId!,
                  batchId: batch.id!,
                  trackIds: slice,
                  operation: operation,
                )
              : await offline.downloadMany(
                  sessionId: batch.session.sessionId,
                  batchId: batch.id!,
                  trackIds: slice,
                  operation: operation,
                );
          if (!_batchCurrent(batch)) return;
          // Validate a reply before consuming any of its rows. Cancellation
          // can return a prefix; unreported rows remain pending, not accepted.
          final requested = slice.toSet();
          final seen = <String>{};
          if (result.rows.any(
                (row) =>
                    !requested.contains(row.trackId) ||
                    !seen.add(row.trackId) ||
                    (row.download == null) == (row.errorCode == null) ||
                    (row.download != null &&
                        row.download!.trackId != row.trackId),
              ) ||
              result.accepted !=
                  result.rows.where((row) => row.download != null).length) {
            throw StateError('Invalid batch admission response');
          }
          for (final row in result.rows) {
            final download = row.download;
            if (download != null) {
              batch.remaining.remove(row.trackId);
              if (const {
                offline.Availability.cancelled,
                offline.Availability.failedPermanent,
                offline.Availability.failedRetryable,
              }.contains(download.state)) {
                batch.terminal++;
              } else {
                batch.accepted++;
              }
            } else if (row.errorCode == 'ProfileChanged') {
              // The backend cannot attribute a response to the original
              // binding after a profile/vault transition. Its admission may
              // already be durable, so retain the ambiguous row without
              // allowing an accidental retry under a different binding.
              batch.unsafeToRetry = true;
              reason =
                  'Профиль или хранилище изменились. '
                  'Проверьте список Загрузки перед новой операцией.';
            } else if (!_retryableAdmission(row.errorCode)) {
              batch.remaining.remove(row.trackId);
              batch.rejected++;
            } else {
              reason = row.errorCode == 'Backpressure'
                  ? 'Очередь заполнена.'
                  : reason ?? 'Часть загрузок не подтверждена.';
            }
          }
          if (seen.length != slice.length)
            reason ??= 'Ответ получен не для всех композиций.';
          // Stop on any retryable outcome; don't keep hammering a full queue.
          if (reason != null) break;
        }
      } finally {
        batch.operation = null;
        await operation.cancel();
      }
    } catch (error) {
      if (batch.collectionProfileId != null &&
          error is api.BridgeError &&
          const {'Conflict', 'NoProfile', 'NoVault'}.contains(error.code)) {
        batch.unsafeToRetry = true;
      }
      reason = 'Не удалось подтвердить загрузки: ${userErrorMessage(error)}.';
    } finally {
      if (mounted) {
        setState(() {
          _bulkBusy = false;
          if (_batchCurrent(batch)) {
            final remaining = batch.remaining.length;
            final membership = batch.occurrenceCount == null
                ? ''
                : 'Полная коллекция: ${batch.occurrenceCount} позиций. ';
            _downloadNotice =
                '$membership'
                'Принято: ${batch.accepted}. Не добавлено: ${batch.rejected}. '
                'Завершённые с ошибкой или отменённые: ${batch.terminal}. '
                'Ожидают подтверждения: $remaining. ${reason ?? ''} '
                'Прогресс — в Загрузках.';
            if (remaining == 0) _downloadBatch = null;
          }
        });
      }
    }
  }

  Widget _downloadBatchBar() {
    final batch = _downloadBatch;
    return Padding(
      padding: const EdgeInsets.all(8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_bulkBusy && batch != null) const LinearProgressIndicator(),
          if (_downloadNotice != null) Text(_downloadNotice!),
          if (batch != null && !_bulkBusy)
            Wrap(
              children: [
                if (!batch.unsafeToRetry)
                  TextButton(
                    onPressed: _batchCurrent(batch)
                        ? () => _submitDownloadBatch(batch)
                        : null,
                    child: const Text('Повторить оставшиеся загрузки'),
                  ),
                TextButton(
                  onPressed: () => setState(() {
                    _invalidateDownloadBatch();
                    _downloadNotice =
                        'Повтор остановлен. Уже принятые загрузки не отменены.';
                  }),
                  child: const Text('Не повторять'),
                ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _selectionBar() => Material(
    color: Theme.of(context).colorScheme.surfaceContainerHighest,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              IconButton(
                tooltip: 'Закрыть выбор',
                onPressed: _bulkBusy ? null : () => setState(_clearSelection),
                icon: const Icon(Icons.close),
              ),
              Text('Выбрано: ${_selected.length}'),
              TextButton(
                onPressed: _selectionAvailable ? _selectLoaded : null,
                child: const Text('Выбрать загруженные строки'),
              ),
              ValueListenableBuilder(
                valueListenable: b.queue,
                builder: (context, queue, _) => Wrap(
                  spacing: 4,
                  children: [
                    IconButton(
                      tooltip: 'Выбранные в очередь',
                      onPressed:
                          _selectionAvailable &&
                              _selected.isNotEmpty &&
                              queue != null
                          ? () => _appendSelection(next: false)
                          : null,
                      icon: const Icon(Icons.queue_music),
                    ),
                    IconButton(
                      tooltip: 'Выбранные следующими',
                      onPressed:
                          _selectionAvailable &&
                              _selected.isNotEmpty &&
                              queue != null
                          ? () => _appendSelection(next: true)
                          : null,
                      icon: const Icon(Icons.playlist_play),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: 'Скачать выбранные',
                onPressed:
                    _selectionAvailable &&
                        _selected.isNotEmpty &&
                        b.hasLibrary &&
                        _downloadBatch == null &&
                        !b.switchingProfile
                    ? _downloadSelection
                    : null,
                icon: const Icon(Icons.download_for_offline_outlined),
              ),
            ],
          ),
          if (_bulkBusy) const LinearProgressIndicator(),
          if (_bulkNotice != null) Text(_bulkNotice!),
        ],
      ),
    ),
  );

  void _prefetchOnScroll() {
    if (!_mobileScroll.hasClients || _page.loading || _page.error != null) {
      return;
    }
    final position = _mobileScroll.position;
    if (_page.firstOffset > 0 &&
        position.pixels <= (_page.firstOffset + 6) * _rowExtent) {
      _page.previous();
    } else if (_page.hasMore && position.extentAfter < 900) {
      _page.next();
    }
  }

  @override
  void didUpdateWidget(LibraryView old) {
    super.didUpdateWidget(old);
    if (old.backend != b) {
      _invalidateDownloadBatch();
      old.backend.removeListener(_observeProfile);
      old.backend.libraryRevision.removeListener(_refresh);
      old.backend.favoriteRevision.removeListener(_refreshFavoriteCollection);
      b.addListener(_observeProfile);
      b.libraryRevision.addListener(_refresh);
      b.favoriteRevision.addListener(_refreshFavoriteCollection);
      _resetResults();
    } else if ((
          old.location.destination,
          old.location.id,
          old.location.title,
          old.location.artist,
        ) !=
        (
          widget.location.destination,
          widget.location.id,
          widget.location.title,
          widget.location.artist,
        )) {
      _resetResults();
    }
    if ((!widget.mobile || widget.externalSearch) &&
        old.search != widget.search &&
        _query != widget.search) {
      _debounce?.cancel();
      _query = widget.search;
      _search.text = _query;
      _resetResults();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _storage = PageStorage.maybeOf(context);
    if (!_restoredSort) {
      _restoredSort = true;
      final sort = _storage?.readState(context, identifier: _sortId);
      if (sort is api.TrackSort) _sort = sort;
      _refresh();
    }
  }

  Object get _sortId =>
      (b.sessionId, widget.location.destination, 'track-sort');

  bool get _trackFilter =>
      _filter == LibraryFilter.tracks || _filter == LibraryFilter.downloaded;

  Object get _scrollId => (
    widget.location.destination,
    widget.location.id,
    widget.location.title,
    widget.location.artist,
    _filter,
    _sort,
    _query,
  );

  void _restoreMobileScroll() {
    if (!widget.mobile || !_restoreScroll || _page.loading) return;
    _restoreScroll = false;
    final id = _scrollId;
    final offset = _storage?.readState(context, identifier: id);
    if (offset is! double || offset == 0) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _scrollId != id || !_mobileScroll.hasClients) return;
      _mobileScroll.jumpTo(
        offset.clamp(0.0, _mobileScroll.position.maxScrollExtent),
      );
    });
  }

  void _resetResults() {
    _restoreScroll = false;
    // A global query can arrive in didUpdateWidget. Scrolling there would
    // notify the AppBar while it is building.
    final id = _scrollId;
    if (widget.mobile) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _scrollId == id && _mobileScroll.hasClients) {
          _mobileScroll.jumpTo(0);
        }
      });
    }
    _refresh(preserveItems: false);
  }

  @override
  void dispose() {
    _invalidateDownloadBatch();
    _debounce?.cancel();
    _mobileScroll.removeListener(_prefetchOnScroll);
    _mobileScroll.dispose();
    b.libraryRevision.removeListener(_refresh);
    b.favoriteRevision.removeListener(_refreshFavoriteCollection);
    b.removeListener(_observeProfile);
    _page.removeListener(_refreshVisibleFavorites);
    _page.dispose();
    _search.dispose();
    super.dispose();
  }

  Future<void> _refresh({bool preserveItems = true}) {
    _clearSelection();
    _requestVersion++;
    _favoriteFetchEpoch++;
    _favoriteQueryKey = null;
    _total = null;
    final session = b.session?.sessionId;
    final sameSession = session != null && b.session == _owner;
    _lastSession = session;
    _owner = b.session;
    if (!sameSession) {
      _invalidateDownloadBatch();
      _favoriteStates.clear();
      _favoritePending.clear();
    }
    if (!sameSession || !preserveItems) _playlistHeader = null;
    return _page.reset(preserveItems: preserveItems && sameSession);
  }

  void _refreshFavoriteCollection() {
    if (widget.location.destination == Destination.favorites) _refresh();
    _favoriteQueryKey = null;
    _refreshVisibleFavorites();
  }

  /// Fetch one indexed membership batch per visible window (at most 640
  /// tracks), rather than issuing a native call from each TrackRow build.
  void _refreshVisibleFavorites() {
    final session = _lastSession;
    if (!mounted ||
        session == null ||
        session != b.session?.sessionId ||
        b.switchingProfile ||
        !b.hasLibrary ||
        _page.loading ||
        _page.error != null ||
        _page.items.isEmpty) {
      return;
    }
    final ids = _page.items
        .map(
          (item) => switch (item) {
            api.Track track => track.id,
            edits.PlaylistEntry entry => entry.track.id,
            _ => null,
          },
        )
        .whereType<String>()
        .toSet()
        .toList();
    if (ids.isEmpty) return;
    final key =
        '$session:$_requestVersion:${_page.firstOffset}:'
        '${ids.join('|')}:${b.favoriteRevision.value}:${b.libraryRevision.value}';
    if (_favoriteQueryKey == key) return;
    _favoriteQueryKey = key;
    final epoch = ++_favoriteFetchEpoch;
    if (widget.location.destination == Destination.favorites) {
      setState(() {
        _favoriteStates.removeWhere((id, _) => !ids.contains(id));
        for (final id in ids) {
          if (!_favoritePending.containsKey(id)) _favoriteStates[id] = true;
        }
      });
      return;
    }
    final chunks = [
      for (var i = 0; i < ids.length; i += 500)
        ids.sublist(i, i + 500 < ids.length ? i + 500 : ids.length),
    ];
    unawaited(
      Future.wait([
            for (final chunk in chunks)
              edits.favoriteMembership(
                sessionId: session,
                setName: 'liked',
                trackIds: chunk,
              ),
          ])
          .then((parts) {
            final values = parts.expand((part) => part).toList();
            if (!mounted ||
                epoch != _favoriteFetchEpoch ||
                session != _lastSession ||
                session != b.session?.sessionId ||
                values.length != ids.length)
              return;
            setState(() {
              final visible = ids.toSet();
              _favoriteStates.removeWhere(
                (id, _) =>
                    !visible.contains(id) && !_favoritePending.containsKey(id),
              );
              for (var i = 0; i < ids.length; i++) {
                if (!_favoritePending.containsKey(ids[i])) {
                  _favoriteStates[ids[i]] = values[i];
                }
              }
            });
          })
          .catchError((Object _) {
            if (mounted && epoch == _favoriteFetchEpoch)
              _favoriteQueryKey = null;
          }),
    );
  }

  void _toggleFavorite(String id) {
    final old = _favoriteStates[id];
    final session = _lastSession;
    if (old == null ||
        _favoritePending.containsKey(id) ||
        session == null ||
        session != b.session?.sessionId ||
        !canEditLocalFavorite(b))
      return;
    final token = ++_favoriteEditToken;
    _favoritePending[id] = token;
    setState(() => _favoriteStates[id] = !old);
    unawaited(() async {
      bool? resolved;
      try {
        await setTrackFavorite(b, id, !old);
        resolved = await b.isFavorite(id);
      } catch (_) {
        // A failed write is reloaded from the native local projection.
      } finally {
        if (mounted &&
            session == _lastSession &&
            session == b.session?.sessionId &&
            _favoritePending[id] == token) {
          _favoriteFetchEpoch++;
          _favoriteQueryKey = null;
          setState(() {
            _favoritePending.remove(id);
            if (resolved == null) {
              _favoriteStates.remove(id);
            } else {
              _favoriteStates[id] = resolved;
            }
          });
          _refreshVisibleFavorites();
        }
      }
    }());
  }

  Future<List<Object>> _fetch(int offset, int limit) async {
    final location = widget.location;
    final version = _requestVersion;
    final session = b.sessionId;
    switch (location.destination) {
      case Destination.playlist:
        final page = await edits.playlist(
          sessionId: session,
          playlistId: location.id!,
          query: _query,
          offset: offset,
          limit: limit,
        );
        if (mounted &&
            version == _requestVersion &&
            b.session?.sessionId == session &&
            widget.location == location) {
          _total = page?.total;
          _playlistHeader = page;
        }
        return page?.items ?? [];
      case Destination.album:
      case Destination.artist:
        return content.catalogTracks(
          sessionId: b.sessionId,
          album: location.destination == Destination.album
              ? location.title
              : null,
          artist: location.artist!,
          offset: offset,
          limit: limit,
        );
      case Destination.favorites:
        final page = await edits.favorites(
          sessionId: b.sessionId,
          setName: 'liked',
          offset: offset,
          limit: limit,
        );
        if (mounted && version == _requestVersion) _total = page.total;
        return page.tracks;
      default:
        return switch (_filter) {
          LibraryFilter.tracks || LibraryFilter.downloaded =>
            _filter == LibraryFilter.tracks && _sort == api.TrackSort.existing
                ? api.library_(
                    sessionId: b.sessionId,
                    query: _query,
                    offset: offset,
                    limit: limit,
                  )
                : api.libraryFiltered(
                    sessionId: b.sessionId,
                    query: _query,
                    downloadedOnly: _filter == LibraryFilter.downloaded,
                    sort: _sort,
                    offset: offset,
                    limit: limit,
                  ),
          LibraryFilter.playlists => content.playlists(
            sessionId: b.sessionId,
            query: _query,
            offset: offset,
            limit: limit,
          ),
          LibraryFilter.albums => content.albums(
            sessionId: b.sessionId,
            query: _query,
            offset: offset,
            limit: limit,
          ),
          LibraryFilter.artists => content.artists(
            sessionId: b.sessionId,
            query: _query,
            offset: offset,
            limit: limit,
          ),
        };
    }
  }

  String get _title => switch (widget.location.destination) {
    Destination.search => 'Поиск',
    Destination.playlist ||
    Destination.album ||
    Destination.artist => widget.location.title ?? 'Медиатека',
    Destination.favorites => 'Любимые композиции',
    _ => 'Моя медиатека',
  };

  Widget _filterChip(LibraryFilter filter) => KiyoraFilterChip(
    label: filterLabel(filter),
    selected: _filter == filter,
    onTap: () {
      if (_filter == filter) return;
      setState(() => _filter = filter);
      widget.onFilterChanged?.call(filter);
      if (widget.mobile && !widget.externalSearch) {
        _debounce?.cancel();
        _query = _search.text;
      }
      _resetResults();
    },
  );

  Widget _sortMenu() => PopupMenuButton<api.TrackSort>(
    tooltip: 'Сортировка',
    initialValue: _sort,
    onSelected: (sort) {
      if (sort == _sort) return;
      setState(() => _sort = sort);
      _storage?.writeState(context, sort, identifier: _sortId);
      if (widget.mobile && !widget.externalSearch) {
        _debounce?.cancel();
        _query = _search.text;
      }
      _resetResults();
    },
    itemBuilder: (_) => [
      for (final sort in api.TrackSort.values)
        CheckedPopupMenuItem(
          value: sort,
          checked: sort == _sort,
          child: Text(_sortLabel(sort)),
        ),
    ],
    icon: Icon(
      Icons.sort,
      color: _sort == api.TrackSort.existing
          ? null
          : Theme.of(context).colorScheme.primary,
    ),
  );

  Widget _emptyState(BuildContext context) {
    final nav = widget.navigation;
    final destination = widget.location.destination;
    var title = 'Здесь появится ваша музыка';
    var description = 'Импортируйте музыку или синхронизируйте библиотеку.';
    var actionLabel = 'Добавить музыку';
    VoidCallback? action = () =>
        nav.go(const MusicLocation(Destination.imports));
    if (_query.isNotEmpty) {
      title = 'Ничего не найдено';
      description = 'Попробуйте другое название или исполнителя.';
      action = null;
    } else if (!_detail && _filter == LibraryFilter.downloaded) {
      title = 'Нет скачанных композиций';
      description = 'Скачайте музыку через меню композиции. Здесь появятся файлы, доступные офлайн.';
      actionLabel = 'Все композиции';
      action = () {
        setState(() => _filter = LibraryFilter.tracks);
        widget.onFilterChanged?.call(_filter);
        _resetResults();
      };
    } else if (destination == Destination.search) {
      title = 'Найдите свою музыку';
      description = 'Введите название композиции, альбома или исполнителя.';
      action = null;
    } else if (destination == Destination.favorites) {
      title = 'Пока нет любимых композиций';
      description =
          'Добавляйте понравившиеся треки, чтобы быстро найти их здесь.';
      actionLabel = 'Открыть медиатеку';
      action = () => nav.go(const MusicLocation(Destination.library));
    } else if (destination == Destination.playlist) {
      title = 'Плейлист пока пуст';
      description = 'Добавьте композиции из своей медиатеки через меню трека.';
      actionLabel = 'Открыть медиатеку';
      action = () => nav.go(const MusicLocation(Destination.library));
    } else if (destination == Destination.library &&
        _filter == LibraryFilter.playlists) {
      title = 'Создайте первый плейлист';
      description = 'Соберите любимую музыку в собственную подборку.';
      actionLabel = 'Создать плейлист';
      action = () => createPlaylist(context, b, nav);
    }
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              destination == Destination.favorites
                  ? Icons.favorite_outline
                  : destination == Destination.search
                  ? Icons.search
                  : Icons.library_music_outlined,
              size: 48,
            ),
            const SizedBox(height: 16),
            Text(
              title,
              style: Theme.of(context).textTheme.titleLarge,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            Text(description, textAlign: TextAlign.center),
            if (action != null)
              TextButton(onPressed: action, child: Text(actionLabel)),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _page,
    builder: (context, _) {
      _restoreMobileScroll();
      final scroll = CustomScrollView(
        key: PageStorageKey(
          '${widget.location.destination}:${widget.location.id}:${widget.location.title}:${widget.location.artist}:$_filter',
        ),
        controller: _mobileScroll,
        physics: widget.mobile ? const AlwaysScrollableScrollPhysics() : null,
        keyboardDismissBehavior: widget.mobile
            ? ScrollViewKeyboardDismissBehavior.onDrag
            : ScrollViewKeyboardDismissBehavior.manual,
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: widget.mobile
                  ? const EdgeInsets.fromLTRB(16, 12, 16, 12)
                  : const EdgeInsets.fromLTRB(24, 24, 24, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (_detail)
                    _detailHeader(context)
                  else if (!widget.mobile && !widget.compactSidebar)
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            _title,
                            style: Theme.of(context).textTheme.headlineMedium
                                ?.copyWith(fontWeight: FontWeight.w800),
                          ),
                        ),
                        IconButton(
                          tooltip: 'Создать плейлист',
                          onPressed: () =>
                              createPlaylist(context, b, widget.navigation),
                          icon: const Icon(Icons.add),
                        ),
                        IconButton(
                          tooltip: 'Умные плейлисты',
                          onPressed: b.hasLibrary && !b.switchingProfile
                              ? _openSmartPlaylists
                              : null,
                          icon: const Icon(Icons.auto_awesome_outlined),
                        ),
                        IconButton(
                          tooltip: 'Импорт музыки',
                          onPressed: () => widget.navigation.go(
                            const MusicLocation(Destination.imports),
                          ),
                          icon: const Icon(Icons.file_upload_outlined),
                        ),
                      ],
                    ),
                  if (widget.mobile &&
                      widget.location.destination == Destination.library) ...[
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          ActionChip(
                            avatar: const Icon(
                              Icons.favorite_outline,
                              size: 20,
                            ),
                            label: const Text('Любимое'),
                            onPressed: () => widget.navigation.go(
                              const MusicLocation(Destination.favorites),
                            ),
                          ),
                          const SizedBox(width: KiyoraMetrics.space8),
                          ActionChip(
                            avatar: const Icon(Icons.add, size: 20),
                            label: const Text('Плейлист'),
                            onPressed: () =>
                                createPlaylist(context, b, widget.navigation),
                          ),
                          const SizedBox(width: KiyoraMetrics.space8),
                          ActionChip(
                            avatar: const Icon(
                              Icons.auto_awesome_outlined,
                              size: 20,
                            ),
                            label: const Text('Умные'),
                            onPressed: b.hasLibrary && !b.switchingProfile
                                ? _openSmartPlaylists
                                : null,
                          ),
                          const SizedBox(width: KiyoraMetrics.space8),
                          ActionChip(
                            avatar: const Icon(
                              Icons.file_upload_outlined,
                              size: 20,
                            ),
                            label: const Text('Импорт'),
                            onPressed: () => widget.navigation.go(
                              const MusicLocation(Destination.imports),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 8),
                  ],
                  if (!widget.mobile || _detail) const SizedBox(height: 16),
                  if (!_detail &&
                      !widget.externalSearch &&
                      (MediaQuery.sizeOf(context).width < 900 ||
                          widget.mobile ||
                          widget.location.destination != Destination.search))
                    ValueListenableBuilder(
                      valueListenable: _search,
                      builder: (context, value, _) => TextField(
                        controller: _search,
                        textInputAction: TextInputAction.search,
                        decoration: InputDecoration(
                          prefixIcon: const Icon(Icons.search),
                          hintText: widget.mobile
                              ? 'Поиск в медиатеке'
                              : 'Что хотите послушать?',
                          suffixIcon: widget.mobile && value.text.isNotEmpty
                              ? IconButton(
                                  tooltip: 'Очистить поиск в медиатеке',
                                  onPressed: () {
                                    _debounce?.cancel();
                                    _search.clear();
                                    _query = '';
                                    widget.onLocalSearchChanged?.call('');
                                    _resetResults();
                                  },
                                  icon: const Icon(Icons.close),
                                )
                              : null,
                        ),
                        onChanged: (value) {
                          widget.onLocalSearchChanged?.call(value);
                          _debounce?.cancel();
                          _debounce = Timer(
                            const Duration(milliseconds: 220),
                            () {
                              _query = value;
                              _resetResults();
                            },
                          );
                        },
                        onSubmitted: (value) {
                          _debounce?.cancel();
                          _query = value;
                          _resetResults();
                          if (widget.mobile) FocusScope.of(context).unfocus();
                        },
                      ),
                    ),
                  if (!_detail) ...[
                    SizedBox(height: widget.externalSearch ? 0 : 16),
                    // Filters always occupy one row. Wrapping them into two
                    // or three lines made the track list jump on mobile each
                    // time the sort menu appeared or a filter changed.
                    SingleChildScrollView(
                      key: const PageStorageKey('library-filters'),
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          for (final filter in LibraryFilter.values)
                            Padding(
                              padding: const EdgeInsets.only(right: 8),
                              child: _filterChip(filter),
                            ),
                          if (_trackFilter) _sortMenu(),
                        ],
                      ),
                    ),
                  ],
                  if ((_detail || _trackFilter) && _page.items.isNotEmpty)
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          TextButton.icon(
                            onPressed: _selectionAvailable && !_selecting
                                ? () => setState(() {
                                    _selecting = true;
                                    _bulkNotice = null;
                                  })
                                : null,
                            icon: const Icon(Icons.checklist),
                            label: const Text('Выбрать композиции'),
                          ),
                          if (_collectionDownloadSource() != null)
                            const SizedBox(width: KiyoraMetrics.space8),
                          if (_collectionDownloadSource() != null)
                            TextButton.icon(
                              onPressed: _collectionDownloadAvailable
                                  ? _downloadCollection
                                  : null,
                              icon: const Icon(
                                Icons.download_for_offline_outlined,
                              ),
                              label: const Text('Скачать всю коллекцию'),
                            ),
                        ],
                      ),
                    ),
                  if (_page.loading)
                    const Padding(
                      padding: EdgeInsets.only(top: 16),
                      child: LinearProgressIndicator(),
                    ),
                  if (_page.error != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(userErrorMessage(_page.error)),
                          TextButton(
                            onPressed: _page.reset,
                            child: const Text('Повторить загрузку'),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ),
          if (_page.firstOffset > 0)
            SliverToBoxAdapter(
              child: SizedBox(height: _page.firstOffset * _rowExtent),
            ),
          if (_page.items.isEmpty && !_page.loading && _page.error == null)
            SliverFillRemaining(
              hasScrollBody: false,
              child: _emptyState(context),
            ),
          SliverFixedExtentList.builder(
            itemExtent: _rowExtent,
            itemCount: _page.items.length,
            itemBuilder: (context, index) => _row(_page.items[index], index),
          ),
          if (_page.hasMore && _page.items.isNotEmpty)
            const SliverToBoxAdapter(child: SizedBox(height: 32)),
          const SliverToBoxAdapter(child: SizedBox(height: 24)),
        ],
      );
      final body = widget.mobile
          ? NotificationListener<ScrollUpdateNotification>(
              onNotification: (notification) {
                if (notification.depth == 0 &&
                    !_restoreScroll &&
                    !_page.loading) {
                  _storage?.writeState(
                    context,
                    notification.metrics.pixels,
                    identifier: _scrollId,
                  );
                }
                return false;
              },
              child: RefreshIndicator(onRefresh: _refresh, child: scroll),
            )
          : scroll;
      return Column(
        children: [
          Expanded(child: body),
          if (_downloadBatch != null || _downloadNotice != null)
            _downloadBatchBar(),
          if (_selecting)
            _selectionBar()
          else if (_bulkNotice != null)
            Padding(
              padding: const EdgeInsets.all(8),
              child: Text(_bulkNotice!),
            ),
        ],
      );
    },
  );

  Widget _detailHeader(BuildContext context) {
    final first = _page.items.firstOrNull;
    final track = first is api.Track
        ? first
        : first is edits.PlaylistEntry
        ? first.track
        : null;
    final narrow =
        MediaQuery.sizeOf(context).width < (widget.mobile ? 800 : 700);
    final playlist =
        _lastSession == b.session?.sessionId &&
            _playlistHeader?.id == widget.location.id
        ? _playlistHeader
        : null;
    final title = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (widget.location.destination == Destination.playlist)
          Row(
            children: [
              Expanded(
                child: Text(
                  playlist?.title ?? _title,
                  style: Theme.of(context).textTheme.headlineLarge
                      ?.copyWith(fontWeight: FontWeight.w900),
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              _playlistMenuButton(
                widget.location.id!,
                playlist?.title ?? _title,
                revision: playlist?.revision,
                canClearArtwork: playlist?.artworkDigest != null,
              ),
            ],
          )
        else
          Text(
            _title,
            style: Theme.of(context).textTheme.headlineLarge
                ?.copyWith(fontWeight: FontWeight.w900),
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
          ),
        if (widget.location.artist != null) Text(widget.location.artist!),
        if (_total != null) Text('$_total композиций'),
        const SizedBox(height: 16),
        FilledButton.icon(
          onPressed: _page.items.isEmpty ? null : () => _play(),
          icon: const Icon(Icons.play_arrow),
          label: const Text('Слушать'),
        ),
      ],
    );
    final fallback = widget.location.destination == Destination.artist
        ? Container(
            width: narrow ? 156 : 190,
            height: narrow ? 156 : 190,
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surfaceContainerHighest,
              shape: BoxShape.circle,
            ),
            child: Icon(Icons.person_outline, size: narrow ? 74 : 88),
          )
        : MusicArtwork(
            sessionId: b.sessionId,
            trackId: track?.id,
            digest: track?.artworkDigest,
            size: narrow ? 156 : 190,
          );
    final art =
        playlist != null &&
            validPlaylistRevision(playlist.revision) &&
            playlist.artworkDigest != null
        ? _PlaylistCover(
            key: ValueKey((
              b.sessionId,
              playlist.id,
              playlist.revision,
              playlist.artworkDigest,
            )),
            sessionId: b.sessionId,
            playlistId: playlist.id,
            size: narrow ? 156 : 190,
            fallback: fallback,
          )
        : fallback;
    final header = narrow
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(child: art),
              const SizedBox(height: 24),
              title,
            ],
          )
        : Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              art,
              const SizedBox(width: 24),
              Expanded(child: title),
            ],
          );
    final preferences = MusicDataScope.maybeOf(context)?.preferences;
    if (widget.location.destination != Destination.artist ||
        track == null ||
        preferences == null ||
        (!preferences.artistPhotos && !preferences.extraInfo)) {
      return header;
    }
    // This indexed read is only admitted when an artist detail is open. It
    // reuses the track's normal details enrichment, never scanning artist rows.
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        header,
        _ArtistDetailsEnrichment(
          key: ValueKey((b.sessionId, track.id)),
          backend: b,
          sessionId: b.sessionId,
          trackId: track.id,
        ),
      ],
    );
  }

  void _play([int? index]) {
    final location = widget.location;
    final item = index == null ? null : _page.items[index];
    final selected = item is api.Track ? item.id : null;
    final query = _query;
    final sort = _sort;
    final downloadedOnly = _filter == LibraryFilter.downloaded;
    switch (location.destination) {
      case Destination.playlist:
        final position = item is edits.PlaylistEntry ? item.position : 0;
        b.playContext(
          (sessionId) => content.playPlaylist(
            sessionId: sessionId,
            playlistId: location.id!,
            position: position,
          ),
        );
      case Destination.album:
      case Destination.artist:
        b.playContext(
          (sessionId) => content.playCatalogContext(
            sessionId: sessionId,
            album: location.destination == Destination.album
                ? location.title
                : null,
            artist: location.artist!,
            selectedTrackId: selected,
          ),
        );
      case Destination.favorites:
        b.playContext(
          (sessionId) => content.playFavoritesContext(
            sessionId: sessionId,
            setName: 'liked',
            selectedTrackId: selected,
          ),
        );
      default:
        b.playContext(
          (sessionId) => content.playLibraryContext(
            sessionId: sessionId,
            query: query,
            downloadedOnly: downloadedOnly,
            sort: sort,
            selectedTrackId: selected,
          ),
        );
    }
  }

  Widget _playlistMenuButton(
    String playlistId,
    String title, {
    String? revision,
    bool canClearArtwork = true,
  }) {
    // Rows can remain mounted while a profile refresh is pending. Capture
    // the session that owns their revision, not the session at click time.
    final session = _lastSession;
    return ListenableBuilder(
      listenable: b,
      builder: (context, _) {
        final online =
            session != null &&
            b.session?.sessionId == session &&
            !b.switchingProfile &&
            canWriteSharedLibrary(b);
        final locallyEditable =
            session != null &&
            b.session?.sessionId == session &&
            !b.switchingProfile &&
            canEditLocalVersioned(b);
        final enabled = locallyEditable || online;
        final hasRevision = validPlaylistRevision(revision);
        return PopupMenuButton<String>(
          key: ValueKey('playlist-actions-$playlistId'),
          tooltip: enabled ? 'Действия с плейлистом' : sharedLibraryOfflineHint,
          enabled: enabled,
          onSelected: (action) {
            if (!context.mounted ||
                b.session?.sessionId != session ||
                b.switchingProfile ||
                ((action == 'rename' || action == 'clearArtwork')
                    ? !canEditLocalVersioned(b)
                    : !canWriteSharedLibrary(b)))
              return;
            if (action == 'rename') {
              renamePlaylist(
                context,
                b,
                widget.navigation,
                playlistId: playlistId,
                currentTitle: title,
              );
            } else if (action == 'delete') {
              deletePlaylist(
                context,
                b,
                widget.navigation,
                playlistId: playlistId,
                title: title,
              );
            } else if (hasRevision &&
                (action == 'artwork' || action == 'clearArtwork')) {
              changePlaylistArtwork(
                context,
                b,
                playlistId: playlistId,
                title: title,
                revision: revision!,
                clearArtwork: action == 'clearArtwork',
              );
            }
          },
          itemBuilder: (_) => [
            PopupMenuItem(
              value: 'rename',
              enabled: locallyEditable,
              child: const Text('Переименовать'),
            ),
            if (hasRevision)
              PopupMenuItem(
                value: 'artwork',
                enabled: online,
                child: const Text('Изменить обложку'),
              ),
            if (hasRevision && canClearArtwork)
              PopupMenuItem(
                value: 'clearArtwork',
                enabled: locallyEditable,
                child: const Text('Убрать обложку'),
              ),
            PopupMenuItem(
              value: 'delete',
              enabled: online,
              child: const Text('Удалить плейлист'),
            ),
          ],
          icon: const Icon(Icons.more_vert),
        );
      },
    );
  }

  Widget _row(Object object, int index) {
    if (object is api.Track || object is edits.PlaylistEntry) {
      final entry = object is edits.PlaylistEntry ? object : null;
      final track = entry?.track ?? object as api.Track;
      final rowSession = _owner;
      final rowVersion = _requestVersion;
      bool validRow() =>
          mounted &&
          rowSession != null &&
          rowSession == b.session &&
          !b.switchingProfile &&
          rowVersion == _requestVersion &&
          index < _page.items.length &&
          _rowIdentity(_page.items[index]) == _rowIdentity(object);
      return TrackRow(
        backend: b,
        track: track,
        mobile: widget.mobile,
        ownerSession: _lastSession,
        favorite: _favoriteStates[track.id],
        onFavorite: () => _toggleFavorite(track.id),
        selecting: _selecting,
        selected: _selected.containsKey(_rowIdentity(object)),
        onSelect: _selectionAvailable
            ? () {
                if (validRow())
                  _selectRow(
                    index,
                    range: HardwareKeyboard.instance.isShiftPressed,
                  );
              }
            : null,
        onPlay: () {
          if (!validRow()) return;
          final keyboard = HardwareKeyboard.instance;
          if (_selecting ||
              keyboard.isControlPressed ||
              keyboard.isMetaPressed ||
              keyboard.isShiftPressed) {
            _selectRow(index, range: keyboard.isShiftPressed);
          } else {
            _play(index);
          }
        },
        onMenu: (anchor) => showTrackActions(
          context,
          b,
          widget.navigation,
          track,
          anchor: anchor,
          playlistId: widget.location.id,
          entryId: entry?.entryId,
        ),
      );
    }
    final (title, subtitle, icon, destination) = switch (object) {
      content.Playlist p => (
        p.title,
        'Плейлист',
        Icons.playlist_play,
        MusicLocation(Destination.playlist, id: p.id, title: p.title),
      ),
      content.Album a => (
        a.title,
        '${a.artist} · ${a.trackCount} композиций',
        Icons.album_outlined,
        MusicLocation(Destination.album, title: a.title, artist: a.artist),
      ),
      content.Artist a => (
        a.name,
        '${a.trackCount} композиций',
        Icons.person_outline,
        MusicLocation(Destination.artist, title: a.name, artist: a.name),
      ),
      _ => throw StateError('Unsupported library item'),
    };
    return ListTile(
      contentPadding: EdgeInsets.symmetric(
        horizontal: widget.mobile ? 16 : 24,
        vertical: 6,
      ),
      leading: Container(
        width: 48,
        height: 48,
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surfaceContainerHighest,
          shape: object is content.Artist
              ? BoxShape.circle
              : BoxShape.rectangle,
        ),
        child: Icon(icon),
      ),
      title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: object is content.Playlist
          ? _playlistMenuButton(
              object.id,
              object.title,
              revision: object.revision,
              canClearArtwork: object.artworkDigest != null,
            )
          : null,
      onTap: () => widget.navigation.go(destination),
    );
  }
}

class _ArtistDetailsEnrichment extends StatefulWidget {
  const _ArtistDetailsEnrichment({
    super.key,
    required this.backend,
    required this.sessionId,
    required this.trackId,
  });

  final BackendController backend;
  final String sessionId, trackId;

  @override
  State<_ArtistDetailsEnrichment> createState() =>
      _ArtistDetailsEnrichmentState();
}

class _ArtistDetailsEnrichmentState extends State<_ArtistDetailsEnrichment> {
  late Future<content.TrackDetail?> _detail;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant _ArtistDetailsEnrichment oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sessionId != widget.sessionId ||
        oldWidget.trackId != widget.trackId) {
      _load();
    }
  }

  void _load() => _detail = content.track(
    sessionId: widget.sessionId,
    trackId: widget.trackId,
  );

  @override
  Widget build(BuildContext context) => FutureBuilder<content.TrackDetail?>(
    future: _detail,
    builder: (context, snapshot) {
      if (snapshot.connectionState != ConnectionState.done ||
          snapshot.hasError ||
          snapshot.data == null ||
          widget.backend.sessionId != widget.sessionId) {
        return const SizedBox.shrink();
      }
      return TrackEnrichment(backend: widget.backend, track: snapshot.data!);
    },
  );
}

// The bridge exposes a single indexed playlist artwork read. Load only on
// the detail screen, keyed by revision, so scrolling a playlist list does not
// issue a network/FRB read for every row.
class _PlaylistCover extends StatefulWidget {
  const _PlaylistCover({
    super.key,
    required this.sessionId,
    required this.playlistId,
    required this.size,
    required this.fallback,
  });
  final String sessionId, playlistId;
  final double size;
  final Widget fallback;

  @override
  State<_PlaylistCover> createState() => _PlaylistCoverState();
}

class _PlaylistCoverState extends State<_PlaylistCover> {
  auth.Operation? _operation;
  late final Future<content.Artwork?> _artwork = _load();

  Future<content.Artwork?> _load() async {
    final operation = await auth.Operation.newInstance();
    if (!mounted) {
      await operation.cancel();
      return null;
    }
    _operation = operation;
    try {
      return await content.playlistArtwork(
        sessionId: widget.sessionId,
        playlistId: widget.playlistId,
        operation: operation,
      );
    } finally {
      _operation = null;
    }
  }

  @override
  void dispose() {
    unawaited(_operation?.cancel().catchError((Object _) {}));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<content.Artwork?>(
    future: _artwork,
    builder: (_, snapshot) {
      final art = snapshot.data;
      if (art == null) return widget.fallback;
      return SizedBox.square(
        dimension: widget.size,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: Image.memory(
            art.bytes,
            fit: BoxFit.cover,
            cacheWidth: (widget.size * MediaQuery.devicePixelRatioOf(context))
                .ceil(),
            errorBuilder: (_, _, _) => widget.fallback,
          ),
        ),
      );
    },
  );
}

class TrackRow extends StatelessWidget {
  const TrackRow({
    super.key,
    required this.backend,
    required this.track,
    required this.onPlay,
    required this.onMenu,
    this.mobile = false,
    this.ownerSession,
    this.favorite,
    this.onFavorite,
    this.selecting = false,
    this.selected = false,
    this.onSelect,
  });
  final BackendController backend;
  final String? ownerSession;
  final bool? favorite;
  final VoidCallback? onFavorite;
  final bool selecting, selected;
  final VoidCallback? onSelect;
  final api.Track track;
  final VoidCallback onPlay;
  final void Function(Offset?) onMenu;
  final bool mobile;
  @override
  Widget build(BuildContext context) => GestureDetector(
    onSecondaryTapDown: selecting ? null : (d) => onMenu(d.globalPosition),
    child: ListTile(
      contentPadding: EdgeInsets.symmetric(
        horizontal: mobile ? 16 : 24,
        vertical: mobile ? 4 : 2,
      ),
      selected: selected,
      leading: selecting
          ? Checkbox(
              value: selected,
              onChanged: onSelect == null ? null : (_) => onSelect!(),
            )
          : MusicArtwork(
              sessionId: backend.sessionId,
              trackId: track.id,
              digest: track.artworkDigest,
            ),
      title: Text(track.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        track.artist,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: selecting
          ? null
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!mobile && MediaQuery.sizeOf(context).width >= 900)
                  Text(
                    musicTime(track.durationMs.toInt()),
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                IconButton(
                  tooltip: favorite == true
                      ? 'Убрать из избранного'
                      : 'Добавить в избранное',
                  icon: Icon(
                    favorite == true ? Icons.favorite : Icons.favorite_border,
                    size: 20,
                    color: favorite == true
                        ? Theme.of(context).colorScheme.primary
                        : KiyoraColors.of(context).secondary,
                  ),
                  onPressed:
                      favorite != null &&
                          onFavorite != null &&
                          backend.session?.sessionId == ownerSession &&
                          canEditLocalFavorite(backend)
                      ? onFavorite
                      : null,
                ),
                Builder(
                  builder: (context) => IconButton(
                    tooltip: 'Действия с композицией',
                    icon: const Icon(Icons.more_horiz),
                    onPressed: () {
                      final box = context.findRenderObject() as RenderBox?;
                      onMenu(box?.localToGlobal(Offset.zero));
                    },
                  ),
                ),
              ],
            ),
      onTap: onPlay,
      onLongPress: selecting ? onSelect : () => onMenu(null),
    ),
  );
}
