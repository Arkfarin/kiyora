import 'dart:convert';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora_ui/kiyora_ui.dart';

import '../library/track_actions.dart';
import 'import_draft.dart';
import 'import_duplicate_dialog.dart';
import 'import_selection.dart';

/// Form values live in the session draft, including while this widget is absent.
/// Controllers and focus belong to one mounted editor, never to a parent list.
class ImportEditor extends StatefulWidget {
  const ImportEditor({
    super.key,
    required this.selection,
    required this.draft,
    this.selected = false,
    this.onSelected,
  });
  final ImportSelection selection;
  final ImportDraft draft;
  final bool selected;
  final ValueChanged<bool>? onSelected;

  @override
  State<ImportEditor> createState() => _ImportEditorState();
}

class _ImportEditorState extends State<ImportEditor> {
  static const fieldLabels = <String, String>{
    'title': 'Название',
    'artist': 'Исполнители',
    'album': 'Альбом',
    'albumArtist': 'Исполнитель альбома',
    'year': 'Год',
    'genre': 'Жанр',
    'trackNumber': 'Номер трека',
    'trackTotal': 'Всего треков в альбоме',
    'discNumber': 'Номер диска',
    'composer': 'Композитор',
    'comment': 'Комментарий',
    'copyright': 'Авторские права',
    'publisher': 'Издатель',
    'language': 'Язык',
  };

  final Map<String, TextEditingController> _controllers = {};
  final Map<String, FocusNode> _focusNodes = {};
  ImportSelection get selection => widget.selection;
  ImportDraft get draft => widget.draft;

  @override
  void initState() {
    super.initState();
    for (final field in fieldLabels.keys) {
      _controllers[field] = TextEditingController(
        text: draft.fields[field] ?? '',
      );
      _focusNodes[field] = FocusNode();
    }
    draft.addListener(_syncFromDraft);
  }

  /// Bulk edits or a refreshed preview can change a draft from outside this
  /// editor. Keep the caret intact on regular typing; only update changed text.
  void _syncFromDraft() {
    for (final field in fieldLabels.keys) {
      final controller = _controllers[field]!;
      final value = draft.fields[field] ?? '';
      if (controller.text == value) continue;
      controller.value = TextEditingValue(
        text: value,
        selection: TextSelection.collapsed(offset: value.length),
      );
    }
  }

