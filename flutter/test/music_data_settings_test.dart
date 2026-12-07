import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:kiyora_ui/kiyora_ui.dart' show SettingsSwitchTile;
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/state/music_data_preferences.dart';
import 'package:kiyora/core/state/ui_preferences.dart';
import 'package:kiyora/features/settings/music_data_settings.dart';

void main() {
  testWidgets(
    'settings switch has one semantic and keyboard activation target',
    (tester) async {
      final semantics = tester.ensureSemantics();
      var calls = 0;
      var selected = false;
      var enabled = true;
      late StateSetter update;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                update = setState;
                return SettingsSwitchTile(
                  title: 'Тестовый переключатель',
                  description: 'Описание',
                  icon: Icons.music_note,
                  value: selected,
                  onChanged: enabled
                      ? (value) => setState(() {
                          calls++;
                          selected = value;
                        })
                      : null,
                );
              },
            ),
          ),
        ),
      );
      final row = find.bySemanticsLabel('Тестовый переключатель');
      expect(row, findsOneWidget);
      expect(
        tester.getSemantics(row),
        isSemantics(
          hasToggledState: true,
          isToggled: false,
          hasTapAction: true,
        ),
      );
      await tester.tap(find.text('Тестовый переключатель'));
      await tester.pumpAndSettle();
      expect(calls, 1);
      expect(selected, isTrue);
      await tester.tapAt(tester.getCenter(find.byType(Switch)));
      await tester.pumpAndSettle();
      expect(calls, 2);
      expect(selected, isFalse);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(calls, 3);
      expect(selected, isTrue);
      update(() => enabled = false);
      await tester.pumpAndSettle();
      expect(
        tester.getSemantics(row),
        isSemantics(
          hasToggledState: true,
          isToggled: true,
          hasTapAction: false,
          hasEnabledState: true,
          isEnabled: false,
        ),
      );
      await tester.tap(find.text('Тестовый переключатель'));
      await tester.pumpAndSettle();
      expect(calls, 3);
      semantics.dispose();
    },
  );

  test(
    'network lookups are disabled by default and opt-in survives reload',
    () async {
      const initial = MusicDataPreferences();
      expect(initial.enabled, isFalse);
      expect(initial.allowMobileData, isFalse);
      final temp = await Directory.systemTemp.createTemp('kiyora-music-data-');
      addTearDown(() => temp.delete(recursive: true));
      final file = File('${temp.path}/ui.json');
      final store = UiPreferencesStore(file);
      await store.setMusicData(
        initial.copyWith(
          autoLyrics: true,
          syncedLyrics: true,
          disabledProviders: {MusicDataProvider.musicBrainz},
          providerPriority: [
            MusicDataProvider.lrclib,
            MusicDataProvider.commons,
            MusicDataProvider.wikidata,
            MusicDataProvider.musicBrainz,
            MusicDataProvider.coverArtArchive,
          ],
        ),
      );
      final reloaded = UiPreferencesStore(file);
      await reloaded.load();
      expect(reloaded.value.musicData.autoLyrics, isTrue);
      expect(reloaded.value.musicData.allowMobileData, isFalse);
      expect(
        reloaded.value.musicData.providerPriority[1],
        MusicDataProvider.commons,
      );
      expect(
        reloaded.value.musicData.disabledProviders,
        contains(MusicDataProvider.musicBrainz),
      );
      expect(reloaded.value.theme, 'system');
    },
  );

  test('unknown provider IDs are rejected without losing known entries', () {
    final data = MusicDataPreferences.fromJson({
      'providers': ['not-a-provider', 'commons', 'commons', 'lrclib'],
      'disabledProviders': ['evil', 'wikidata'],
    });
    expect(data.providerPriority, hasLength(MusicDataProvider.values.length));
    expect(data.providerPriority.first, MusicDataProvider.commons);
    expect(data.disabledProviders, {MusicDataProvider.wikidata});
  });

  testWidgets(
    'privacy toggles and priority edit update the same settings model',
    (tester) async {
      MusicDataPreferences value = const MusicDataPreferences();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: MusicDataSettings(
                preferences: value,
                onChanged: (next) => value = next,
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Автоматически искать тексты'));
      await tester.pump();
      expect(value.autoLyrics, isTrue);
      await tester.ensureVisible(find.byTooltip('LRCLIB: понизить приоритет'));
      await tester.tap(find.byTooltip('LRCLIB: понизить приоритет'));
      await tester.pump();
      expect(value.providerPriority.first, MusicDataProvider.musicBrainz);
      expect(value.providerPriority[1], MusicDataProvider.lrclib);
    },
  );

  testWidgets(
    'manual cache and current-track actions invoke supplied handlers',
    (tester) async {
      var cleared = 0;
      var opened = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: MusicDataSettings(
                preferences: const MusicDataPreferences(),
                onChanged: (_) {},
                onClearCache: () => cleared++,
                onRefreshMissing: () => opened++,
              ),
            ),
          ),
        ),
      );
      await tester.ensureVisible(find.text('Сведения о текущем треке'));
      await tester.tap(find.text('Сведения о текущем треке'));
      await tester.pump();
      expect(opened, 1);

      await tester.ensureVisible(find.text('Очистить кеш внешних данных'));
      await tester.tap(find.text('Очистить кеш внешних данных'));
      await tester.pump();
      expect(cleared, 1);
    },
  );
}
