import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora_ui/kiyora_ui.dart';
import 'package:material_ui/material_ui.dart';

Widget _host({
  required double width,
  required double scale,
  required Widget child,
  Brightness brightness = Brightness.dark,
}) => MaterialApp(
  theme: kiyoraTheme(brightness),
  builder: (context, content) => MediaQuery(
    data: MediaQuery.of(
      context,
    ).copyWith(textScaler: TextScaler.linear(scale), disableAnimations: true),
    child: content!,
  ),
  home: Scaffold(
    body: Align(
      alignment: Alignment.topLeft,
      child: SizedBox(
        width: width,
        child: SingleChildScrollView(child: child),
      ),
    ),
  ),
);

void _insideWidth(WidgetTester tester, Finder finder, double width) {
  final rect = tester.getRect(finder);
  expect(rect.left, greaterThanOrEqualTo(-0.01));
  expect(rect.right, lessThanOrEqualTo(width + 0.01));
  expect(rect.height, greaterThanOrEqualTo(KiyoraMetrics.interactiveTarget));
}

void main() {
  testWidgets(
    'group remains tappable across widths, text scales and tooltips',
    (tester) async {
      final taps = [0, 0, 0];
      for (final width in [
        96.0,
        240.0,
        320.0,
        360.0,
        393.0,
        412.0,
        600.0,
        800.0,
      ]) {
        for (final scale in [1.0, 1.15, 1.3, 1.5, 2.0, 3.0]) {
          final keys = [
            const ValueKey('action-0'),
            const ValueKey('action-1'),
            const ValueKey('action-2'),
          ];
          await tester.pumpWidget(
            _host(
              width: width,
              scale: scale,
              child: ActionGroup(
                minActionWidth: 96,
                children: [
                  Tooltip(
                    message: 'Воспроизвести композицию',
                    child: ObsidianButton(
                      key: keys[0],
                      icon: Icons.play_arrow,
                      label: 'Воспроизвести',
                      onPressed: () => taps[0]++,
                    ),
                  ),
                  ObsidianButton(
                    key: keys[1],
                    icon: Icons.queue_music,
                    label: 'Добавить в очередь',
                    onPressed: () => taps[1]++,
                  ),
                  ObsidianButton(
                    key: keys[2],
                    label: 'Применить',
                    onPressed: () => taps[2]++,
                  ),
                ],
              ),
            ),
          );

          for (final key in keys) {
            _insideWidth(tester, find.byKey(key), width);
          }
          expect(
            tester.takeException(),
            isNull,
            reason: 'ActionGroup width=$width scale=$scale',
          );
          if (width == 96) {
            expect(
              tester.getTopLeft(find.byKey(keys[1])).dy,
              greaterThan(tester.getTopLeft(find.byKey(keys[0])).dy),
            );
          }
        }
      }
      for (final key in [
        const ValueKey('action-0'),
        const ValueKey('action-1'),
        const ValueKey('action-2'),
      ]) {
        await tester.ensureVisible(find.byKey(key));
        await tester.tap(find.byKey(key));
      }
      expect(taps, [1, 1, 1]);
    },
  );

  testWidgets('equal-width row keeps single-line buttons the same height', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(
        width: 600,
        scale: 1,
        child: ActionGroup(
          children: [
            Tooltip(
              message: 'Воспроизвести',
              child: ObsidianButton(
                key: const ValueKey('wide-first'),
                label: 'Играть',
                icon: Icons.play_arrow,
                onPressed: () {},
              ),
            ),
            ObsidianButton(
              key: const ValueKey('wide-second'),
              label: 'Сохранить',
              icon: Icons.save_outlined,
              onPressed: () {},
            ),
          ],
        ),
      ),
    );
    final first = find.byKey(const ValueKey('wide-first'));
    final second = find.byKey(const ValueKey('wide-second'));
    expect(tester.getTopLeft(first).dy, tester.getTopLeft(second).dy);
    expect(tester.getSize(first), tester.getSize(second));
    expect(tester.getSize(first).height, greaterThanOrEqualTo(48));
    expect(tester.takeException(), isNull);
  });

  testWidgets('action bar menu and primary stay within narrow viewports', (
    tester,
  ) async {
    for (final width in [
      96.0,
      120.0,
      240.0,
      320.0,
      360.0,
      393.0,
      412.0,
      600.0,
    ]) {
      for (final scale in [1.0, 1.15, 1.3, 1.5, 2.0, 3.0]) {
        await tester.pumpWidget(
          _host(
            width: width,
            scale: scale,
            child: AdaptiveActionBar(
              primary: ObsidianButton(
                key: const ValueKey('primary'),
                label: 'Очередь',
                icon: Icons.queue_music_rounded,
                onPressed: () {},
              ),
              secondary: [
                ObsidianButton(
                  key: const ValueKey('secondary'),
                  label: 'Сведения о композиции',
                  icon: Icons.info_outline,
                  onPressed: () {},
                ),
              ],
              overflow: [
                ObsidianMenuAction(label: 'Подробнее', onPressed: () {}),
              ],
            ),
          ),
        );
        _insideWidth(tester, find.byKey(const ValueKey('primary')), width);
        if (find.byKey(const ValueKey('secondary')).evaluate().isNotEmpty) {
          _insideWidth(tester, find.byKey(const ValueKey('secondary')), width);
        }
        _insideWidth(tester, find.byType(PopupMenuButton<int>), width);
        expect(
          tester.takeException(),
          isNull,
          reason: 'AdaptiveActionBar width=$width scale=$scale',
        );
      }
    }
  });

  testWidgets('accessible loading/disabled labels and menu activation', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    var pressed = 0;
    var selected = 0;
    await tester.pumpWidget(
      _host(
        width: 240,
        scale: 2,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            AdaptiveActionBar(
              primary: ObsidianButton(
                label: 'Воспроизвести',
                icon: Icons.play_arrow,
                onPressed: () => pressed++,
              ),
              secondary: [const ObsidianButton(label: 'Заблокировано')],
              overflow: [
                ObsidianMenuAction(
                  label: 'Открыть сведения',
                  onPressed: () => selected++,
                ),
                const ObsidianMenuAction(label: 'Недоступно', onPressed: null),
              ],
            ),
            const ObsidianButton(label: 'Сохранить', loading: true),
          ],
        ),
      ),
    );

    expect(find.bySemanticsLabel('Воспроизвести'), findsOneWidget);
    expect(find.bySemanticsLabel('Заблокировано'), findsNothing);
    expect(find.bySemanticsLabel('Сохранить, загрузка'), findsOneWidget);
    await tester.tap(find.text('Сохранить'));
    expect(pressed, 0);
    await tester.tap(find.text('Воспроизвести'));
    expect(pressed, 1);
    await tester.tap(find.byType(PopupMenuButton<int>));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Недоступно'), findsOneWidget);
    expect(
      tester
          .widget<PopupMenuItem<int>>(
            find.widgetWithText(PopupMenuItem<int>, 'Заблокировано'),
          )
          .enabled,
      isFalse,
    );
    await tester.tap(find.text('Открыть сведения'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(selected, 1);
    semantics.dispose();
  });

  testWidgets('secondary action moves to overflow only below its row width', (
    tester,
  ) async {
    var lyricToggles = 0;
    for (final (width, scale, collapsed) in [
      (320.0, 1.0, true),
      (361.0, 1.0, true),
      (412.0, 2.0, true),
      (600.0, 1.0, false),
    ]) {
      await tester.pumpWidget(
        _host(
          width: width,
          scale: scale,
          child: AdaptiveActionBar(
            primary: ObsidianButton(
              label: 'Очередь',
              icon: Icons.queue_music_rounded,
              onPressed: () {},
            ),
            secondary: [
              ObsidianButton(
                key: const ValueKey('player-lyrics-toggle'),
                label: 'Текст песни',
                icon: Icons.lyrics_outlined,
                onPressed: () => lyricToggles++,
              ),
            ],
            overflow: [ObsidianMenuAction(label: 'Сведения', onPressed: () {})],
          ),
        ),
      );
      expect(
        find.byKey(const ValueKey('player-lyrics-toggle')),
        collapsed ? findsNothing : findsOneWidget,
        reason: 'width=$width scale=$scale',
      );
      if (collapsed) {
        await tester.tap(find.byType(PopupMenuButton<int>));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        final lyricAction = find.widgetWithText(
          PopupMenuItem<int>,
          'Текст песни',
        );
        expect(lyricAction, findsOneWidget);
        await tester.tap(lyricAction);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
      } else {
        await tester.tap(find.byKey(const ValueKey('player-lyrics-toggle')));
      }
      expect(tester.takeException(), isNull);
    }
    expect(lyricToggles, 4);
  });

  testWidgets('player keeps its lyrics toggle inline at compact widths', (
    tester,
  ) async {
    for (final (width, scale) in [
      (288.0, 1.0),
      (361.0, 1.0),
      (361.0, 1.5),
      (480.0, 1.5),
    ]) {
      var showingLyrics = false;
      await tester.pumpWidget(
        _host(
          width: width,
          scale: scale,
          child: StatefulBuilder(
            builder: (context, update) => AdaptiveActionBar(
              keepSecondaryInlineWhenCompact: true,
              primary: ObsidianButton(
                label: 'Очередь',
                icon: Icons.queue_music_rounded,
                onPressed: () {},
              ),
              secondary: [
                ObsidianButton(
                  key: const ValueKey('player-lyrics-toggle'),
                  label: showingLyrics ? 'Обложка' : 'Текст песни',
                  compactLabel: showingLyrics ? 'Обложка' : 'Текст',
                  icon: showingLyrics
                      ? Icons.image_outlined
                      : Icons.lyrics_outlined,
                  onPressed: () => update(() => showingLyrics = !showingLyrics),
                ),
              ],
              overflow: [
                ObsidianMenuAction(label: 'Сведения', onPressed: () {}),
              ],
            ),
          ),
        ),
      );
      final toggle = find.byKey(const ValueKey('player-lyrics-toggle'));
      final queue = find
          .descendant(
            of: find.byType(AdaptiveActionBar),
            matching: find.byType(ObsidianButton),
          )
          .first;
      expect(toggle, findsOneWidget, reason: 'width=$width');
      expect(find.text('Текст'), findsOneWidget);
      expect(tester.getSize(toggle).height, greaterThanOrEqualTo(48));
      expect(
        tester.getSize(queue).height,
        tester.getSize(toggle).height,
        reason: 'icon and text actions should match at scale=$scale',
      );
      await tester.tap(toggle);
      await tester.pump();
      expect(toggle, findsOneWidget);
      expect(find.text('Обложка'), findsOneWidget);
      expect(tester.getSize(queue).height, tester.getSize(toggle).height);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('compact dark and expanded light action bar goldens', (
    tester,
  ) async {
    for (final (width, scale, brightness, suffix) in [
      (320.0, 2.0, Brightness.dark, 'compact_dark'),
      (600.0, 1.0, Brightness.light, 'expanded_light'),
    ]) {
      await tester.pumpWidget(
        _host(
          width: width,
          scale: scale,
          brightness: brightness,
          child: RepaintBoundary(
            key: const ValueKey('action-bar-golden'),
            child: AdaptiveActionBar(
              primary: ObsidianButton(
                label: 'Воспроизвести',
                icon: Icons.play_arrow_rounded,
                onPressed: () {},
                variant: ObsidianButtonVariant.primary,
              ),
              secondary: [
                ObsidianButton(
                  label: 'Сохранить',
                  icon: Icons.download_outlined,
                  onPressed: () {},
                ),
              ],
              overflow: [
                ObsidianMenuAction(label: 'Подробнее', onPressed: () {}),
              ],
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      await expectLater(
        find.byKey(const ValueKey('action-bar-golden')),
        matchesGoldenFile('goldens/obsidian_action_bar_$suffix.png'),
      );
    }
  });
}
