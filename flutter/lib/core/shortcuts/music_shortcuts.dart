import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Desktop commands and their presentation are defined in one registry. Both
/// the keyboard dispatcher and the settings help read these exact bindings.
enum MusicShortcutCommand {
  playPause,
  next,
  previous,
  volumeUp,
  volumeDown,
  mute,
  search,
  library,
  home,
  favorite,
  shuffle,
  repeat,
  quit,
  settings,
  shortcuts,
  back,
  forward,
  escape,
}

extension MusicShortcutDescription on MusicShortcutCommand {
  String get label => switch (this) {
    MusicShortcutCommand.playPause => 'Воспроизвести / пауза',
    MusicShortcutCommand.next => 'Следующая композиция',
    MusicShortcutCommand.previous => 'Предыдущая композиция',
    MusicShortcutCommand.volumeUp => 'Увеличить громкость',
    MusicShortcutCommand.volumeDown => 'Уменьшить громкость',
    MusicShortcutCommand.mute => 'Выключить / вернуть звук',
    MusicShortcutCommand.search => 'Поиск',
    MusicShortcutCommand.library => 'Медиатека',
    MusicShortcutCommand.home => 'Главная',
    MusicShortcutCommand.favorite => 'Добавить / убрать из избранного',
    MusicShortcutCommand.shuffle => 'Перемешивание',
    MusicShortcutCommand.repeat => 'Режим повтора',
    MusicShortcutCommand.quit => 'Завершить KIYORA',
    MusicShortcutCommand.settings => 'Настройки',
    MusicShortcutCommand.shortcuts => 'Список горячих клавиш',
    MusicShortcutCommand.back => 'Назад',
    MusicShortcutCommand.forward => 'Вперёд',
    MusicShortcutCommand.escape => 'Закрыть диалог или панель',
  };

  String get category => switch (this) {
    MusicShortcutCommand.playPause ||
    MusicShortcutCommand.next ||
    MusicShortcutCommand.previous ||
    MusicShortcutCommand.volumeUp ||
    MusicShortcutCommand.volumeDown ||
    MusicShortcutCommand.mute ||
    MusicShortcutCommand.favorite ||
    MusicShortcutCommand.shuffle ||
    MusicShortcutCommand.repeat => 'Воспроизведение',
    _ => 'Навигация и окно',
  };

  String get defaultChord => switch (this) {
    MusicShortcutCommand.playPause => 'Space',
    MusicShortcutCommand.next => 'Ctrl+Right',
    MusicShortcutCommand.previous => 'Ctrl+Left',
    MusicShortcutCommand.volumeUp => 'Ctrl+Up',
    MusicShortcutCommand.volumeDown => 'Ctrl+Down',
    MusicShortcutCommand.mute => 'Ctrl+M',
    MusicShortcutCommand.search => 'Ctrl+K',
    MusicShortcutCommand.library => 'Ctrl+L',
    MusicShortcutCommand.home => 'Ctrl+H',
    MusicShortcutCommand.favorite => 'Ctrl+Shift+L',
    MusicShortcutCommand.shuffle => 'Ctrl+Shift+S',
    MusicShortcutCommand.repeat => 'Ctrl+Shift+R',
    MusicShortcutCommand.quit => 'Ctrl+Q',
    MusicShortcutCommand.settings => 'Ctrl+Comma',
    MusicShortcutCommand.shortcuts => 'Ctrl+Slash',
    MusicShortcutCommand.back => 'Alt+Left',
    MusicShortcutCommand.forward => 'Alt+Right',
    MusicShortcutCommand.escape => 'Escape',
  };
}

class MusicShortcutRegistry {
  MusicShortcutRegistry([Map<String, String> raw = const {}])
    : overrides = _validate(raw);

  final Map<String, String> overrides;

  static Map<String, String> _validate(Map<String, String> values) {
    final accepted = <String, String>{
      for (final command in MusicShortcutCommand.values)
        if (values[command.name] case final String chord)
          if (validChord(chord) &&
              normalizeChord(chord) != command.defaultChord)
            command.name: normalizeChord(chord),
    };
    // Validate the effective map as a whole. Defaults of remapped commands
    // are free, irrespective of enum order. A fallback may cause another
    // conflict, so repeat until no override needs to be discarded.
    while (true) {
      final owners = <String, MusicShortcutCommand>{};
      final rejected = <MusicShortcutCommand>{};
      for (final command in MusicShortcutCommand.values) {
        final chord = accepted[command.name] ?? command.defaultChord;
        final owner = owners[chord];
        if (owner == null) {
          owners[chord] = command;
        } else if (!accepted.containsKey(command.name)) {
          rejected.add(owner);
          owners[chord] = command;
        } else {
          rejected.add(command);
        }
      }
      if (rejected.isEmpty) break;
      for (final command in rejected) {
        accepted.remove(command.name);
      }
    }
    return Map.unmodifiable(accepted);
  }

  String chord(MusicShortcutCommand command) =>
      overrides[command.name] ?? command.defaultChord;

  MusicShortcutCommand? commandFor(String chord) {
    chord = normalizeChord(chord);
    for (final command in MusicShortcutCommand.values) {
      if (this.chord(command) == chord) return command;
    }
    return null;
  }

  MusicShortcutCommand? conflict(
    MusicShortcutCommand command,
    String proposed,
  ) {
    proposed = normalizeChord(proposed);
    for (final other in MusicShortcutCommand.values) {
      if (other != command && chord(other) == proposed) return other;
    }
    return null;
  }

