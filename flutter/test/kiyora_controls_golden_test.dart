import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/theme/kiyora_theme.dart';
import 'package:kiyora/core/widgets/kiyora_controls.dart';
import 'package:kiyora_ui/kiyora_ui.dart' show ActionGroup;

/// Deterministic token and interaction geometry baseline with shipped glyphs.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    final loader = FontLoader('packages/kiyora_ui/Noto Sans');
    for (final weight in ['Regular', 'Medium', 'Bold']) {
      loader.addFont(
        rootBundle.load('packages/kiyora_ui/fonts/NotoSans-$weight.ttf'),
      );
    }
    await loader.load();
    final icons = FontLoader('MaterialIcons')
      ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
    await icons.load();
  });
  for (final brightness in [Brightness.dark, Brightness.light]) {
    testWidgets('OLED controls ${brightness.name} golden', (tester) async {
      tester.view.physicalSize = const Size(393, 500);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: kiyoraTheme(brightness),
          home: RepaintBoundary(
            key: const ValueKey('kiyora-golden-surface'),
            child: Scaffold(
              body: Padding(
                padding: const EdgeInsets.all(KiyoraMetrics.space16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const KiyoraSectionHeader(title: 'Ваша медиатека'),
                    const SizedBox(height: KiyoraMetrics.space16),
                    Row(
                      children: [
                        KiyoraFilterChip(
                          label: 'Композиции',
                          selected: true,
                          onTap: () {},
                        ),
                        const SizedBox(width: KiyoraMetrics.space8),
                        KiyoraFilterChip(
                          label: 'Плейлисты',
                          selected: false,
                          onTap: () {},
                        ),
                      ],
                    ),
                    const SizedBox(height: KiyoraMetrics.space16),
                    KiyoraTrackRow(
                      title: 'Воспроизведение',
                      artist: 'KIYORA',
                      artwork: const KiyoraSkeleton(height: 48),
                      selected: true,
                      trailing: KiyoraIconButton(
                        tooltip: 'Действия',
                        icon: Icons.more_horiz,
                        onPressed: () {},
                      ),
                    ),
                    const SizedBox(height: KiyoraMetrics.space8),
                    KiyoraTrackRow(
                      title: 'Композиция',
                      artist: 'Исполнитель',
                      artwork: const KiyoraSkeleton(height: 48),
                      trailing: KiyoraIconButton(
                        tooltip: 'Добавить в любимые',
                        icon: Icons.favorite_border,
                        onPressed: () {},
                      ),
                    ),
                    const SizedBox(height: KiyoraMetrics.space16),
                    ActionGroup(
                      children: [
                        KiyoraPrimaryButton(
                          label: 'Воспроизвести',
                          icon: Icons.play_arrow,
                          onPressed: () {},
                        ),
                        KiyoraSecondaryButton(
                          label: 'Сохранить',
                          onPressed: () {},
                        ),
                      ],
                    ),
                    const SizedBox(height: KiyoraMetrics.space24),
                    const KiyoraSkeleton(height: 56),
                  ],
                ),
              ),
            ),
          ),
        ),
      );

      expect(find.byType(KiyoraFilterChip), findsNWidgets(2));
      expect(find.byType(KiyoraTrackRow), findsNWidgets(2));
      expect(
        tester
            .getSize(find.widgetWithText(KiyoraFilterChip, 'Композиции'))
            .height,
        KiyoraMetrics.interactiveTarget,
      );
      expect(tester.takeException(), isNull);
      await expectLater(
        find.byKey(const ValueKey('kiyora-golden-surface')),
        matchesGoldenFile(
          'goldens/kiyora_oled_controls_${brightness.name}.png',
        ),
      );
    });
  }
}
