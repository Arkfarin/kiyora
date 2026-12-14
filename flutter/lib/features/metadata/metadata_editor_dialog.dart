import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:kiyora_ui/kiyora_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:reactive_forms/reactive_forms.dart';

import '../../core/bridge/generated/api.dart' as api;
import '../../core/bridge/generated/api/content.dart' as content;
import '../../core/bridge/generated/api/edits.dart' as edits;
import '../../core/notifications/command_messages.dart';
import '../../core/notifications/user_error.dart';
import '../../core/state/backend_controller.dart';
import '../../core/state/sync_capabilities.dart';
import '../../core/widgets/artwork.dart';
import 'metadata_form_fields.dart';

/// Open the same native revision-checked editor directly from Track Details.
/// This route does not re-open the contextual track-actions menu.
Future<void> showMetadataEditorForDetail(
  BuildContext context,
  BackendController backend,
  content.TrackDetail detail,
) => showDialog<void>(
  context: context,
  builder: (_) => KiyoraMetadataEditorDialog(
    backend: backend,
    track: api.Track(
      id: detail.id,
      revision: detail.revision,
      title: detail.metadata.title,
      artist: detail.metadata.artist,
      album: detail.metadata.album,
      durationMs: detail.metadata.durationMs,
      artworkDigest: detail.metadata.artworkDigest,
    ),
    initialDetail: detail,
  ),
);

/// One revision-aware editor for track actions and track details. All values
/// are projected from the native metadata model; unsupported encoder/disc
/// total fields are not invented or written as private pseudo-metadata.
class KiyoraMetadataEditorDialog extends StatefulWidget {
  const KiyoraMetadataEditorDialog({
    super.key,
    required this.backend,
    required this.track,
    this.initialDetail,
  });

  final BackendController backend;
  final api.Track track;
  final content.TrackDetail? initialDetail;

  @override
  State<KiyoraMetadataEditorDialog> createState() =>
      _KiyoraMetadataEditorDialogState();
}

