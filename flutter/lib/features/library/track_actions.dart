import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/bridge/generated/api/content.dart' as content;
import '../../core/bridge/generated/api/edits.dart' as edits;
import '../../core/bridge/generated/api/auth.dart' as auth;
import '../../core/bridge/generated/api.dart' as api;
import '../../core/notifications/user_error.dart';
import '../../core/routing/navigation.dart';
import '../../core/state/backend_controller.dart';
import '../../core/state/sync_capabilities.dart';
import '../../core/state/paged_query.dart';
import 'track_offline.dart';
import 'track_details.dart';

/// Append the selected occurrences in one revision-checked bridge call. Run
/// through the existing interactive lane, but fence again at actual dispatch:
/// another command may have changed the queue while this one was waiting.
Future<bool> appendSelectedTracks(
  BackendController b,
  api.Session session,
  List<String> trackIds, {
  required bool next,
  required bool Function() isCurrent,
}) async {
  final queue = b.queue.value;
  if (queue == null ||
      trackIds.isEmpty ||
      b.session != session ||
      b.switchingProfile ||
      !isCurrent())
    return false;
  final ids = List<String>.unmodifiable(trackIds);
  var committed = false;
  bool valid() => b.session == session && !b.switchingProfile && isCurrent();
  await b.playContext((sessionId) async {
    final current = b.queue.value;
    if (!valid() ||
        sessionId != session.sessionId ||
        current?.id != queue.id ||
        current?.revision != queue.revision) {
      throw const api.BridgeError(
        code: 'Conflict',
        message: 'Selection or queue changed',
        retryable: false,
      );
    }
    try {
      final result = await api.editQueue(
        sessionId: session.sessionId,
        queueId: queue.id,
        revision: queue.revision,
        edit: api.QueueEdit.append(trackIds: ids, next: next),
      );
      // The selection may be dismissed after dispatch, but the queue result
      // still belongs to this profile. Never install another profile's result.
      if (b.session != session || b.switchingProfile) {
        throw const api.BridgeError(
          code: 'Conflict',
          message: 'Profile changed',
          retryable: false,
        );
      }
      committed = true;
      return result;
    } catch (_) {
      // Like the single-track queue action, reconcile on failure; never retry
      // the mutation automatically (a lost response may have committed it).
      if (b.session == session && !b.switchingProfile) {
        try {
          final fresh = await api.queue(
            sessionId: session.sessionId,
            offset: 0,
            limit: 1,
          );
          if (b.session == session && !b.switchingProfile)
            b.queue.value = fresh.queue;
        } catch (_) {
          /* Preserve the original mutation error. */
        }
      }
      rethrow;
    }
  });
  return committed;
}

Future<String?> askName(
  BuildContext context,
  String title, {
  String initial = '',
}) => showDialog<String>(
  context: context,
  builder: (_) => _NameDialog(title: title, initial: initial),
);

class _NameDialog extends StatefulWidget {
  const _NameDialog({required this.title, required this.initial});

  final String title;
  final String initial;

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final TextEditingController _input = TextEditingController(
    text: widget.initial,
  );

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: TextField(
      controller: _input,
      autofocus: true,
      onSubmitted: (v) {
        if (v.trim().isNotEmpty) Navigator.pop(context, v.trim());
      },
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Отмена'),
      ),
      FilledButton(
        onPressed: () {
          if (_input.text.trim().isNotEmpty)
            Navigator.pop(context, _input.text.trim());
        },
        child: const Text('Сохранить'),
      ),
    ],
  );
}

Future<void> createPlaylist(
  BuildContext context,
  BackendController b,
  MusicNavigation nav,
) async {
  if (!canWriteSharedLibrary(b)) return;
  final session = b.session?.sessionId;
  if (session == null) return;
  final title = await askName(context, 'Новый плейлист');
  if (title == null ||
      !context.mounted ||
      b.session?.sessionId != session ||
      !canWriteSharedLibrary(b)) {
    return;
  }
  await b.operate((op) async {
    final id = await api.newOperationId();
    if (b.session?.sessionId != session) return;
    final result = await edits.edit(
      sessionId: session,
      operationId: await api.newOperationId(),
      entityId: id,
      edit: edits.LibraryEdit.createPlaylist(title: title),
      operation: op,
    );
    if (b.session?.sessionId != session) return;
    b.commandResults.value = result;
    if (result.state == edits.CommandState.applied) {
      b.libraryRevision.value++;
      nav.go(MusicLocation(Destination.playlist, id: id, title: title));
    }
  });
}

