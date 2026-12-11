import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora_ui/kiyora_ui.dart';

double contrast(Color first, Color second) {
  final a = first.computeLuminance();
  final b = second.computeLuminance();
  return a > b ? (a + .05) / (b + .05) : (b + .05) / (a + .05);
}

void main() {
  test('palette uses graphite and accessible text/primary contrast', () {
    for (final brightness in Brightness.values) {
      final theme = kiyoraTheme(brightness);
      final c = theme.extension<KiyoraColors>()!;
      final scheme = theme.colorScheme;
      for (final surface in [
        c.canvas,
        c.background,
        c.panel,
        c.card,
        c.raised,
      ]) {
        expect(contrast(scheme.onSurface, surface), greaterThanOrEqualTo(4.5));
        expect(contrast(c.secondary, surface), greaterThanOrEqualTo(4.5));
        expect(contrast(c.muted, surface), greaterThanOrEqualTo(4.5));
      }
      expect(
        contrast(scheme.onPrimary, scheme.primary),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        theme.textTheme.bodyMedium?.fontFamily,
        'packages/kiyora_ui/Noto Sans',
      );
    }
  });

  test('density is a platform preference, not a hardcoded viewport', () {
    final android = kiyoraTheme(
      Brightness.dark,
      platform: TargetPlatform.android,
    );
    final linux = kiyoraTheme(Brightness.dark, platform: TargetPlatform.linux);
    expect(android.extension<ObsidianDensity>(), ObsidianDensity.android);
    expect(linux.extension<ObsidianDensity>(), ObsidianDensity.linux);
  });

  testWidgets('actions are equal-width in wide layout and stacked in narrow', (
    tester,
  ) async {
    Future<void> mount(double width) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: kiyoraTheme(Brightness.dark),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: width,
                child: ActionGroup(
                  children: [
                    ObsidianButton(
                      key: const ValueKey('a'),
                      label: 'Воспроизвести',
                      onPressed: () {},
                    ),
                    ObsidianButton(
                      key: const ValueKey('b'),
                      label: 'Добавить в очередь',
                      onPressed: () {},
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    // Long localized labels need enough room for both full names on one line.
    await mount(800);
    final a = find.byKey(const ValueKey('a'));
    final b = find.byKey(const ValueKey('b'));
    expect(tester.getSize(a).width, tester.getSize(b).width);
    expect(tester.getTopLeft(a).dy, tester.getTopLeft(b).dy);
    expect(tester.getSize(a).height, greaterThanOrEqualTo(48));
    await mount(240);
    expect(tester.getSize(a).width, tester.getSize(b).width);
    expect(tester.getTopLeft(b).dy, greaterThan(tester.getTopLeft(a).dy));
    expect(tester.takeException(), isNull);
  });

  testWidgets('keyboard activation and disabled actions retain contracts', (
    tester,
  ) async {
    final focus = FocusNode();
    addTearDown(focus.dispose);
    var calls = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: kiyoraTheme(Brightness.dark),
        home: Scaffold(
          body: Column(
            children: [
              ObsidianButton(
                label: 'Активная кнопка',
                focusNode: focus,
                onPressed: () => calls++,
              ),
              const ObsidianButton(label: 'Недоступная кнопка'),
            ],
          ),
        ),
      ),
    );
    focus.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(calls, 1);
    await tester.tap(find.text('Недоступная кнопка'));
    expect(calls, 1);
  });

  testWidgets('320dp 2x Cyrillic settings and track rows remain usable', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: kiyoraTheme(Brightness.dark),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(2), disableAnimations: true),
          child: child!,
        ),
        home: Scaffold(
          body: ListView(
            padding: const EdgeInsets.all(KiyoraMetrics.space16),
            children: [
              SettingsGroup(
                title: 'Хранилище и загрузки',
                children: [
                  SettingsTile(
                    title: 'Настроить доступность музыкальных файлов офлайн',
                    icon: Icons.download_outlined,
                    description: 'Длинное описание действия',
                    onTap: () {},
                  ),
                  SettingsSwitchTile(
                    title: 'Нормализация громкости',
                    icon: Icons.equalizer_rounded,
                    value: true,
                    onChanged: (_) {},
                  ),
                ],
              ),
              KiyoraTrackRow(
                title: 'Очень длинное название музыкальной композиции',
                artist: 'Исполнитель с длинным именем',
                artwork: const ObsidianArtwork(),
                trailing: KiyoraIconButton(
                  icon: Icons.more_horiz,
                  tooltip: 'Действия',
                  onPressed: () {},
                ),
              ),
              KiyoraFilterChip(
                label: 'Композиции',
                selected: true,
                onTap: () {},
              ),
              const InfoRow(
                label: 'Продолжительность',
                value: '3 минуты 40 секунд',
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('Нормализация громкости'), findsOneWidget);
  });

  testWidgets('waveform fallback uses real seek control without fake data', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: kiyoraTheme(Brightness.dark),
        home: Scaffold(
          body: ObsidianSeekBar(
            progress: .4,
            elapsed: '1:00',
            total: '2:30',
            onSeek: (_) {},
          ),
        ),
      ),
    );
    expect(find.byType(Slider), findsOneWidget);
    expect(
      find.byType(CustomPaint),
      findsWidgets,
    ); // Slider paints its normal track.
    final slider = tester.widget<Slider>(find.byType(Slider));
    expect(slider.value, .4);
    expect(tester.takeException(), isNull);
  });

  testWidgets('real waveform reserves a visible and operable seek target', (
    tester,
  ) async {
    double? seek;
    await tester.pumpWidget(
      MaterialApp(
        theme: kiyoraTheme(Brightness.dark),
        home: Scaffold(
          body: ObsidianSeekBar(
            progress: .4,
            samples: const [0, .3, 1, .6],
            elapsed: '1:00',
            total: '2:30',
            onSeek: (value) => seek = value,
          ),
        ),
      ),
    );
    final track = find.byType(ObsidianWaveformTrack);
    final slider = find.byType(Slider);
    expect(tester.getSize(track).height, KiyoraMetrics.interactiveTarget);
    expect(tester.getSize(slider).height, KiyoraMetrics.interactiveTarget);
    await tester.tapAt(tester.getCenter(slider));
    expect(seek, closeTo(.5, .1));
    expect(tester.takeException(), isNull);
  });
}
