import 'package:kiyora_ui/kiyora_ui.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/bridge/generated/api/content.dart' as content;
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

  @override
  void initState() {
    super.initState();
    _load();
  }

  void _load() {
    final review = widget.draft.review!;
    final ids = {
      ...review.duplicateTrackIds,
      ...review.possibleDuplicateTrackIds,
    };
    _target ??= ids.isEmpty ? null : ids.first;
    _candidates = Future.wait(
      ids.map(
        (id) =>
            content.track(sessionId: widget.selection.sessionId, trackId: id),
      ),
    );
  }

  Future<void> _apply(DuplicateDecision decision) async {
    if (_submitting || _target == null) return;
    setState(() => _submitting = true);
    try {
      await widget.selection.resolveDuplicate(
        widget.draft,
        decision: decision,
        trackId: _target!,
      );
    } finally {
      if (mounted) {
        setState(() => _submitting = false);
        Navigator.of(context).pop();
      }
    }
  }

  @override
  Widget build(BuildContext context) => Dialog(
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
                  final canUpdate =
                      canEditLocalVersioned(widget.selection.backend) &&
                      !_submitting;
                  final canReplace =
                      canWriteSharedLibrary(widget.selection.backend) &&
                      !_submitting;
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
                            ? () => _apply(DuplicateDecision.updateMetadata)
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
                            ? () => _apply(DuplicateDecision.replaceMedia)
                            : null,
                      ),
                    ],
                  );
                },
              ),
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
  );
}