  @override
  void didUpdateWidget(covariant ImportEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.draft, draft)) {
      oldWidget.draft.removeListener(_syncFromDraft);
      draft.addListener(_syncFromDraft);
      _syncFromDraft();
    }
  }

  @override
  void dispose() {
    draft.removeListener(_syncFromDraft);
    for (final controller in _controllers.values) {
      controller.dispose();
    }
    for (final focus in _focusNodes.values) {
      focus.dispose();
    }
    super.dispose();
  }

  bool get editable => !selection.backend.busy && !draft.locked;
  void change(void Function(ImportDraft) update) =>
      selection.update(draft, update);

  Future<void> _artwork() => selection.loadArtwork(draft, () async {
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
    return file.readAsBytes();
  });

  Future<void> _lyrics() => selection.loadLyrics(draft, () async {
    final file = await openFile(
      acceptedTypeGroups: [
        const XTypeGroup(
          label: 'Текст песни',
          extensions: ['lrc', 'srt', 'vtt', 'txt'],
        ),
      ],
    );
    if (file == null) return null;
    if (await file.length() > 128 * 1024) {
      throw const FormatException('Текст должен быть не больше 128 КиБ');
    }
    final bytes = await file.readAsBytes();
    return (
      text: utf8.decode(bytes),
      format: file.name.split('.').last.toLowerCase(),
    );
  });

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: draft,
    builder: (context, _) => _buildEditor(context),
  );

  Widget _buildEditor(BuildContext context) {
    final preview = draft.preview;
    final cover = draft.clearArtwork
        ? null
        : draft.artwork ?? preview?.artwork?.bytes;
    final busy = selection.backend.busy;
    if (draft.applied) {
      return ListTile(
        leading: const Icon(Icons.check_circle_outline),
        title: Text(draft.fields['title'] ?? draft.filename),
        subtitle: const Text('Импорт подтверждён'),
        trailing: IconButton(
          tooltip: 'Убрать из черновиков',
          onPressed: busy ? null : () => selection.discard(draft),
          icon: const Icon(Icons.close),
        ),
      );
    }
    return ExpansionTile(
      key: ValueKey('import-editor-${draft.id}'),
      initiallyExpanded: draft.editorExpanded,
      onExpansionChanged: (expanded) => draft.editorExpanded = expanded,
      leading: widget.onSelected == null || draft.locked
          ? const Icon(Icons.music_note_outlined)
          : Checkbox(
              value: widget.selected,
              onChanged: (value) => widget.onSelected?.call(value ?? false),
              semanticLabel:
                  'Выбрать ${draft.filename} для массового изменения',
            ),
      title: Text(
        draft.fields['title']?.trim().isNotEmpty == true
            ? draft.fields['title']!
            : draft.filename,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Text(
        draft.applied
            ? 'Импорт подтверждён'
            : draft.review != null
            ? 'Требуется решение о дубликате'
            : draft.command != null
            ? commandMessage(draft.command!)
            : draft.locked
            ? 'Результат отправки пока не подтверждён'
            : draft.preparationError != null
            ? 'Ошибка подготовки: ${draft.preparationError}'
            : 'Черновик · ${draft.filename}',
      ),
      tilePadding: const EdgeInsets.symmetric(
        horizontal: KiyoraMetrics.space16,
      ),
      childrenPadding: const EdgeInsets.fromLTRB(
        KiyoraMetrics.space16,
        0,
        KiyoraMetrics.space16,
        KiyoraMetrics.space16,
      ),
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (draft.locked && !draft.applied)
          const Padding(
            padding: EdgeInsets.only(bottom: KiyoraMetrics.space12),
            child: Text(
              'Редактирование заблокировано после начала отправки. Повтор использует сохранённые данные. Отмена ожидания не отменяет уже принятый импорт.',
            ),
          ),
        if (draft.recoveredWithoutRequest)
          const Text(
            'Найден подготовленный файл без локального запроса. Можно проверить состояние и продолжить операцию из журнала; изменить данные здесь нельзя.',
          ),
        if (preview != null) ...[
          Text(
            '${preview.metadata.codec.toUpperCase()} · '
            '${(preview.sizeBytes.toDouble() / (1024 * 1024)).toStringAsFixed(1)} МиБ',
          ),
          for (final warning in preview.warnings) Text(warning),
        ],
        if (draft.fields.isNotEmpty) ...[
          const SizedBox(height: KiyoraMetrics.space16),
          Text('Метаданные', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: KiyoraMetrics.space12),
          LayoutBuilder(
            builder: (context, constraints) {
              final width = constraints.maxWidth >= 600
                  ? (constraints.maxWidth - 16) / 2
                  : constraints.maxWidth;
              return Wrap(
                spacing: KiyoraMetrics.space16,
                runSpacing: KiyoraMetrics.space16,
                children: [
                  for (final field in fieldLabels.entries)
                    SizedBox(
                      width: width,
                      child: ObsidianField(
                        key: ValueKey('import-${draft.id}-${field.key}'),
                        controller: _controllers[field.key],
                        focusNode: _focusNodes[field.key],
                        enabled: editable,
                        label: field.value,
                        keyboardType:
                            const {
                              'year',
                              'trackNumber',
                              'trackTotal',
                              'discNumber',
                            }.contains(field.key)
                            ? TextInputType.number
                            : TextInputType.text,
                        onChanged: (value) =>
                            change((d) => d.fields[field.key] = value),
                      ),
                    ),
                ],
              );
            },
          ),
          const SizedBox(height: KiyoraMetrics.space20),
          Text('Обложка', style: Theme.of(context).textTheme.titleMedium),
          if (cover != null)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Image.memory(
                cover,
                width: 120,
                height: 120,
                fit: BoxFit.contain,
                cacheWidth: 240,
                errorBuilder: (_, _, _) => const Text(
                  'Не удалось прочитать обложку. Выберите другой файл.',
                ),
              ),
            )
          else
            Text(draft.clearArtwork ? 'Обложка будет удалена' : 'Нет обложки'),
          Wrap(
            spacing: KiyoraMetrics.space8,
            runSpacing: KiyoraMetrics.space8,
            children: [
              ObsidianButton(
                onPressed: editable ? _artwork : null,
                label: 'Заменить обложку',
                icon: Icons.image_outlined,
              ),
              ObsidianButton(
                onPressed: editable && cover != null
                    ? () => change((d) {
                        d.artwork = null;
                        d.clearArtwork = true;
                      })
                    : null,
                label: 'Удалить',
                icon: Icons.delete_outline,
                variant: ObsidianButtonVariant.destructive,
              ),
              ObsidianButton(
                onPressed: editable
                    ? () => change((d) {
                        d.artwork = null;
                        d.clearArtwork = false;
                      })
                    : null,
                label: 'Восстановить оригинал',
                icon: Icons.restore_outlined,
                variant: ObsidianButtonVariant.subtle,
              ),
            ],
          ),
          const SizedBox(height: KiyoraMetrics.space16),
          Text('Текст песни', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: KiyoraMetrics.space12),
          ObsidianSelect<String>(
            key: ValueKey('lyrics-mode-${draft.id}'),
            label: 'Действие с текстом песни',
            value: draft.clearLyrics
                ? 'clear'
                : draft.replaceLyrics
                ? 'replace'
                : 'keep',
            options: const {
              'keep': 'Сохранить встроенный текст',
              'replace': 'Заменить текст',
              'clear': 'Удалить текст',
            },
            onChanged: editable
                ? (value) => change((d) {
                    d.replaceLyrics = value == 'replace';
                    d.clearLyrics = value == 'clear';
                  })
                : null,
          ),
          const SizedBox(height: KiyoraMetrics.space12),
          if (!draft.replaceLyrics && !draft.clearLyrics)
            Text(
              preview?.lyrics == null
                  ? 'Встроенного текста нет'
                  : 'Встроенный текст: ${preview!.lyrics!.lines.length} строк',
            ),
          if (!draft.replaceLyrics &&
              !draft.clearLyrics &&
              preview?.lyrics != null)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.only(
                top: 8,
                bottom: KiyoraMetrics.space8,
              ),
              padding: const EdgeInsets.all(KiyoraMetrics.space16),
              decoration: BoxDecoration(
                color: KiyoraColors.of(context).raised,
                borderRadius: BorderRadius.circular(
                  KiyoraMetrics.controlRadius,
                ),
              ),
              child: Text(
                preview!.lyrics!.lines
                    .where((line) => line.text.trim().isNotEmpty)
                    .take(6)
                    .map((line) => line.text)
                    .join('\n'),
                style: Theme.of(context).textTheme.bodyMedium
                    ?.copyWith(height: 1.5),
                maxLines: 6,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ObsidianButton(
            onPressed: editable ? _lyrics : null,
            icon: Icons.upload_file,
            label: 'Загрузить LRC / SRT / VTT / TXT',
          ),
          if (draft.replaceLyrics && !draft.clearLyrics) ...[
            const SizedBox(height: KiyoraMetrics.space12),
            ObsidianSelect<String>(
              key: ValueKey('lyrics-format-${draft.id}'),
              label: 'Формат текста',
              value: draft.lyricsFormat,
              options: const {
                'lrc': 'LRC',
                'srt': 'SRT',
                'vtt': 'WebVTT',
                'plain': 'Обычный текст',
                'txt': 'TXT',
              },
              onChanged: editable
                  ? (value) => change((d) => d.lyricsFormat = value!)
                  : null,
            ),
            const SizedBox(height: KiyoraMetrics.space16),
            // Importing a file must replace a mounted form's old text too.
            _LyricsInput(selection: selection, draft: draft),
          ],
          const SizedBox(height: KiyoraMetrics.space20),
          Row(
            children: [
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Записать теги в загружаемую копию'),
                    Text('Оригинальный файл останется без изменений.'),
                  ],
                ),
              ),
              ObsidianSwitch(
                value: draft.writeTags,
                onChanged: editable
                    ? (value) => change((d) => d.writeTags = value)
                    : null,
              ),
            ],
          ),
        ],
        if (draft.review != null) ...[
          const SizedBox(height: KiyoraMetrics.space12),
          Text(
            'Найдены дубликаты: ${draft.review!.duplicateTrackIds.length}; похожие треки: ${draft.review!.possibleDuplicateTrackIds.length}.',
          ),
          const Text(
            'Можно пропустить файл, импортировать отдельно или выбрать существующий трек для обновления.',
          ),
          const SizedBox(height: KiyoraMetrics.space8),
          if (draft.duplicateDecision == null)
            ObsidianButton(
              label: 'Изменить существующий трек',
              icon: Icons.compare_arrows_outlined,
              onPressed: busy
                  ? null
                  : () => showDialog<void>(
                      context: context,
                      builder: (_) => ImportDuplicateDialog(
                        selection: selection,
                        draft: draft,
                      ),
                    ),
            ),
        ],
        const SizedBox(height: KiyoraMetrics.space16),
        Wrap(
          spacing: KiyoraMetrics.space12,
          runSpacing: KiyoraMetrics.space8,
          children: [
            if (!draft.applied && (draft.preview != null || draft.locked))
              ObsidianButton(
                onPressed: busy
                    ? null
                    : () => selection.submit(
                        draft,
                        confirmDuplicate:
                            draft.review != null &&
                            draft.duplicateDecision == null,
                      ),
                icon: Icons.file_upload_outlined,
                variant: ObsidianButtonVariant.primary,
                label:
                    draft.duplicateDecision == DuplicateDecision.updateMetadata
                    ? 'Проверить обновление метаданных'
                    : draft.duplicateDecision == DuplicateDecision.replaceMedia
                    ? 'Продолжить замену файла'
                    : draft.review != null
                    ? 'Импортировать дубликат'
                    : draft.locked
                    ? 'Повторить отправку'
                    : 'Импортировать с изменениями',
              ),
            if (!draft.locked && draft.preview == null)
              ObsidianButton(
                onPressed: busy ? null : () => selection.retryPreview(draft),
                label: 'Повторить подготовку',
                icon: Icons.refresh_outlined,
              ),
            if (!draft.locked ||
                draft.applied ||
                (draft.review != null && draft.duplicateDecision == null))
              ObsidianButton(
                onPressed: busy ? null : () => selection.discard(draft),
                label: draft.applied
                    ? 'Убрать из черновиков'
                    : draft.review != null
                    ? 'Пропустить файл'
                    : 'Отменить импорт',
                icon: Icons.close_outlined,
                variant: ObsidianButtonVariant.subtle,
              ),
          ],
        ),
      ],
    );
  }
}

class _LyricsInput extends StatefulWidget {
  const _LyricsInput({required this.selection, required this.draft});
  final ImportSelection selection;
  final ImportDraft draft;
  @override
  State<_LyricsInput> createState() => _LyricsInputState();
}

class _LyricsInputState extends State<_LyricsInput> {
  late final _text = TextEditingController(text: widget.draft.lyricsText);
  @override
  void didUpdateWidget(covariant _LyricsInput oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_text.text != widget.draft.lyricsText)
      _text.text = widget.draft.lyricsText;
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ObsidianField(
    controller: _text,
    enabled: !widget.selection.backend.busy && !widget.draft.locked,
    minLines: 4,
    maxLines: 10,
    keyboardType: TextInputType.multiline,
    label:
        widget.draft.lyricsFormat == 'plain' ||
            widget.draft.lyricsFormat == 'txt'
        ? 'Текст песни'
        : 'Текст и временные метки',
    hint: widget.draft.lyricsFormat == 'lrc'
        ? '[00:12.00]Первая строка песни'
        : null,
    onChanged: (value) =>
        widget.selection.update(widget.draft, (d) => d.lyricsText = value),
  );
}