/// A title change is committed to the local durable outbox with the current
/// projected revision. Navigation changes after the remote projection agrees.
Future<void> renamePlaylist(
  BuildContext context,
  BackendController b,
  MusicNavigation nav, {
  required String playlistId,
  required String currentTitle,
}) async {
  if (!canEditLocalVersioned(b)) return;
  final session = b.session;
  if (session == null) return;
  final title = await askName(
    context,
    'Переименовать плейлист',
    initial: currentTitle,
  );
  if (title == null ||
      title == currentTitle ||
      !context.mounted ||
      b.session != session ||
      !canEditLocalVersioned(b)) {
    return;
  }
  await b.localMutation((op) async {
    final current = await edits.playlist(
      sessionId: session.sessionId,
      playlistId: playlistId,
      query: '',
      offset: 0,
      limit: 1,
    );
    if (current == null || !validPlaylistRevision(current.revision)) {
      throw StateError('Плейлист больше не доступен для изменения');
    }
    if (b.session != session || !canEditLocalVersioned(b)) return;
    final operationId = await api.newOperationId();
    if (b.session != session) return;
    final result = await edits.editPlaylist(
      sessionId: session.sessionId,
      operationId: operationId,
      playlistId: playlistId,
      title: title,
      artwork: null,
      clearArtwork: false,
      expectedRevision: current.revision,
      operation: op,
    );
    if (b.session != session) return;
    b.commandResults.value = result;
    if (result.state == edits.CommandState.applied) {
      b.libraryRevision.value++;
      if (nav.current.destination == Destination.playlist &&
          nav.current.id == playlistId) {
        nav.go(
          MusicLocation(Destination.playlist, id: playlistId, title: title),
        );
      }
    }
  });
}

Future<void> deletePlaylist(
  BuildContext context,
  BackendController b,
  MusicNavigation nav, {
  required String playlistId,
  required String title,
}) async {
  if (!canWriteSharedLibrary(b)) return;
  final session = b.session?.sessionId;
  if (session == null) return;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text('Удалить плейлист «$title»?'),
      content: const Text(
        'Будет удалён только плейлист. Сами композиции останутся в медиатеке и Telegram-хранилище.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Отмена'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Удалить плейлист'),
        ),
      ],
    ),
  );
  if (confirmed != true ||
      !context.mounted ||
      b.session?.sessionId != session ||
      !canWriteSharedLibrary(b)) {
    return;
  }
  await b.operate((op) async {
    final operationId = await api.newOperationId();
    if (b.session?.sessionId != session) return;
    final result = await edits.edit(
      sessionId: session,
      operationId: operationId,
      entityId: playlistId,
      edit: const edits.LibraryEdit.deletePlaylist(),
      operation: op,
    );
    if (b.session?.sessionId != session) return;
    b.commandResults.value = result;
    if (result.state == edits.CommandState.applied) {
      b.libraryRevision.value++;
      if (nav.current.destination == Destination.playlist &&
          nav.current.id == playlistId) {
        nav.go(const MusicLocation(Destination.library));
      }
    }
  });
}

/// The bridge parses canonical positive signed 64-bit Telegram message IDs.
bool validPlaylistRevision(String? revision) {
  if (revision == null || !RegExp(r'^[1-9][0-9]*$').hasMatch(revision)) {
    return false;
  }
  final number = BigInt.tryParse(revision);
  return number != null && number <= BigInt.parse('9223372036854775807');
}

