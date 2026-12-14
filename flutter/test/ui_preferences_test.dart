import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora/core/state/ui_preferences.dart';

void main() {
  late Directory temporary;
  late File file;
  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('kiyora-ui-settings-');
    file = File('${temporary.path}/config/ui-preferences.json');
  });
  tearDown(() async => temporary.delete(recursive: true));

  test('missing settings preserve startup defaults without writing', () async {
    final store = UiPreferencesStore(file);
    await store.load();
    expect(store.value.theme, 'system');
    expect(store.value.width, 1280);
    expect(await file.exists(), isFalse);
  });

  test(
    'search history is bounded, profile-specific and survives theme changes',
    () async {
      final store = UiPreferencesStore(file);
      await store.setSearchHistory('first', [
        '  Song ',
        'song',
        '',
        ...List.generate(12, (i) => 'Track $i'),
      ]);
      await store.setSearchHistory('second', ['Another song']);
      await store.setTheme('dark');
      await store.setWindow({'width': 900});
      final reopened = UiPreferencesStore(file);
      await reopened.load();
      expect(reopened.value.searchHistory['first']!.length, 10);
      expect(reopened.value.searchHistory['first']!.first, 'Song');
      expect(reopened.value.searchHistory['second'], ['Another song']);
      await reopened.setSearchHistory('first', []);
      final cleared = UiPreferencesStore(file);
      await cleared.load();
      expect(cleared.value.searchHistory.containsKey('first'), isFalse);
      expect(cleared.value.searchHistory['second'], ['Another song']);
    },
  );

  test(
    'pinned playlists survive restart and remain isolated by profile',
    () async {
      final store = UiPreferencesStore(file);
      await store.setPinnedPlaylistIds('first', [
        'one',
        'two',
        'one',
        ...List.generate(40, (i) => 'playlist-$i'),
      ]);
      await store.setPinnedPlaylistIds('second', ['different']);
      await store.setTheme('dark');
      final reopened = UiPreferencesStore(file);
      await reopened.load();
      expect(reopened.value.pinnedPlaylistIds['first']!.length, 20);
      expect(reopened.value.pinnedPlaylistIds['first']!.take(2), [
        'one',
        'two',
      ]);
      expect(reopened.value.pinnedPlaylistIds['second'], ['different']);
      await reopened.removeProfileData('first');
      final cleaned = UiPreferencesStore(file);
      await cleaned.load();
      expect(cleaned.value.pinnedPlaylistIds, {
        'second': ['different'],
      });
      expect(cleaned.value.theme, 'dark');
    },
  );

  test('rapid theme and window changes survive a new store instance', () async {
    final store = UiPreferencesStore(file);
    final writes = [
      store.setTheme('dark'),
      store.setTheme('light'),
      store.setWindow({'width': 980, 'height': 650, 'maximized': true}),
      store.setTheme('dark'),
    ];
    await Future.wait(writes);
    final reopened = UiPreferencesStore(file);
    await reopened.load();
    expect(reopened.value.toJson(), {
      'theme': 'dark',
      'width': 980,
      'height': 650,
      'maximized': true,
    });
    expect(await file.parent.list().length, 1);
  });

  test(
    'pre-mute gain survives restart without changing actual Rust volume',
    () async {
      final store = UiPreferencesStore(file);
      await store.setLastAudibleVolume('first', 0.34);
      await store.setLastAudibleVolume('second', 0.8);
      await store.setTheme('dark');
      await store.setWindow({'width': 940});
      await store.setSearchHistory('first', ['Song']);
      await store.flush();

      final restored = UiPreferencesStore(file);
      await restored.load();
      expect(restored.value.lastAudibleVolume['first'], 0.34);
      expect(restored.value.lastAudibleVolume['second'], 0.8);
      expect(restored.value.theme, 'dark');
      expect(restored.value.searchHistory['first'], ['Song']);
      expect(restored.value.width, 940);

      await restored.setLastAudibleVolume('first', 0);
      await restored.setLastAudibleVolume('second', double.nan);
      expect(restored.value.lastAudibleVolume['first'], 0.34);
      expect(restored.value.lastAudibleVolume['second'], 0.8);
    },
  );

  test(
    'invalid saved pre-mute gain falls back without deleting profile data',
    () async {
      await file.parent.create(recursive: true);
      await file.writeAsString(
        jsonEncode({
          'lastAudibleVolume': {
            'first': 0.42,
            'empty': 0,
            'negative': -0.4,
            'above': 1.1,
            'text': 'loud',
          },
        }),
      );
      final restored = UiPreferencesStore(file);
      await restored.load();
      expect(restored.value.lastAudibleVolume, {'first': 0.42});
    },
  );

  test(
    'failed write preserves the old file and allows a later retry',
    () async {
      final store = UiPreferencesStore(file);
      await store.setTheme('dark');
      final previous = await file.readAsString();
      // A directory at the destination deterministically rejects replacement,
      // even when tests run as root. Keep the original bytes outside it.
      final saved = await file.rename('${file.path}.saved');
      await Directory(file.path).create();
      await expectLater(
        store.setTheme('light'),
        throwsA(isA<FileSystemException>()),
      );
      expect(await saved.readAsString(), previous);
      await Directory(file.path).delete();
      await saved.rename(file.path);
      await store.setTheme('system');
      final reopened = UiPreferencesStore(file);
      await reopened.load();
      expect(reopened.value.theme, 'system');
      expect(await file.parent.list().length, 1);
    },
  );

  test(
    'corrupt and oversized settings are reported without deleting them',
    () async {
      await file.parent.create(recursive: true);
      for (final bytes in ['{broken', 'x' * 65537]) {
        await file.writeAsString(bytes);
        final store = UiPreferencesStore(file);
        await expectLater(store.load(), throwsFormatException);
        expect(store.value.theme, 'system');
        expect(await file.readAsString(), bytes);
      }
    },
  );

  test('unusable dimensions and unknown theme safely fall back', () async {
    await file.parent.create(recursive: true);
    await file.writeAsString(
      jsonEncode({
        'width': -10,
        'height': 999999,
        'theme': 'future-mode',
        'maximized': 'yes',
      }),
    );
    final store = UiPreferencesStore(file);
    await store.load();
    expect(store.value.toJson(), const UiPreferences().toJson());
  });
}
