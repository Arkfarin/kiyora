import 'package:material_ui/material_ui.dart';

import '../../core/shortcuts/music_shortcuts.dart';
import '../../core/theme/kiyora_theme.dart';

/// Uses the actual command registry, so the help sheet cannot drift from the
/// installed shortcuts. Saved key bindings are device-local UI preferences.
class ShortcutSettingsDialog extends StatefulWidget {
  const ShortcutSettingsDialog({
    super.key,
    required this.registry,
    required this.onChanged,
  });

  final MusicShortcutRegistry registry;
  final ValueChanged<Map<String, String>> onChanged;

  @override
  State<ShortcutSettingsDialog> createState() => _ShortcutSettingsDialogState();
}

class _ShortcutSettingsDialogState extends State<ShortcutSettingsDialog> {
  late MusicShortcutRegistry _registry = widget.registry;
  String _filter = '';

  void _update(MusicShortcutRegistry updated) {
    setState(() => _registry = updated);
    widget.onChanged(updated.overrides);
  }

  Future<void> _edit(MusicShortcutCommand command) async {
    final chord = await showDialog<String>(
      context: context,
      builder: (context) =>
          _CaptureShortcutDialog(command: command, registry: _registry),
    );
    if (!mounted || chord == null) return;
    final updated = _registry.rebind(command, chord);
    if (updated != null) _update(updated);
  }

  @override
  Widget build(BuildContext context) {
    final commands = MusicShortcutCommand.values.where((command) {
      final needle = _filter.toLowerCase().trim();
      return command.label.toLowerCase().contains(needle) ||
          command.category.toLowerCase().contains(needle) ||
          _registry.chord(command).toLowerCase().contains(needle);
    }).toList();
    return AlertDialog(
      title: const Text('Горячие клавиши'),
      content: SizedBox(
        width: 620,
        height: MediaQuery.sizeOf(context).height * .65,
        child: Column(
          children: [
            TextField(
              decoration: const InputDecoration(
                labelText: 'Поиск команды или сочетания',
                prefixIcon: Icon(Icons.search),
              ),
              onChanged: (value) => setState(() => _filter = value),
            ),
            const SizedBox(height: KiyoraMetrics.space12),
            Expanded(
              child: ListView.builder(
                itemCount: commands.length,
                itemBuilder: (context, index) {
                  final command = commands[index];
                  final custom = _registry.overrides.containsKey(command.name);
                  final resetConflict = _registry.conflict(
                    command,
                    command.defaultChord,
                  );
                  return ListTile(
                    key: ValueKey('shortcut-${command.name}'),
                    dense: true,
                    title: Text(command.label),
                    subtitle: Text(command.category),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          _registry
                              .chord(command)
                              .replaceAll('Comma', ',')
                              .replaceAll('Slash', '/'),
                          style: Theme.of(context).textTheme.labelLarge,
                        ),
                        IconButton(
                          tooltip: 'Изменить сочетание',
                          onPressed: () => _edit(command),
                          icon: const Icon(Icons.edit_outlined),
                        ),
                        IconButton(
                          tooltip: resetConflict == null
                              ? 'Вернуть сочетание по умолчанию'
                              : 'Сочетание используется: ${resetConflict.label}',
                          onPressed: custom && resetConflict == null
                              ? () => _update(_registry.reset(command))
                              : null,
                          icon: const Icon(Icons.restart_alt),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _registry.overrides.isEmpty
              ? null
              : () => _update(MusicShortcutRegistry()),
          child: const Text('Сбросить все'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Готово'),
        ),
      ],
    );
  }
}

class _CaptureShortcutDialog extends StatefulWidget {
  const _CaptureShortcutDialog({required this.command, required this.registry});
  final MusicShortcutCommand command;
  final MusicShortcutRegistry registry;

  @override
  State<_CaptureShortcutDialog> createState() => _CaptureShortcutDialogState();
}

class _CaptureShortcutDialogState extends State<_CaptureShortcutDialog> {
  String? _error;

  KeyEventResult _capture(FocusNode node, KeyEvent event) {
    final chord = MusicShortcutRegistry.chordFromEvent(event);
    if (chord == null) return KeyEventResult.ignored;
    final conflict = widget.registry.conflict(widget.command, chord);
    if (conflict != null) {
      setState(() {
        _error = 'Сочетание уже используется: ${conflict.label}';
      });
    } else if (!MusicShortcutRegistry.validChord(chord)) {
      setState(() => _error = 'Это сочетание не поддерживается');
    } else {
      Navigator.pop(context, chord);
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.command.label),
    content: Focus(
      autofocus: true,
      onKeyEvent: _capture,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 280, minHeight: 100),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('Нажмите новое сочетание клавиш'),
            const SizedBox(height: KiyoraMetrics.space16),
            if (_error != null)
              Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Отмена'),
      ),
    ],
  );
}