Future<void> changePlaylistArtwork(
  BuildContext context,
  BackendController backend, {
  required String playlistId,
  required String title,
  required String revision,
  required bool clearArtwork,
}) async {
  final session = backend.session;
  bool current() =>
      context.mounted &&
      session != null &&
      backend.session == session &&
      !backend.switchingProfile &&
      (clearArtwork
          ? canEditLocalVersioned(backend)
          : canWriteSharedLibrary(backend));
  if (!current() || !validPlaylistRevision(revision)) return;
  Uint8List? bytes;
  if (!clearArtwork) {
    try {
      final file = await openFile(
        acceptedTypeGroups: const [
          XTypeGroup(
            label: 'Обложка',
            extensions: ['png', 'jpg', 'jpeg', 'webp'],
            mimeTypes: ['image/png', 'image/jpeg', 'image/webp'],
          ),
        ],
      );
      if (file == null || !current()) return;
      const maxBytes = 8 * 1024 * 1024;
      final size = await file.length();
      if (size <= 0 || size > maxBytes) {
        throw const FormatException('size');
      }
      if (!current()) return;
      final buffer = BytesBuilder(copy: false);
      await for (final chunk in file.openRead()) {
        if (!current()) return;
        if (buffer.length + chunk.length > maxBytes) {
          throw const FormatException('size');
        }
        buffer.add(chunk);
      }
      if (buffer.isEmpty) throw const FormatException('size');
      bytes = buffer.takeBytes();
    } catch (error) {
      if (context.mounted && backend.session == session) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text(
              error is FormatException
                  ? 'Выберите непустое изображение размером до 8 МиБ'
                  : 'Не удалось прочитать изображение',
            ),
          ),
        );
      }
      return;
    }
  }
  if (!current()) return;
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _PlaylistArtworkDialog(
      backend: backend,
      session: session!,
      playlistId: playlistId,
      title: title,
      revision: revision,
      bytes: bytes,
      clearArtwork: clearArtwork,
    ),
  );
}

class _PlaylistArtworkDialog extends StatefulWidget {
  const _PlaylistArtworkDialog({
    required this.backend,
    required this.session,
    required this.playlistId,
    required this.title,
    required this.revision,
    required this.bytes,
    required this.clearArtwork,
  });

  final BackendController backend;
  final api.Session session;
  final String playlistId, title, revision;
  final Uint8List? bytes;
  final bool clearArtwork;

  @override
  State<_PlaylistArtworkDialog> createState() => _PlaylistArtworkDialogState();
}

class _PlaylistArtworkDialogState extends State<_PlaylistArtworkDialog> {
  late String _title = widget.title;
  late String _revision = widget.revision;
  String? _operationId, _message;
  bool _saving = false, _reloadRequired = false, _closingOnApplied = false;
  bool _applied = false;
  BackendController get _backend => widget.backend;
  bool get _current =>
      mounted &&
      _backend.session == widget.session &&
      !_backend.switchingProfile;
  bool get _canWrite =>
      _current &&
      (widget.clearArtwork
          ? canEditLocalVersioned(_backend)
          : canWriteSharedLibrary(_backend));

  @override
  void initState() {
    super.initState();
    _backend.commandResults.addListener(_commandUpdated);
  }

  void _commandUpdated() {
    final result = _backend.commandResults.value;
    if (!_current || result == null || result.operationId != _operationId) {
      return;
    }
    if (result.state == edits.CommandState.applied) {
      _finishApplied();
      return;
    }
    setState(() {
      _message = commandMessage(result);
      if (result.state == edits.CommandState.rejected) {
        _reloadRequired = true;
      }
    });
  }

  void _finishApplied() {
    _applied = true;
    if (!_current || _saving || _closingOnApplied) return;
    _closingOnApplied = true;
    Navigator.pop(context);
  }

  @override
  void dispose() {
    _backend.commandResults.removeListener(_commandUpdated);
    if (_operationId case final operationId?) {
      _backend.releaseLocalCommand(operationId);
    }
    super.dispose();
  }

