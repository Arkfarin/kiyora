import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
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
