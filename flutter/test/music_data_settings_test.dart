import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/state/music_data_preferences.dart';
import 'package:kiyora/core/state/ui_preferences.dart';
import 'package:kiyora/features/settings/music_data_settings.dart';

void main() {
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

      await tester.ensureVisible(find.text('Очистить кеш внешних текстов'));
      await tester.tap(find.text('Очистить кеш внешних текстов'));
      await tester.pump();
      expect(cleared, 1);
    },
  );
}