  Future<void> _submit() async {
    if (!_canWrite || _saving || _reloadRequired) return;
    setState(() => _saving = true);
    Future<void> send(auth.Operation operation) async {
      if (!_current) return;
      try {
        final existing = _operationId;
        final id = existing ?? await api.newOperationId();
        if (!_current) return;
        _operationId = id;
        _backend.presentCommandLocally(id);
        final result = existing != null
            ? await edits.commandStatus(
                sessionId: widget.session.sessionId,
                operationId: id,
              )
            : await edits.editPlaylist(
                sessionId: widget.session.sessionId,
                operationId: id,
                playlistId: widget.playlistId,
                title: _title,
                artwork: widget.bytes,
                clearArtwork: widget.clearArtwork,
                expectedRevision: _revision,
                operation: operation,
              );
        if (!_current) return;
        if (result == null) {
          _message =
              'Результат ещё не подтверждён. Изменение не отправлено повторно.';
          return;
        }
        _backend.commandResults.value = result;
        _message = commandMessage(result);
        if (result.state == edits.CommandState.applied) {
          _backend.libraryRevision.value++;
          _finishApplied();
        } else if (result.state == edits.CommandState.rejected) {
          _reloadRequired = true;
        }
      } catch (error) {
        if (!_current) return;
        // EditNotSent is the backend's explicit preflight guarantee.
        // Conflict after an attachment intent may be ambiguous; check the
        // original operation rather than sending a new edit automatically.
        if (error is api.BridgeError && error.code == 'EditNotSent') {
          _reloadRequired = true;
          _message = 'Данные изменились или изображение не принято. Обновите данные перед повторной попыткой.';
        } else {
          _message = userErrorMessage(error);
        }
      }
    }

    if (widget.clearArtwork) {
      await _backend.localMutation(send, localErrorFeedback: true);
    } else {
      await _backend.operate(send, localErrorFeedback: true);
    }
    if (mounted) {
      setState(() {
        _saving = false;
        _message ??= _backend.error == null
            ? null
            : userErrorMessage(_backend.error);
      });
      if (_applied) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _finishApplied());
      }
    }
  }

  Future<void> _reload() async {
    if (!_canWrite || _saving || !_reloadRequired) return;
    setState(() => _saving = true);
    try {
      final page = await edits.playlist(
        sessionId: widget.session.sessionId,
        playlistId: widget.playlistId,
        query: '',
        offset: 0,
        limit: 1,
      );
      if (!_current) return;
      if (page == null ||
          page.id != widget.playlistId ||
          !validPlaylistRevision(page.revision)) {
        _message = 'Плейлист больше не доступен';
        return;
      }
      _title = page.title;
      _revision = page.revision;
      if (_operationId case final operationId?) {
        _backend.releaseLocalCommand(operationId);
      }
      _operationId = null;
      _reloadRequired = false;
      _message = 'Данные обновлены. Подтвердите изменение ещё раз.';
      _backend.libraryRevision.value++;
    } catch (error) {
      if (_current) _message = userErrorMessage(error);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _backend,
    builder: (context, _) => PopScope(
      canPop: !_saving,
      child: AlertDialog(
        title: Text(
          widget.clearArtwork ? 'Убрать обложку' : 'Изменить обложку',
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(_title),
            const SizedBox(height: 8),
            Text(
              widget.clearArtwork
                  ? 'Обложка будет удалена. Композиции и название останутся.'
                  : 'Заменить обложку выбранным изображением?',
            ),
            if (_saving) const LinearProgressIndicator(),
            if (!_current) const Text('Активный профиль изменился'),
            if (_message != null) Text(_message!),
          ],
        ),
        actions: [
          TextButton(
            onPressed: _saving ? null : () => Navigator.pop(context),
            child: const Text('Закрыть'),
          ),
          FilledButton(
            onPressed: !_canWrite || _saving
                ? null
                : _reloadRequired
                ? _reload
                : _submit,
            child: Text(
              _reloadRequired
                  ? 'Обновить данные'
                  : _operationId != null
                  ? 'Проверить результат'
                  : widget.clearArtwork
                  ? 'Убрать'
                  : 'Сохранить',
            ),
          ),
        ],
      ),
    ),
  );
}

