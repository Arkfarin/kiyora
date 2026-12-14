import 'dart:async';
import 'dart:convert';

import 'package:kiyora_ui/kiyora_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:reactive_forms/reactive_forms.dart';

/// The supported metadata subset shared by editing, import and bulk import.
/// Fields not represented by the Rust MetadataEdit contract are deliberately
/// excluded until the native model can store them faithfully.
class MetadataFieldSpec {
  const MetadataFieldSpec(this.key, this.label, {this.number = false});
  final String key, label;
  final bool number;
}

class MetadataFieldSection {
  const MetadataFieldSection(this.title, this.fields);
  final String title;
  final List<MetadataFieldSpec> fields;
}

abstract final class KiyoraMetadataFields {
  static const sections = <MetadataFieldSection>[
    MetadataFieldSection('Основное', [
      MetadataFieldSpec('title', 'Название'),
      MetadataFieldSpec('artist', 'Исполнители'),
      MetadataFieldSpec('album', 'Альбом'),
    ]),
    MetadataFieldSection('Альбом и издание', [
      MetadataFieldSpec('albumArtist', 'Исполнитель альбома'),
      MetadataFieldSpec('genre', 'Жанр'),
      MetadataFieldSpec('year', 'Год', number: true),
      MetadataFieldSpec('discNumber', 'Номер диска', number: true),
      MetadataFieldSpec('trackNumber', 'Номер трека', number: true),
      MetadataFieldSpec('trackTotal', 'Всего треков в альбоме', number: true),
    ]),
    MetadataFieldSection('Авторы и права', [
      MetadataFieldSpec('composer', 'Композитор'),
      MetadataFieldSpec('copyright', 'Авторские права'),
      MetadataFieldSpec('publisher', 'Издатель'),
    ]),
    MetadataFieldSection('Дополнительные сведения', [
      MetadataFieldSpec('language', 'Язык'),
      MetadataFieldSpec('comment', 'Комментарий'),
    ]),
  ];

  static Iterable<MetadataFieldSpec> get all =>
      sections.expand((section) => section.fields);

  static FormGroup createForm(Map<String, String> initial) => FormGroup({
    for (final field in all)
      field.key: FormControl<String>(
        value: initial[field.key] ?? '',
        validators: [
          Validators.delegate((control) {
            final text = control.value as String? ?? '';
            if (utf8.encode(text).length > 4096 || text.contains('\u0000')) {
              return {
                'metadata':
                    'Поле слишком длинное или содержит недопустимый символ',
              };
            }
            if (field.key == 'title' && text.trim().isEmpty) {
              return {'metadata': 'Введите название композиции'};
            }
            if (field.number && text.trim().isNotEmpty) {
              final number = int.tryParse(text);
              if (number == null || number < 0 || number > 4294967295) {
                return {'metadata': 'Введите целое число от 0 до 4294967295'};
              }
            }
            return null;
          }),
        ],
      ),
  });

  static Map<String, String> values(FormGroup form) => {
    for (final field in all)
      field.key: (form.control(field.key).value as String?) ?? '',
  };

  static void update(FormGroup form, Map<String, String> values) {
    for (final field in all) {
      final control = form.control(field.key) as FormControl<String>;
      final next = values[field.key] ?? '';
      if (control.value != next) control.updateValue(next);
    }
  }
}

/// Native keyboard/focus/editing backed by reactive_forms validation. The
/// control is the source of truth, and only a real external value change moves
/// a cursor, avoiding reset-on-every-keystroke in long metadata forms.
class MetadataFieldsForm extends StatelessWidget {
  const MetadataFieldsForm({
    super.key,
    required this.form,
    required this.enabled,
    this.keyPrefix,
    this.onChanged,
    this.originalValues,
  });

  final FormGroup form;
  final bool enabled;
  final String? keyPrefix;
  final void Function(String key, String value)? onChanged;
  final Map<String, String>? originalValues;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final width = constraints.maxWidth >= 600
          ? (constraints.maxWidth - KiyoraMetrics.space16) / 2
          : constraints.maxWidth;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final section in KiyoraMetadataFields.sections) ...[
            const SizedBox(height: KiyoraMetrics.space12),
            Text(section.title, style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: KiyoraMetrics.space12),
            Wrap(
              spacing: KiyoraMetrics.space16,
              runSpacing: KiyoraMetrics.space16,
              children: [
                for (final field in section.fields)
                  SizedBox(
                    width: width,
                    child: ReactiveFormField<String, String>(
                      formControl:
                          form.control(field.key) as FormControl<String>,
                      validationMessages: {
                        'metadata': (error) => error.toString(),
                      },
                      builder: (state) => _ReactiveMetadataInput(
                        fieldKey: keyPrefix == null
                            ? null
                            : ValueKey('$keyPrefix-${field.key}'),
                        control: form.control(field.key) as FormControl<String>,
                        label: field.label,
                        keyboardType: field.number
                            ? TextInputType.number
                            : TextInputType.text,
                        error: state.errorText,
                        enabled: enabled,
                        onChanged: (value) {
                          state.didChange(value);
                          onChanged?.call(field.key, value);
                        },
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ],
      );
    },
  );
}

class _ReactiveMetadataInput extends StatefulWidget {
  const _ReactiveMetadataInput({
    this.fieldKey,
    required this.control,
    required this.label,
    required this.keyboardType,
    required this.error,
    required this.enabled,
    required this.onChanged,
  });

  final Key? fieldKey;
  final FormControl<String> control;
  final String label;
  final TextInputType keyboardType;
  final String? error;
  final bool enabled;
  final ValueChanged<String> onChanged;

  @override
  State<_ReactiveMetadataInput> createState() => _ReactiveMetadataInputState();
}

class _ReactiveMetadataInputState extends State<_ReactiveMetadataInput> {
  late final _controller = TextEditingController(
    text: widget.control.value ?? '',
  );
  late final _focusNode = FocusNode();
  StreamSubscription<String?>? _subscription;

  @override
  void initState() {
    super.initState();
    _subscription = widget.control.valueChanges.listen(_sync);
  }

  void _sync(String? next) {
    final value = next ?? '';
    if (value == _controller.text) return;
    final position = _controller.selection.baseOffset;
    _controller.value = TextEditingValue(
      text: value,
      selection: TextSelection.collapsed(
        offset: position < 0 ? value.length : position.clamp(0, value.length),
      ),
    );
  }

  @override
  void didUpdateWidget(covariant _ReactiveMetadataInput oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.control, widget.control)) {
      unawaited(_subscription?.cancel());
      _subscription = widget.control.valueChanges.listen(_sync);
    }
    _sync(widget.control.value);
  }

  @override
  void dispose() {
    unawaited(_subscription?.cancel());
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ObsidianField(
    key: widget.fieldKey,
    label: widget.label,
    controller: _controller,
    focusNode: _focusNode,
    keyboardType: widget.keyboardType,
    error: widget.error,
    enabled: widget.enabled,
    onChanged: widget.onChanged,
  );
}