class _KiyoraMetadataEditorDialogState
    extends State<KiyoraMetadataEditorDialog> {
  late final FormGroup _form = KiyoraMetadataFields.createForm({
    'title': widget.track.title,
    'artist': widget.track.artist,
    'album': widget.track.album,
  });

  late Map<String, String> _baseline = KiyoraMetadataFields.values(_form);
  late String _revision = widget.track.revision;
  late final String? _sessionId = widget.backend.session?.sessionId;
  content.TrackDetail? _detail;
  Uint8List? _artwork;
  content.Lyrics? _lyrics;
  bool _clearArtwork = false;
  bool _clearLyrics = false;
  bool _mediaBusy = false;
  bool _saving = false;
  bool _rejected = false;
  bool _allowPop = false;
  bool _loadingDetail = false;
  bool _staleInitialRevision = false;
  String? _operationId;
  edits.MetadataEdit? _attempt;
  String? _outcome;

  bool get _hasChanges {
    if (_artwork != null || _clearArtwork || _lyrics != null || _clearLyrics) {
      return true;
    }
    for (final value in KiyoraMetadataFields.values(_form).entries) {
      if (value.value != (_baseline[value.key] ?? '')) return true;
    }
    return false;
  }

  bool get _canEdit =>
      !_saving &&
      !_mediaBusy &&
      _attempt == null &&
      !_rejected &&
      _sessionId != null &&
      widget.backend.session?.sessionId == _sessionId &&
      canEditLocalVersioned(widget.backend);

  static Map<String, String> _values(content.Metadata metadata) => {
    'title': metadata.title,
    'artist': metadata.artist,
    'album': metadata.album,
    'albumArtist': metadata.albumArtist,
    'genre': metadata.genre,
    'year': metadata.year == 0 ? '' : '${metadata.year}',
    'discNumber': metadata.discNumber == 0 ? '' : '${metadata.discNumber}',
    'trackNumber': metadata.trackNumber == 0 ? '' : '${metadata.trackNumber}',
    'trackTotal': metadata.trackTotal == 0 ? '' : '${metadata.trackTotal}',
    'composer': metadata.composer,
    'comment': metadata.comment,
    'copyright': metadata.copyright,
    'publisher': metadata.publisher,
    'language': metadata.language,
  };

  @override
  void initState() {
    super.initState();
    widget.backend.commandResults.addListener(_commandUpdated);
    final detail = widget.initialDetail;
    if (detail != null && detail.id == widget.track.id) {
      _adoptDetail(detail, force: true);
    } else {
      unawaited(_fetchDetail());
    }
  }

  void _adoptDetail(content.TrackDetail detail, {bool force = false}) {
    final values = _values(detail.metadata);
    final before = KiyoraMetadataFields.values(_form);
    for (final entry in values.entries) {
      // A detail query can complete while Android's keyboard is already in
      // use. Never overwrite a value the user edited after opening the dialog.
      if (force || before[entry.key] == _baseline[entry.key]) {
        (_form.control(entry.key) as FormControl<String>).updateValue(
          entry.value,
        );
      }
    }
    if (force) {
      _revision = detail.revision;
      _artwork = null;
      _lyrics = null;
      _clearArtwork = false;
      _clearLyrics = false;
      _staleInitialRevision = false;
      _form.markAsPristine();
      _form.markAsUntouched();
    } else if (detail.revision != _revision) {
      // Preserve the revision of the item on which the user began editing.
      // Native optimistic concurrency checks resolve the real conflict.
      _staleInitialRevision = true;
    }
    _baseline = Map.unmodifiable(values);
    _detail = detail;
  }

  Future<void> _fetchDetail() async {
    final session = _sessionId;
    if (session == null) return;
    setState(() => _loadingDetail = true);
    try {
      final detail = await content.track(
        sessionId: session,
        trackId: widget.track.id,
      );
      if (!mounted || widget.backend.session?.sessionId != session) return;
      if (detail != null && detail.id == widget.track.id) {
        setState(() => _adoptDetail(detail));
      }
    } catch (error) {
      if (mounted) {
        setState(() => _outcome = userErrorMessage(error));
      }
    } finally {
      if (mounted) setState(() => _loadingDetail = false);
    }
  }

  void _commandUpdated() {
    final result = widget.backend.commandResults.value;
    if (!mounted ||
        widget.backend.session?.sessionId != _sessionId ||
        result == null ||
        result.operationId != _operationId) {
      return;
    }
    setState(() {
      _outcome = commandMessage(result);
      _rejected = result.state == edits.CommandState.rejected;
    });
  }

  Future<void> _selectArtwork() async {
    if (!_canEdit) return;
    setState(() => _mediaBusy = true);
    try {
      final file = await openFile(
        acceptedTypeGroups: [
          const XTypeGroup(
            label: 'Обложка',
            extensions: ['jpg', 'jpeg', 'png', 'webp'],
          ),
        ],
      );
      if (file == null) return;
      if (await file.length() > 8 * 1024 * 1024) {
        throw const FormatException('Обложка должна быть не больше 8 МиБ');
      }
      final bytes = Uint8List.fromList(await file.readAsBytes());
      if (mounted) {
        setState(() {
          _artwork = bytes;
          _clearArtwork = false;
        });
      }
    } catch (error) {
      if (mounted) setState(() => _outcome = userErrorMessage(error));
    } finally {
      if (mounted) setState(() => _mediaBusy = false);
    }
  }

  Future<void> _selectLyrics() async {
    if (!_canEdit) return;
    setState(() => _mediaBusy = true);
    try {
      final file = await openFile(
        acceptedTypeGroups: [
          const XTypeGroup(
            label: 'Текст песни',
            extensions: ['lrc', 'srt', 'vtt', 'txt'],
          ),
        ],
      );
      if (file == null) return;
      if (await file.length() > 128 * 1024) {
        throw const FormatException('Текст должен быть не больше 128 КиБ');
      }
      final text = utf8.decode(await file.readAsBytes());
      final parsed = await content.parseLyrics(
        text: text,
        format: file.name.split('.').last.toLowerCase(),
      );
      if (mounted) {
        setState(() {
          _lyrics = parsed;
          _clearLyrics = false;
        });
      }
    } catch (error) {
      if (mounted) setState(() => _outcome = userErrorMessage(error));
    } finally {
      if (mounted) setState(() => _mediaBusy = false);
    }
  }

  Future<void> _requestClose() async {
    if (!_hasChanges || _attempt != null) {
      if (mounted) Navigator.of(context).pop();
      return;
    }
    final discard = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Отменить изменения?'),
        content: const Text('Несохранённые данные композиции будут потеряны.'),
        actions: [
          ObsidianButton(
            variant: ObsidianButtonVariant.subtle,
            onPressed: () => Navigator.of(dialogContext).pop(false),
            label: 'Продолжить редактирование',
          ),
          ObsidianButton(
            variant: ObsidianButtonVariant.secondary,
            onPressed: () => Navigator.of(dialogContext).pop(true),
            label: 'Отменить изменения',
          ),
        ],
      ),
    );
    if (!mounted || discard != true) return;
    setState(() => _allowPop = true);
    Navigator.of(context).pop();
  }

  Future<void> _save() async {
    if (_saving || _rejected || !canEditLocalVersioned(widget.backend)) return;
    _form.markAllAsTouched();
    if (_form.invalid) {
      setState(() => _outcome = 'Исправьте ошибки в полях перед сохранением.');
      return;
    }
    if (_attempt == null && !_hasChanges) {
      setState(() => _outcome = 'Нет изменений для сохранения.');
      return;
    }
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
      final values = KiyoraMetadataFields.values(_form);
      String? change(String name) =>
          values[name] == _baseline[name] ? null : values[name];
      int? number(String name) {
        final value = change(name);
        return value == null
            ? null
            : value.trim().isEmpty
            ? 0
            : int.parse(value);
      }

      _operationId = await api.newOperationId();
      b.presentCommandLocally(_operationId!);
      _attempt = edits.MetadataEdit(
        expectedRevision: _revision,
        title: change('title'),
        artist: change('artist'),
        album: change('album'),
        albumArtist: change('albumArtist'),
        year: number('year'),
        genre: change('genre'),
        trackNumber: number('trackNumber'),
        trackTotal: number('trackTotal'),
        discNumber: number('discNumber'),
        composer: change('composer'),
        comment: change('comment'),
        copyright: change('copyright'),
        publisher: change('publisher'),
        language: change('language'),
        artwork: _artwork,
        clearArtwork: _clearArtwork,
        lyrics: _lyrics,
        clearLyrics: _clearLyrics,
      );
      final result = await edits.editMetadata(
        sessionId: b.sessionId,
        operationId: _operationId!,
        trackId: widget.track.id,
        edit: _attempt!,
        operation: op,
      );
      b.commandResults.value = result;
      if (mounted) {
        setState(() {
          _outcome = commandMessage(result);
          _rejected = result.state == edits.CommandState.rejected;
        });
      }
    }, localErrorFeedback: true);
    if (mounted) {
      setState(() {
        _saving = false;
        _outcome ??= b.error == null ? null : userErrorMessage(b.error);
      });
    }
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
      setState(() {
        _adoptDetail(latest, force: true);
        if (_operationId case final previous?) {
          b.releaseLocalCommand(previous);
        }
        _operationId = null;
        _attempt = null;
        _rejected = false;
        _outcome = 'Данные обновлены. Внесите изменения и сохраните.';
      });
    }, localErrorFeedback: true);
    if (mounted) {
      setState(() {
        _saving = false;
        if (b.error != null) _outcome = userErrorMessage(b.error);
      });
    }
  }

  @override
  void dispose() {
    widget.backend.commandResults.removeListener(_commandUpdated);
    if (_operationId case final previous?) {
      widget.backend.releaseLocalCommand(previous);
    }
    _form.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: _allowPop || !_hasChanges || _attempt != null,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop && !_saving && !_mediaBusy) unawaited(_requestClose());
    },
    child: AlertDialog(
      title: const Text('Данные композиции'),
      content: SizedBox(
        width: 640,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.7,
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_loadingDetail) const LinearProgressIndicator(),
                if (_staleInitialRevision)
                  const Text(
                    'Данные могли измениться после загрузки медиатеки. При конфликте будет предложено получить актуальную версию.',
                  ),
                MetadataFieldsForm(form: _form, enabled: _canEdit),
                const SizedBox(height: KiyoraMetrics.space16),
                Text('Обложка', style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: KiyoraMetrics.space8),
                if (_artwork != null)
                  Image.memory(
                    _artwork!,
                    width: 112,
                    height: 112,
                    fit: BoxFit.cover,
                    cacheWidth: 224,
                    errorBuilder: (_, _, _) =>
                        const Text('Файл обложки повреждён'),
                  )
                else if (!_clearArtwork && _detail != null)
                  MusicArtwork(
                    sessionId: _sessionId ?? '',
                    trackId: widget.track.id,
                    digest: _detail!.metadata.artworkDigest,
                    artist: _detail!.metadata.artist,
                    album: _detail!.metadata.album,
                    size: 112,
                  )
                else
                  Text(_clearArtwork ? 'Обложка будет удалена' : 'Обложки нет'),
                const SizedBox(height: KiyoraMetrics.space8),
                Wrap(
                  spacing: KiyoraMetrics.space8,
                  runSpacing: KiyoraMetrics.space8,
                  children: [
                    ObsidianButton(
                      label: 'Заменить обложку',
                      icon: Icons.image_outlined,
                      onPressed: _canEdit ? _selectArtwork : null,
                    ),
                    ObsidianButton(
                      label: 'Удалить обложку',
                      icon: Icons.delete_outline,
                      variant: ObsidianButtonVariant.subtle,
                      onPressed: _canEdit
                          ? () => setState(() {
                              _artwork = null;
                              _clearArtwork = true;
                            })
                          : null,
                    ),
                    if (_artwork != null || _clearArtwork)
                      ObsidianButton(
                        label: 'Отменить изменение обложки',
                        variant: ObsidianButtonVariant.subtle,
                        onPressed: _canEdit
                            ? () => setState(() {
                                _artwork = null;
                                _clearArtwork = false;
                              })
                            : null,
                      ),
                  ],
                ),
                const SizedBox(height: KiyoraMetrics.space20),
                Text(
                  'Текст песни',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: KiyoraMetrics.space8),
                Text(
                  _clearLyrics
                      ? 'Текст будет удалён'
                      : _lyrics != null
                      ? 'Подготовлено строк: ${_lyrics!.lines.length}'
                      : _detail?.metadata.lyricsDigest != null
                      ? 'Встроенный текст сохранён'
                      : 'Встроенного текста нет',
                ),
                const SizedBox(height: KiyoraMetrics.space8),
                Wrap(
                  spacing: KiyoraMetrics.space8,
                  runSpacing: KiyoraMetrics.space8,
                  children: [
                    ObsidianButton(
                      label: 'Загрузить LRC / SRT / VTT / TXT',
                      icon: Icons.upload_file,
                      onPressed: _canEdit ? _selectLyrics : null,
                    ),
                    ObsidianButton(
                      label: 'Удалить текст',
                      icon: Icons.delete_outline,
                      variant: ObsidianButtonVariant.subtle,
                      onPressed: _canEdit
                          ? () => setState(() {
                              _lyrics = null;
                              _clearLyrics = true;
                            })
                          : null,
                    ),
                    if (_lyrics != null || _clearLyrics)
                      ObsidianButton(
                        label: 'Отменить изменение текста',
                        variant: ObsidianButtonVariant.subtle,
                        onPressed: _canEdit
                            ? () => setState(() {
                                _lyrics = null;
                                _clearLyrics = false;
                              })
                            : null,
                      ),
                  ],
                ),
                if (_saving || _mediaBusy) const LinearProgressIndicator(),
                if (_outcome != null)
                  Padding(
                    padding: const EdgeInsets.only(top: KiyoraMetrics.space16),
                    child: Text(_outcome!),
                  ),
              ],
            ),
          ),
        ),
      ),
      actions: [
        if (_rejected)
          ObsidianButton(
            label: 'Загрузить актуальные данные',
            icon: Icons.refresh,
            onPressed: _saving || widget.backend.busy ? null : _reload,
          ),
        ObsidianButton(
          label: 'Закрыть',
          variant: ObsidianButtonVariant.subtle,
          onPressed: _saving || _mediaBusy ? null : _requestClose,
        ),
        ObsidianButton(
          label: _attempt == null ? 'Сохранить' : 'Проверить результат',
          variant: ObsidianButtonVariant.primary,
          onPressed:
              _saving || _rejected || !canEditLocalVersioned(widget.backend)
              ? null
              : _save,
        ),
      ],
    ),
  );
}