Future<void> setTrackFavorite(
  BackendController b,
  String trackId,
  bool value,
) async {
  if (!canEditLocalFavorite(b)) return;
  final session = b.sessionId;
  await b.updateFavoriteOptimistically(trackId, value, () async {
    var committed = false;
    await b.localMutation((op) async {
      final operationId = await api.newOperationId();
      if (b.session?.sessionId != session) return;
      final result = await edits.edit(
        sessionId: session,
        operationId: operationId,
        entityId: trackId,
        edit: edits.LibraryEdit.favorite(setName: 'liked', value: value),
        operation: op,
      );
      if (b.session?.sessionId != session) return;
      b.commandResults.value = result;
      committed =
          result.state == edits.CommandState.applied ||
          result.state == edits.CommandState.created;
    });
    return committed;
  });
}

Future<void> showTrackActions(
  BuildContext context,
  BackendController b,
  MusicNavigation nav,
  api.Track track, {
  Offset? anchor,
  String? playlistId,
  String? entryId,
}) async {
  final sessionId = b.session?.sessionId;
  bool? liked;
  if (sessionId != null && b.hasLibrary) {
    try {
      liked = await b.isFavorite(track.id);
    } catch (_) {
      // Keep the other actions available if the local membership read fails.
    }
  }
  if (!context.mounted || b.session?.sessionId != sessionId) return;
  final online = canWriteSharedLibrary(b);
  final localEdit = canEditLocalVersioned(b);
  final favoriteEnabled = canEditLocalFavorite(b);
  const sharedActions = {'favorite', 'playlist', 'remove', 'edit'};
  const localActions = {'playlist', 'remove', 'edit'};
  bool enabledAction(String id) => id == 'favorite'
      ? favoriteEnabled
      : localActions.contains(id)
      ? localEdit
      : online || !sharedActions.contains(id);
  final actions = <(String, IconData, String)>[
    ('details', Icons.info_outline, 'Сведения'),
    ('next', Icons.playlist_play, 'Воспроизвести следующим'),
    ('queue', Icons.queue_music, 'Добавить в очередь'),
    ('offline', Icons.download_outlined, 'Офлайн-доступ'),
    if (liked != null)
      (
        'favorite',
        liked ? Icons.favorite : Icons.favorite_border,
        liked ? 'Убрать из любимых' : 'Добавить в любимые',
      ),
    ('playlist', Icons.playlist_add, 'Добавить в плейлист'),
    if (playlistId != null && entryId != null)
      ('remove', Icons.playlist_remove, 'Убрать из плейлиста'),
    if (track.album.isNotEmpty)
      ('album', Icons.album_outlined, 'Перейти к альбому'),
    if (track.artist.isNotEmpty)
      ('artist', Icons.person_outline, 'Перейти к исполнителю'),
    ('edit', Icons.edit_outlined, 'Редактировать данные'),
  ];
  String? action;
  if (MediaQuery.sizeOf(context).width < 700) {
    action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(title: Text(track.title), subtitle: Text(track.artist)),
              for (final (id, icon, title) in actions)
                ListTile(
                  leading: Icon(
                    icon,
                    color: id == 'favorite' && liked == true
                        ? Theme.of(context).colorScheme.primary
                        : null,
                  ),
                  title: Text(title),
                  subtitle: !enabledAction(id) && sharedActions.contains(id)
                      ? const Text(sharedLibraryOfflineHint)
                      : null,
                  enabled: enabledAction(id),
                  onTap: enabledAction(id)
                      ? () => Navigator.pop(context, id)
                      : null,
                ),
            ],
          ),
        ),
      ),
    );
  } else {
    final point = anchor ?? const Offset(300, 200);
    action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(point.dx, point.dy, point.dx, point.dy),
      items: [
        for (final (id, icon, title) in actions)
          PopupMenuItem(
            value: id,
            enabled: enabledAction(id),
            height: 56,
            child: Row(
              children: [
                Icon(
                  icon,
                  size: 20,
                  color: id == 'favorite' && liked == true
                      ? Theme.of(context).colorScheme.primary
                      : null,
                ),
                const SizedBox(width: 12),
                Flexible(
                  child: Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
  if (action == null ||
      !context.mounted ||
      sessionId == null ||
      b.session?.sessionId != sessionId) {
    return;
  }
  if (action == 'favorite') {
    if (!canEditLocalFavorite(b)) return;
  } else if (localActions.contains(action)) {
    if (!canEditLocalVersioned(b)) return;
  } else if (sharedActions.contains(action) && !canWriteSharedLibrary(b)) {
    return;
  }
  switch (action) {
    case 'details':
      try {
        final detail = await content.track(
          sessionId: sessionId,
          trackId: track.id,
        );
        if (detail == null ||
            !context.mounted ||
            b.session?.sessionId != sessionId) {
          return;
        }
        await showTrackDetailsSheet(
          context,
          b,
          detail,
          navigation: nav,
          onFavorite: (liked) => setTrackFavorite(b, detail.id, liked),
          onEdit: () => showDialog<void>(
            context: context,
            builder: (_) => _MetadataEditor(backend: b, track: track),
          ),
          onOffline: () => showTrackOffline(context, b, track),
        );
      } catch (error) {
        if (b.session?.sessionId == sessionId) b.reportError(error);
      }
    case 'offline':
      await showTrackOffline(context, b, track);
    case 'next':
    case 'queue':
      await b.editQueue(
        api.QueueEdit.append(trackIds: [track.id], next: action == 'next'),
      );
    case 'favorite':
      // Re-read after the menu was open; another device may have changed it.
      try {
        final current = await b.isFavorite(track.id);
        if (b.session?.sessionId == sessionId) {
          await setTrackFavorite(b, track.id, !current);
        }
      } catch (error) {
        // Ignore a stale menu from another profile, but let the user know if
        // their favorite action failed on the profile that is still active.
        if (b.session?.sessionId == sessionId && !b.switchingProfile) {
          b.reportError(error);
        }
      }
    case 'remove':
      await b.localMutation((op) async {
        b.commandResults.value = await edits.edit(
          sessionId: b.sessionId,
          operationId: await api.newOperationId(),
          entityId: playlistId!,
          edit: edits.LibraryEdit.removeTrack(entryId: entryId!),
          operation: op,
        );
      });
    case 'album':
      final detail = await content.track(
        sessionId: b.sessionId,
        trackId: track.id,
      );
      nav.go(
        MusicLocation(
          Destination.album,
          title: track.album,
          artist: detail?.metadata.albumArtist.isNotEmpty == true
              ? detail!.metadata.albumArtist
              : track.artist,
        ),
      );
    case 'artist':
      nav.go(
        MusicLocation(
          Destination.artist,
          title: track.artist,
          artist: track.artist,
        ),
      );
    case 'playlist':
      final playlist = await showModalBottomSheet<content.Playlist>(
        context: context,
        showDragHandle: true,
        builder: (_) => _PlaylistPicker(backend: b),
      );
      if (playlist == null) return;
      await b.localMutation((op) async {
        b.commandResults.value = await edits.edit(
          sessionId: b.sessionId,
          operationId: await api.newOperationId(),
          entityId: playlist.id,
          edit: edits.LibraryEdit.addTrack(
            trackId: track.id,
            entryId: await api.newOperationId(),
            afterEntryId: null,
          ),
          operation: op,
        );
      });
    case 'edit':
      await showDialog<void>(
        context: context,
        builder: (_) => _MetadataEditor(backend: b, track: track),
      );
  }
}

class _PlaylistPicker extends StatefulWidget {
  const _PlaylistPicker({required this.backend});
  final BackendController backend;
  @override
  State<_PlaylistPicker> createState() => _PlaylistPickerState();
}

class _PlaylistPickerState extends State<_PlaylistPicker> {
  late final PagedQuery<content.Playlist> _page;
  static const _rowHeight = 56.0;

  bool _loadVisibleWindow(ScrollNotification notification) {
    if (_page.loading || _page.error != null) return false;
    final metrics = notification.metrics;
    if (_page.firstOffset > 0 &&
        metrics.pixels <= (_page.firstOffset + 5) * _rowHeight) {
      _page.previous();
    } else if (_page.hasMore && metrics.extentAfter < 500) {
      _page.next();
    }
    return false;
  }

  @override
  void initState() {
    super.initState();
    _page = PagedQuery(
      (offset, limit) => content.playlists(
        sessionId: widget.backend.sessionId,
        query: null,
        offset: offset,
        limit: limit,
      ),
    )..reset();
  }

  @override
  void dispose() {
    _page.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _page,
    builder: (context, _) => Column(
      children: [
        const ListTile(title: Text('Добавить в плейлист')),
        if (_page.loading) const LinearProgressIndicator(),
        if (_page.error != null)
          TextButton(
            onPressed: _page.reset,
            child: const Text('Повторить загрузку'),
          ),
        Expanded(
          child: NotificationListener<ScrollNotification>(
            onNotification: _loadVisibleWindow,
            child: _page.items.isEmpty && !_page.loading
                ? const ListTile(
                    title: Text('Сначала создайте плейлист в медиатеке'),
                  )
                : ListView.builder(
                    itemExtent: _rowHeight,
                    itemCount:
                        _page.firstOffset +
                        _page.items.length +
                        (_page.hasMore ? 1 : 0),
                    itemBuilder: (context, index) {
                      // Keep the scroll position stable when old pages are
                      // dropped from memory. Nothing is built for skipped rows.
                      final localIndex = index - _page.firstOffset;
                      if (localIndex < 0) return const SizedBox.shrink();
                      if (localIndex >= _page.items.length) {
                        return _page.loading
                            ? const Center(
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const SizedBox.shrink();
                      }
                      final playlist = _page.items[localIndex];
                      return ListTile(
                        leading: const Icon(Icons.playlist_play),
                        title: Text(playlist.title),
                        onTap: () => Navigator.pop(context, playlist),
                      );
                    },
                  ),
          ),
        ),
      ],
    ),
  );
}

class _MetadataEditor extends StatefulWidget {
  const _MetadataEditor({required this.backend, required this.track});
  final BackendController backend;
  final api.Track track;
  @override
  State<_MetadataEditor> createState() => _MetadataEditorState();
}

class _MetadataEditorState extends State<_MetadataEditor> {
  late final _title = TextEditingController(text: widget.track.title);
  late final _artist = TextEditingController(text: widget.track.artist);
  late final _album = TextEditingController(text: widget.track.album);
  late String _revision = widget.track.revision;
  String? _operationId;
  bool _saving = false;
  bool _rejected = false;
  edits.MetadataEdit? _attempt;
  String? _outcome;
  String? _sessionId;

  @override
  void initState() {
    super.initState();
    _sessionId = widget.backend.session?.sessionId;
    widget.backend.commandResults.addListener(_commandUpdated);
  }

  void _commandUpdated() {
    final command = widget.backend.commandResults.value;
    if (!mounted ||
        widget.backend.session?.sessionId != _sessionId ||
        command == null ||
        command.operationId != _operationId) {
      return;
    }
    setState(() {
      _outcome = commandMessage(command);
      _rejected = command.state == edits.CommandState.rejected;
    });
  }

  @override
  void dispose() {
    widget.backend.commandResults.removeListener(_commandUpdated);
    if (_operationId case final operationId?) {
      widget.backend.releaseLocalCommand(operationId);
    }
    _title.dispose();
    _artist.dispose();
    _album.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Данные композиции'),
    content: SizedBox(
      width: 420,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _title,
              enabled: _attempt == null,
              decoration: const InputDecoration(labelText: 'Название'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _artist,
              enabled: _attempt == null,
              decoration: const InputDecoration(labelText: 'Исполнитель'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _album,
              enabled: _attempt == null,
              decoration: const InputDecoration(labelText: 'Альбом'),
            ),
            if (_saving) const LinearProgressIndicator(),
            if (_outcome != null)
              Padding(
                padding: const EdgeInsets.only(top: 16),
                child: Text(_outcome!),
              ),
            if (_rejected)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: OutlinedButton.icon(
                  onPressed: _saving || widget.backend.busy ? null : _reload,
                  icon: const Icon(Icons.refresh),
                  label: const Text('Загрузить актуальные данные'),
                ),
              ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: _saving ? null : () => Navigator.pop(context),
        child: const Text('Закрыть'),
      ),
      FilledButton(
        onPressed:
            _saving || _rejected || !canEditLocalVersioned(widget.backend)
            ? null
            : _save,
        child: Text(_attempt == null ? 'Сохранить' : 'Проверить результат'),
      ),
    ],
  );
  Future<void> _save() async {
    if (_saving || _rejected || !canEditLocalVersioned(widget.backend)) return;
    setState(() => _saving = true);
    final b = widget.backend;
    await b.localMutation((op) async {
      if (_attempt != null) {
        final result = await edits.commandStatus(
          sessionId: b.sessionId,
          operationId: _operationId!,
        );
        if (mounted) {
          setState(() {
            _outcome = result == null
                ? 'Команда ещё не подтверждена. Изменения не отправлены повторно.'
                : commandMessage(result);
            _rejected = result?.state == edits.CommandState.rejected;
          });
        }
        return;
      }
      _operationId = await api.newOperationId();
      b.presentCommandLocally(_operationId!);
      _attempt = edits.MetadataEdit(
        expectedRevision: _revision,
        title: _title.text,
        artist: _artist.text,
        album: _album.text,
        albumArtist: null,
        durationMs: null,
        year: null,
        genre: null,
        trackNumber: null,
        discNumber: null,
        composer: null,
        comment: null,
        copyright: null,
        artwork: null,
        clearArtwork: false,
        lyrics: null,
        clearLyrics: false,
      );
      final result = await edits.editMetadata(
        sessionId: b.sessionId,
        operationId: _operationId!,
        trackId: widget.track.id,
        edit: _attempt!,
        operation: op,
      );
      b.commandResults.value = result;
      if (mounted)
        setState(() {
          _outcome = commandMessage(result);
          _rejected = result.state == edits.CommandState.rejected;
        });
    }, localErrorFeedback: true);
    if (mounted)
      setState(() {
        _saving = false;
        _outcome ??= b.error == null ? null : userErrorMessage(b.error);
      });
  }

  Future<void> _reload() async {
    if (!_rejected || _saving || widget.backend.busy) return;
    setState(() => _saving = true);
    final b = widget.backend;
    await b.action(() async {
      final latest = await content.track(
        sessionId: b.sessionId,
        trackId: widget.track.id,
      );
      if (latest == null) throw StateError('Композиция больше не найдена');
      if (!mounted) return;
      _title.text = latest.metadata.title;
      _artist.text = latest.metadata.artist;
      _album.text = latest.metadata.album;
      setState(() {
        _revision = latest.revision;
        if (_operationId case final operationId?) {
          b.releaseLocalCommand(operationId);
        }
        _operationId = null;
        _attempt = null;
        _rejected = false;
        _outcome = 'Данные обновлены. Внесите изменения и сохраните.';
      });
    }, localErrorFeedback: true);
    if (mounted)
      setState(() {
        _saving = false;
        if (b.error != null) _outcome = userErrorMessage(b.error);
      });
  }
}

String commandMessage(edits.Command command) => switch (command.state) {
  edits.CommandState.applied => 'Изменения сохранены',
  edits.CommandState.created =>
    'Изменение сохранено локально. Ожидает синхронизации.',
  edits.CommandState.rejected =>
    'Изменение отклонено. Обновите данные и повторите действие.',
  edits.CommandState.telegramError => 'Telegram не подтвердил изменение.',
  edits.CommandState.unknown =>
    'Результат пока неизвестен. Дождитесь синхронизации.',
  _ => 'Изменения отправлены. Ожидаем подтверждения.',
};
