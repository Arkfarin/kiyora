import 'dart:convert';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora_ui/kiyora_ui.dart';

import '../../core/notifications/diagnostics.dart';

/// Safe, bounded local diagnostics. Entries contain only application-owned
/// event codes, never exception messages or Telegram session details.
class DiagnosticsView extends StatefulWidget {
  const DiagnosticsView({super.key});

  @override
  State<DiagnosticsView> createState() => _DiagnosticsViewState();
}

class _DiagnosticsViewState extends State<DiagnosticsView> {
  bool _exporting = false;

  void _notice(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _copy() async {
    await Clipboard.setData(
      ClipboardData(text: KiyoraDiagnostics.instance.exportText()),
    );
    _notice('Диагностика скопирована');
  }

  Future<void> _export() async {
    if (_exporting) return;
    setState(() => _exporting = true);
    try {
      final destination = await getSaveLocation(
        suggestedName: 'kiyora-diagnostics.txt',
        acceptedTypeGroups: [
          const XTypeGroup(label: 'Текст', extensions: ['txt']),
        ],
      );
      if (destination == null) return;
      final bytes = utf8.encode(KiyoraDiagnostics.instance.exportText());
      final file = XFile.fromData(
        bytes,
        name: 'kiyora-diagnostics.txt',
        mimeType: 'text/plain',
      );
      await file.saveTo(destination.path);
      _notice('Диагностика экспортирована');
    } on Exception {
      _notice('Не удалось сохранить файл. Можно скопировать журнал');
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  Future<void> _clear() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Очистить журнал диагностики?'),
        content: const Text(
          'История технических событий будет очищена на этом устройстве.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Очистить'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await KiyoraDiagnostics.instance.clear();
    _notice('Журнал очищен');
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: KiyoraDiagnostics.instance,
    builder: (context, _) {
      final events = KiyoraDiagnostics.instance.entries.reversed.toList();
      final colors = KiyoraColors.of(context);
      final textTheme = Theme.of(context).textTheme;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Диагностика', style: textTheme.titleMedium),
          const SizedBox(height: KiyoraMetrics.space8),
          Text(
            'Технические события хранятся локально без ключей, токенов и содержимого сообщений.',
            style: textTheme.bodySmall,
          ),
          const SizedBox(height: KiyoraMetrics.space12),
          ActionGroup(
            minActionWidth: 160,
            children: [
              ObsidianButton(
                label: 'Скопировать',
                onPressed: events.isEmpty ? null : _copy,
                icon: Icons.copy_outlined,
              ),
              ObsidianButton(
                label: 'Экспорт',
                onPressed: events.isEmpty || _exporting ? null : _export,
                loading: _exporting,
                icon: Icons.save_alt_outlined,
              ),
              ObsidianButton(
                label: 'Очистить',
                variant: ObsidianButtonVariant.destructive,
                onPressed: events.isEmpty ? null : _clear,
                icon: Icons.delete_outline,
              ),
            ],
          ),
          const SizedBox(height: KiyoraMetrics.space8),
          if (events.isEmpty)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(KiyoraMetrics.space16),
              decoration: BoxDecoration(
                color: colors.raised,
                borderRadius: BorderRadius.circular(
                  KiyoraMetrics.surfaceRadius,
                ),
              ),
              child: Text(
                'В журнале пока нет событий',
                style: textTheme.bodySmall,
              ),
            )
          else
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 240),
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: events.length,
                itemBuilder: (context, index) {
                  final event = events[index];
                  return DecoratedBox(
                    decoration: BoxDecoration(
                      color: colors.raised,
                      border: Border(bottom: BorderSide(color: colors.border)),
                    ),
                    child: ListTile(
                      dense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: KiyoraMetrics.space12,
                      ),
                      title: Text(
                        event.code,
                        style: textTheme.bodyMedium,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        event.timestamp.toLocal().toString(),
                        style: textTheme.bodySmall,
                      ),
                      trailing: event.count > 1
                          ? Text(
                              '×${event.count}',
                              style: textTheme.labelMedium,
                            )
                          : null,
                    ),
                  );
                },
              ),
            ),
        ],
      );
    },
  );
}
