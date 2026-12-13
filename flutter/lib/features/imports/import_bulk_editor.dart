import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:kiyora_ui/kiyora_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'import_draft.dart';
import 'import_selection.dart';

/// Applies only explicitly enabled fields. Empty values clear the field;
/// unchecked values are left untouched on every selected track.
class ImportBulkEditor extends StatefulWidget {
  const ImportBulkEditor({
    super.key,
    required this.selection,
    required this.drafts,
  });

  final ImportSelection selection;
  final List<ImportDraft> drafts;

  @override
  State<ImportBulkEditor> createState() => _ImportBulkEditorState();
}

class _ImportBulkEditorState extends State<ImportBulkEditor> {
  static const fields = <String, String>{
    'title': 'Название',
    'artist': 'Исполнители',
    'album': 'Альбом',
    'albumArtist': 'Исполнитель альбома',
    'genre': 'Жанр',
    'year': 'Год',
    'discNumber': 'Номер диска',
    'trackNumber': 'Номер композиции',
    'trackTotal': 'Всего треков в альбоме',
    'composer': 'Композитор',
    'copyright': 'Авторские права',
    'publisher': 'Издатель',
    'language': 'Язык',
    'comment': 'Комментарий',
  };
  final _enabled = <String>{};
  final _inputs = <String, TextEditingController>{};
  bool _loadingCover = false;

  bool get _canEdit =>
      !_loadingCover &&
      !widget.selection.backend.busy &&
      widget.selection.backend.session?.sessionId == widget.selection.sessionId;

  @override
  void initState() {
    super.initState();
    for (final key in fields.keys) {
      _inputs[key] = TextEditingController();
    }
  }

  @override
  void dispose() {
    for (final input in _inputs.values) {
      input.dispose();
    }
    super.dispose();
  }

  void _apply() {
    if (_enabled.isEmpty || !_canEdit) return;
    final changes = {for (final key in _enabled) key: _inputs[key]!.text};
    widget.selection.updateMany(widget.drafts, (draft) {
      draft.fields.addAll(changes);
    });
    Navigator.of(context).pop();
  }

  Future<void> _setCover() async {
    if (!_canEdit) return;
    setState(() => _loadingCover = true);
    try {
      await widget.selection.loadArtworkMany(widget.drafts, () async {
        final file = await openFile(
          acceptedTypeGroups: [
            const XTypeGroup(
              label: 'Обложка',
              extensions: ['png', 'jpg', 'jpeg', 'webp'],
            ),
          ],
        );
        if (file == null) return null;
        if (await file.length() > 8 * 1024 * 1024) {
          throw const FormatException('Обложка должна быть не больше 8 МиБ');
        }
        return Uint8List.fromList(await file.readAsBytes());
      });
    } finally {
      if (mounted) setState(() => _loadingCover = false);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.selection.backend,
    builder: (context, _) => PopScope(
      canPop: !_loadingCover,
      child: Dialog(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 600, maxHeight: 720),
          child: Padding(
            padding: const EdgeInsets.all(KiyoraMetrics.space24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Массовое редактирование',
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                const SizedBox(height: KiyoraMetrics.space8),
                Text(
                  'Выбрано композиций: ${widget.drafts.length}. Отметьте поля, которые нужно изменить.',
                ),
                const SizedBox(height: KiyoraMetrics.space16),
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: fields.length,
                    itemBuilder: (context, index) {
                      final field = fields.entries.elementAt(index);
                      return Padding(
                        padding: const EdgeInsets.only(
                          bottom: KiyoraMetrics.space12,
                        ),
                        child: Row(
                          children: [
                            Checkbox(
                              value: _enabled.contains(field.key),
                              onChanged: (value) => setState(() {
                                if (value == true) {
                                  _enabled.add(field.key);
                                } else {
                                  _enabled.remove(field.key);
                                }
                              }),
                            ),
                            Expanded(
                              child: ObsidianField(
                                label: field.value,
                                controller: _inputs[field.key],
                                enabled: _enabled.contains(field.key),
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
                const SizedBox(height: KiyoraMetrics.space12),
                ObsidianButton(
                  label: 'Установить общую обложку',
                  icon: Icons.image_outlined,
                  loading: _loadingCover,
                  onPressed: _canEdit ? _setCover : null,
                ),
                const SizedBox(height: KiyoraMetrics.space16),
                Align(
                  alignment: Alignment.centerRight,
                  child: Wrap(
                    alignment: WrapAlignment.end,
                    spacing: KiyoraMetrics.space8,
                    runSpacing: KiyoraMetrics.space8,
                    children: [
                      ObsidianButton(
                        label: 'Закрыть',
                        variant: ObsidianButtonVariant.subtle,
                        onPressed: _loadingCover
                            ? null
                            : () => Navigator.of(context).pop(),
                      ),
                      ObsidianButton(
                        label: 'Применить',
                        variant: ObsidianButtonVariant.primary,
                        onPressed: _enabled.isEmpty || !_canEdit
                            ? null
                            : _apply,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}
