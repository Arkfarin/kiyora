import 'package:kiyora_ui/kiyora_ui.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/bridge/generated/api/content.dart' as content;
import '../../core/notifications/user_error.dart';
import '../../core/state/sync_capabilities.dart';
import 'import_draft.dart';
import 'import_selection.dart';

/// Every duplicate decision names a concrete existing track and its current
/// revision. The native reducer checks that revision again before updating.
class ImportDuplicateDialog extends StatefulWidget {
  const ImportDuplicateDialog({
    super.key,
    required this.selection,
    required this.draft,
  });

  final ImportSelection selection;
  final ImportDraft draft;

  @override
  State<ImportDuplicateDialog> createState() => _ImportDuplicateDialogState();
}

class _ImportDuplicateDialogState extends State<ImportDuplicateDialog> {
  late Future<List<content.TrackDetail?>> _candidates;
  String? _target;
  bool _submitting = false;
  String? _failure;

  bool get _sameSession =>
      widget.selection.backend.session?.sessionId == widget.selection.sessionId;

  bool _canApply(DuplicateDecision decision) =>
      !_submitting &&
      _sameSession &&
      widget.draft.review != null &&
      widget.draft.duplicateDecision == null &&
      (decision == DuplicateDecision.updateMetadata
          ? canEditLocalVersioned(widget.selection.backend)
          : canWriteSharedLibrary(widget.selection.backend));

  @override
  void initState() {
    super.initState();
    _load();
  }

  void _load() {
    final review = widget.draft.review;
    final ids = {
      ...?review?.duplicateTrackIds,
      ...?review?.possibleDuplicateTrackIds,
    };
    _target ??= ids.isEmpty ? null : ids.first;
    _candidates = Future.wait(
      ids.map(
        (id) =>
            content.track(sessionId: widget.selection.sessionId, trackId: id),
      ),
    );
  }

  Future<void> _apply(DuplicateDecision decision, String target) async {
    if (!_canApply(decision)) return;
    final backend = widget.selection.backend;
    final previousError = backend.error;
    setState(() {
      _submitting = true;
      _failure = null;
    });
    try {
      await widget.selection.resolveDuplicate(
        widget.draft,
        decision: decision,
        trackId: target,
      );
      if (!mounted) return;
      // The backend reports failures without throwing. Close only when the
      // exact decision is durably recorded; uncertain native replies then
      // belong to the draft's existing retry flow.
      final draft = widget.draft;
      if (draft.duplicateDecision == decision &&
          draft.duplicateTrackId == target &&
          draft.duplicateOperationId != null &&
          draft.duplicateExpectedRevision != null) {
        if (ModalRoute.of(context)?.isCurrent == true) {
          Navigator.of(context).pop();
        }
      } else {
        final error = backend.error;
        setState(
          () => _failure = error != null && !identical(error, previousError)
              ? userErrorMessage(error)
              : 'Не удалось сохранить решение. Повторите попытку.',
        );
      }
    } finally {
      if (mounted) {
        setState(() => _submitting = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.selection.backend,
    builder: (context, _) => PopScope(
      canPop: !_submitting,
      child: Dialog(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 540),
          child: Padding(
            padding: const EdgeInsets.all(KiyoraMetrics.space24),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Дубликат в медиатеке',
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  const SizedBox(height: KiyoraMetrics.space12),
                  const Text('Выберите существующий трек для изменения.'),
                  const SizedBox(height: KiyoraMetrics.space16),
                  FutureBuilder<List<content.TrackDetail?>>(
                    future: _candidates,
                    builder: (context, snapshot) {
                      if (snapshot.hasError) {
                        return ObsidianButton(
                          label: 'Повторить поиск треков',
                          icon: Icons.refresh_outlined,
                          onPressed: () => setState(_load),
                        );
                      }
                      if (!snapshot.hasData) {
                        return const LinearProgressIndicator();
                      }
                      final tracks = snapshot.data!
                          .whereType<content.TrackDetail>()
                          .toList();
                      if (tracks.isEmpty) {
                        return const Text(
                          'Найденные треки уже удалены из медиатеки.',
                        );
                      }
                      final values = <String, String>{
                        for (final track in tracks)
                          track.id:
                              '${track.metadata.title} — ${track.metadata.artist} '
                              '(${track.id.substring(0, track.id.length.clamp(0, 8))})',
                      };
                      final selected = values.containsKey(_target)
                          ? _target!
                          : tracks.first.id;
                      final canUpdate = _canApply(
                        DuplicateDecision.updateMetadata,
                      );
                      final canReplace = _canApply(
                        DuplicateDecision.replaceMedia,
                      );
                      return Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          ObsidianSelect<String>(
                            label: 'Существующий трек',
                            value: selected,
                            options: values,
                            onChanged: _submitting
                                ? null
                                : (id) => setState(() => _target = id),
                          ),
                          const SizedBox(height: KiyoraMetrics.space20),
                          const Text(
                            'Обновление полей сохранит текущий аудиофайл, обложку и текст песни. Изменения можно поставить в локальную очередь без сети.',
                          ),
                          const SizedBox(height: KiyoraMetrics.space8),
                          ObsidianButton(
                            label: 'Обновить метаданные',
                            icon: Icons.edit_note_outlined,
                            onPressed: canUpdate
                                ? () => _apply(
                                    DuplicateDecision.updateMetadata,
                                    selected,
                                  )
                                : null,
                          ),
                          const SizedBox(height: KiyoraMetrics.space20),
                          const Text(
                            'Замена отправит выбранный аудиофайл в Vault и создаст новую версию источника. Предыдущий файл сохранится в истории. Требуется подключение к Vault.',
                          ),
                          const SizedBox(height: KiyoraMetrics.space8),
                          ObsidianButton(
                            label: 'Подтвердить замену аудиофайла',
                            icon: Icons.sync_alt_outlined,
                            variant: ObsidianButtonVariant.destructive,
                            onPressed: canReplace
                                ? () => _apply(
                                    DuplicateDecision.replaceMedia,
                                    selected,
                                  )
                                : null,
                          ),
                        ],
                      );
                    },
                  ),
                  if (_failure != null) ...[
                    const SizedBox(height: KiyoraMetrics.space12),
                    Text(
                      _failure!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                    ObsidianButton(
                      label: 'Повторить поиск треков',
                      icon: Icons.refresh_outlined,
                      onPressed: _submitting || !_sameSession
                          ? null
                          : () => setState(() {
                              _failure = null;
                              _load();
                            }),
                    ),
                  ],
                  const SizedBox(height: KiyoraMetrics.space16),
                  Align(
                    alignment: Alignment.centerRight,
                    child: ObsidianButton(
                      label: 'Назад',
                      variant: ObsidianButtonVariant.subtle,
                      onPressed: _submitting
                          ? null
                          : () => Navigator.of(context).pop(),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}
