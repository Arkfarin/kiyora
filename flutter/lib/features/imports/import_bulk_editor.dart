import 'dart:convert';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:kiyora_ui/kiyora_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:reactive_forms/reactive_forms.dart';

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
  static const _numbers = {'year', 'discNumber', 'trackNumber', 'trackTotal'};
  late final _form = FormGroup({
    for (final key in fields.keys)
      key: FormControl<String>(
        value: '',
        disabled: true,
        validators: [
          Validators.delegate((control) {
            final text = control.value as String? ?? '';
            if (utf8.encode(text).length > 4096 || text.contains('\u0000')) {
              return {
                'importField':
                    'Поле слишком длинное или содержит недопустимый символ',
              };
            }
            if (_numbers.contains(key) && text.trim().isNotEmpty) {
              final number = int.tryParse(text);
              if (number == null || number < 0 || number > 4294967295) {
                return {
                  'importField': 'Введите целое число от 0 до 4294967295',
                };
              }
            }
            return null;
          }),
        ],
      ),
  });
  bool _loadingCover = false;

  bool get _canEdit =>
      !_loadingCover &&
      !widget.selection.backend.busy &&
      widget.selection.backend.session?.sessionId == widget.selection.sessionId;
  bool get _hasEdits => _form.controls.values.any((control) => control.enabled);

  @override
  void dispose() {
    _form.dispose();
    super.dispose();
  }

  void _apply() {
    if (!_hasEdits || !_canEdit) return;
    _form.markAllAsTouched();
    if (_form.invalid) return;
    final changes = <String, String>{
      for (final entry in _form.controls.entries)
        if (entry.value.enabled)
          entry.key:
              _numbers.contains(entry.key) &&
                  (entry.value.value as String? ?? '').trim().isEmpty
              ? '0'
              : entry.value.value as String? ?? '',
    };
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
                      final control =
                          _form.control(field.key) as FormControl<String>;
                      return Padding(
                        padding: const EdgeInsets.only(
                          bottom: KiyoraMetrics.space12,
                        ),
                        child: Row(
                          children: [
                            Checkbox(
                              key: ValueKey('bulk-${field.key}-enabled'),
                              value: control.enabled,
                              onChanged: !_canEdit
                                  ? null
                                  : (value) => setState(() {
                                      if (value == true) {
                                        control.markAsEnabled();
                                      } else {
                                        control.markAsDisabled();
                                      }
                                    }),
                            ),
                            Expanded(
                              child: ReactiveFormField<String, String>(
                                formControl: control,
                                validationMessages: {
                                  'importField': (error) => error.toString(),
                                },
                                builder: (state) => _ObsidianFormInput(
                                  label: field.value,
                                  value: state.value ?? '',
                                  enabled: control.enabled && _canEdit,
                                  onChanged: state.didChange,
                                  error: state.errorText,
                                ),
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
                        onPressed: !_hasEdits || !_canEdit ? null : _apply,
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

// The controller is only an adapter for the mounted Obsidian text field.
// Unmounted and disabled fields retain their values in the FormGroup.
class _ObsidianFormInput extends StatefulWidget {
  const _ObsidianFormInput({
    required this.label,
    required this.value,
    required this.enabled,
    required this.onChanged,
    this.error,
  });

  final String label, value;
  final bool enabled;
  final ValueChanged<String> onChanged;
  final String? error;

  @override
  State<_ObsidianFormInput> createState() => _ObsidianFormInputState();
}

class _ObsidianFormInputState extends State<_ObsidianFormInput> {
  late final _input = TextEditingController(text: widget.value);

  @override
  void didUpdateWidget(covariant _ObsidianFormInput oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.value == oldWidget.value || _input.text == widget.value) return;
    _input.value = TextEditingValue(
      text: widget.value,
      selection: TextSelection.collapsed(offset: widget.value.length),
    );
  }

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ObsidianField(
    label: widget.label,
    controller: _input,
    enabled: widget.enabled,
    error: widget.error,
    onChanged: widget.onChanged,
  );
}