  MusicShortcutRegistry? rebind(MusicShortcutCommand command, String chord) {
    if (!validChord(chord) || conflict(command, chord) != null) return null;
    chord = normalizeChord(chord);
    final next = Map<String, String>.of(overrides);
    if (chord == command.defaultChord) {
      next.remove(command.name);
    } else {
      next[command.name] = chord;
    }
    return MusicShortcutRegistry(next);
  }

  MusicShortcutRegistry reset(MusicShortcutCommand command) {
    return rebind(command, command.defaultChord) ?? this;
  }

  static String normalizeChord(String chord) {
    if (!validChord(chord)) return chord;
    final parts = chord.split('+');
    return [
      for (final modifier in ['Ctrl', 'Alt', 'Shift', 'Meta'])
        if (parts.take(parts.length - 1).contains(modifier)) modifier,
      parts.last,
    ].join('+');
  }

  Map<ShortcutActivator, Intent> activators({required bool mobile}) => {
    for (final command in MusicShortcutCommand.values)
      if (!mobile || command == MusicShortcutCommand.search)
        _activator(chord(command)): MusicCommandIntent(command),
  };

  static SingleActivator _activator(String chord) {
    final parts = chord.split('+');
    final key = switch (parts.last) {
      'Space' => LogicalKeyboardKey.space,
      'Left' => LogicalKeyboardKey.arrowLeft,
      'Right' => LogicalKeyboardKey.arrowRight,
      'Up' => LogicalKeyboardKey.arrowUp,
      'Down' => LogicalKeyboardKey.arrowDown,
      'Comma' => LogicalKeyboardKey.comma,
      'Slash' => LogicalKeyboardKey.slash,
      'Escape' => LogicalKeyboardKey.escape,
      final key => LogicalKeyboardKey.findKeyByKeyId(
        key.toLowerCase().codeUnitAt(0),
      )!,
    };
    return SingleActivator(
      key,
      control: parts.contains('Ctrl'),
      alt: parts.contains('Alt'),
      shift: parts.contains('Shift'),
      meta: parts.contains('Meta'),
      includeRepeats: false,
    );
  }

  static bool validChord(String value) {
    if (value.length > 30) return false;
    final parts = value.split('+');
    if (parts.isEmpty || parts.length > 5) return false;
    final modifiers = parts.sublist(0, parts.length - 1);
    if (modifiers.toSet().length != modifiers.length ||
        modifiers.any(
          (part) => !const {'Ctrl', 'Alt', 'Shift', 'Meta'}.contains(part),
        )) {
      return false;
    }
    final key = parts.last;
    return RegExp(r'^[A-Z0-9]$').hasMatch(key) ||
        const {
          'Space',
          'Left',
          'Right',
          'Up',
          'Down',
          'Comma',
          'Slash',
          'Escape',
        }.contains(key);
  }

  /// Flutter's LogicalKeyboardKey identifies keys regardless of keyboard
  /// layout/case. Capture the current hardware modifiers into a stable chord.
  static String? chordFromEvent(KeyEvent event) {
    if (event is! KeyDownEvent) return null;
    final key = event.logicalKey;
    final base = switch (key) {
      LogicalKeyboardKey.space => 'Space',
      LogicalKeyboardKey.arrowLeft => 'Left',
      LogicalKeyboardKey.arrowRight => 'Right',
      LogicalKeyboardKey.arrowUp => 'Up',
      LogicalKeyboardKey.arrowDown => 'Down',
      LogicalKeyboardKey.comma => 'Comma',
      LogicalKeyboardKey.slash => 'Slash',
      LogicalKeyboardKey.escape => 'Escape',
      _ =>
        key.keyLabel.length == 1 &&
                RegExp(r'^[A-Za-z0-9]$').hasMatch(key.keyLabel)
            ? key.keyLabel.toUpperCase()
            : null,
    };
    if (base == null) return null;
    final keyboard = HardwareKeyboard.instance;
    return [
      if (keyboard.isControlPressed) 'Ctrl',
      if (keyboard.isAltPressed) 'Alt',
      if (keyboard.isShiftPressed) 'Shift',
      if (keyboard.isMetaPressed) 'Meta',
      base,
    ].join('+');
  }
}

class MusicCommandIntent extends Intent {
  const MusicCommandIntent(this.command);
  final MusicShortcutCommand command;
}

class _MusicCommandAction extends Action<MusicCommandIntent> {
  _MusicCommandAction(this.run);
  final ValueChanged<MusicShortcutCommand> run;

  @override
  bool isEnabled(MusicCommandIntent intent) {
    final editing =
        FocusManager.instance.primaryFocus?.context
            ?.findAncestorStateOfType<EditableTextState>() !=
        null;
    return !editing ||
        const {
          MusicShortcutCommand.search,
          MusicShortcutCommand.back,
          MusicShortcutCommand.forward,
          MusicShortcutCommand.escape,
        }.contains(intent.command);
  }

  @override
  Object? invoke(MusicCommandIntent intent) {
    run(intent.command);
    return null;
  }
}

/// Route-local shortcuts: modal routes and editable controls retain their
/// own focus and standard Flutter keyboard actions.
class MusicShortcutScope extends StatelessWidget {
  const MusicShortcutScope({
    super.key,
    required this.registry,
    required this.mobile,
    required this.onCommand,
    required this.child,
  });

  final MusicShortcutRegistry registry;
  final bool mobile;
  final ValueChanged<MusicShortcutCommand> onCommand;
  final Widget child;

  @override
  Widget build(BuildContext context) => Actions(
    actions: {MusicCommandIntent: _MusicCommandAction(onCommand)},
    child: Shortcuts(
      shortcuts: registry.activators(mobile: mobile),
      child: Focus(autofocus: !mobile, child: child),
    ),
  );
}
