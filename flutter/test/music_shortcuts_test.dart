import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/shortcuts/music_shortcuts.dart';
import 'package:kiyora/core/state/ui_preferences.dart';
import 'package:kiyora/features/settings/shortcut_settings.dart';

void main() {
  test('every default shortcut is unique and supported', () {
    final chords = MusicShortcutCommand.values
        .map((command) => command.defaultChord)
        .toList();
    expect(chords.toSet(), hasLength(chords.length));
    for (final chord in chords) {
      expect(MusicShortcutRegistry.validChord(chord), isTrue);
    }
  });

  test('rebinding rejects collisions and restores a single default', () {
    final registry = MusicShortcutRegistry();
    expect(registry.rebind(MusicShortcutCommand.next, 'Ctrl+Left'), isNull);
    final remapped = registry.rebind(MusicShortcutCommand.next, 'Ctrl+J')!;
    expect(remapped.commandFor('Ctrl+J'), MusicShortcutCommand.next);
    expect(remapped.commandFor('Ctrl+Right'), isNull);
    final restored = remapped.reset(MusicShortcutCommand.next);
    expect(restored.commandFor('Ctrl+Right'), MusicShortcutCommand.next);
  });

  test('freed defaults work in either order and survive reload', () {
    final first = MusicShortcutRegistry().rebind(
      MusicShortcutCommand.previous,
      'Ctrl+J',
    )!;
    final second = first.rebind(MusicShortcutCommand.next, 'Ctrl+Left')!;
    expect(second.chord(MusicShortcutCommand.next), 'Ctrl+Left');
    expect(second.chord(MusicShortcutCommand.previous), 'Ctrl+J');
    expect(MusicShortcutRegistry(second.overrides).overrides, second.overrides);
    expect(
      second.reset(MusicShortcutCommand.previous).overrides,
      second.overrides,
    );
  });

  test('valid cycles and canonical modifier order survive validation', () {
    final registry = MusicShortcutRegistry({
      'next': 'Ctrl+Left',
      'previous': 'Ctrl+Right',
      'search': 'Shift+Ctrl+J',
    });
    expect(registry.chord(MusicShortcutCommand.next), 'Ctrl+Left');
    expect(registry.chord(MusicShortcutCommand.previous), 'Ctrl+Right');
    expect(registry.chord(MusicShortcutCommand.search), 'Ctrl+Shift+J');
    expect(registry.rebind(MusicShortcutCommand.home, 'Shift+Ctrl+J'), isNull);
  });

  test('corrupt conflicts cascade to safe unique defaults', () {
    final registry = MusicShortcutRegistry({
      'next': 'Ctrl+Left',
      'previous': 'Ctrl+K',
      'home': 'Ctrl+Right',
      'mute': 'Ctrl+J',
    });
    expect(registry.overrides, {'mute': 'Ctrl+J'});
    final chords = MusicShortcutCommand.values.map(registry.chord).toList();
    expect(chords.toSet(), hasLength(chords.length));
  });

  test(
    'saved bindings survive reload and malformed values are ignored',
    () async {
      final temp = await Directory.systemTemp.createTemp('kiyora-shortcuts-');
      addTearDown(() => temp.delete(recursive: true));
      final file = File('${temp.path}/ui-preferences.json');
      final store = UiPreferencesStore(file);
      await store.setShortcutOverrides({
        'next': 'Ctrl+J',
        'previous': 'Ctrl+Right', // The next command releases this binding.
        'unknown': 'Ctrl+P',
      });
      final next = UiPreferencesStore(file);
      await next.load();
      final registry = MusicShortcutRegistry(next.value.shortcutOverrides);
      expect(registry.chord(MusicShortcutCommand.next), 'Ctrl+J');
      expect(registry.chord(MusicShortcutCommand.previous), 'Ctrl+Right');
      expect(registry.overrides.containsKey('unknown'), isFalse);
    },
  );

  testWidgets(
    'scope dispatches only exact key downs and protects modal focus',
    (tester) async {
      final commands = <MusicShortcutCommand>[];
      await tester.pumpWidget(
        MaterialApp(
          home: MusicShortcutScope(
            registry: MusicShortcutRegistry({'next': 'Ctrl+J'}),
            mobile: false,
            onCommand: commands.add,
            child: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showDialog<void>(
                    context: context,
                    builder: (_) => const AlertDialog(content: Text('Modal')),
                  ),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyJ);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyJ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyJ);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(commands, [MusicShortcutCommand.next]);

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(commands, [MusicShortcutCommand.next]);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('Modal'), findsNothing);
    },
  );

  testWidgets('scope leaves typing alone while accepting explicit search', (
    tester,
  ) async {
    final commands = <MusicShortcutCommand>[];
    await tester.pumpWidget(
      MaterialApp(
        home: MusicShortcutScope(
          registry: MusicShortcutRegistry({'next': 'J'}),
          mobile: false,
          onCommand: commands.add,
          child: const Scaffold(body: TextField(autofocus: true)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(TextField));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    expect(commands, isEmpty);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    expect(commands, [MusicShortcutCommand.search]);
  });

  testWidgets('capture rejects a collision and saves a freed default', (
    tester,
  ) async {
    Map<String, String>? saved;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ShortcutSettingsDialog(
            registry: MusicShortcutRegistry({'previous': 'Ctrl+J'}),
            onChanged: (value) => saved = value,
          ),
        ),
      ),
    );
    final row = find.byKey(const ValueKey('shortcut-next'));
    await tester.tap(
      find.descendant(of: row, matching: find.byTooltip('Изменить сочетание')),
    );
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(find.textContaining('Сочетание уже используется'), findsOneWidget);
    expect(saved, isNull);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(saved, {'next': 'Ctrl+Left', 'previous': 'Ctrl+J'});
    final previous = find.byKey(const ValueKey('shortcut-previous'));
    final reset = find.descendant(
      of: previous,
      matching: find.byIcon(Icons.restart_alt),
    );
    final button = tester.widget<IconButton>(
      find.ancestor(of: reset, matching: find.byType(IconButton)),
    );
    expect(button.onPressed, isNull);
  });

  testWidgets('cheat sheet is generated from active binding and can reset', (
    tester,
  ) async {
    Map<String, String> saved = {};
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ShortcutSettingsDialog(
            registry: MusicShortcutRegistry({'next': 'Ctrl+J'}),
            onChanged: (value) => saved = value,
          ),
        ),
      ),
    );
    expect(find.text('Ctrl+J'), findsOneWidget);
    expect(find.text('Горячие клавиши'), findsOneWidget);
    await tester.tap(find.text('Сбросить все'));
    await tester.pump();
    expect(saved, isEmpty);
    expect(find.text('Ctrl+Right'), findsOneWidget);
  });
}
