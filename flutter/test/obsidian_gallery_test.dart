import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora/obsidian_gallery.dart';
import 'package:kiyora_ui/kiyora_ui.dart';
import 'package:material_ui/material_ui.dart';

const _surface = ValueKey('gallery-surface');

void _viewport(WidgetTester tester, Size size) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _pump(
  WidgetTester tester, {
  required GalleryPage page,
  Brightness brightness = Brightness.dark,
  bool linux = false,
  double scale = 1,
  GalleryViewport viewport = GalleryViewport.automatic,
}) async {
  await tester.pumpWidget(
    ObsidianGallery(
      initialPage: page,
      initialBrightness: brightness,
      initialLinuxDensity: linux,
      initialTextScale: scale,
      initialViewport: viewport,
      initialReducedMotion: true,
    ),
  );
  await tester.pumpAndSettle();
}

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

  const cases = [
    (
      'library-android-dark',
      GalleryPage.library,
      Size(393, 852),
      Brightness.dark,
      false,
      1.0,
    ),
    (
      'library-linux-dark',
      GalleryPage.library,
      Size(1280, 800),
      Brightness.dark,
      true,
      1.0,
    ),
    (
      'player-android-dark',
      GalleryPage.player,
      Size(393, 852),
      Brightness.dark,
      false,
      1.0,
    ),
    (
      'player-linux-dark',
      GalleryPage.player,
      Size(1280, 800),
      Brightness.dark,
      true,
      1.0,
    ),
    (
      'settings-linux-light',
      GalleryPage.settings,
      Size(900, 700),
      Brightness.light,
      true,
      1.0,
    ),
    (
      'settings-android-200',
      GalleryPage.settings,
      Size(393, 852),
      Brightness.dark,
      false,
      2.0,
    ),
    (
      'details-android-light',
      GalleryPage.details,
      Size(393, 852),
      Brightness.light,
      false,
      1.0,
    ),
    (
      'controls-linux-dark',
      GalleryPage.controls,
      Size(1280, 800),
      Brightness.dark,
      true,
      1.0,
    ),
    (
      'player-linux-compact',
      GalleryPage.player,
      Size(900, 700),
      Brightness.dark,
      true,
      1.0,
    ),
    (
      'controls-android-light',
      GalleryPage.controls,
      Size(393, 852),
      Brightness.light,
      false,
      1.0,
    ),
    (
      'details-linux-dark',
      GalleryPage.details,
      Size(1280, 800),
      Brightness.dark,
      true,
      1.0,
    ),
  ];

  for (final (name, page, size, brightness, linux, scale) in cases) {
    testWidgets('golden $name', (tester) async {
      _viewport(tester, size);
      await _pump(
        tester,
        page: page,
        brightness: brightness,
        linux: linux,
        scale: scale,
      );
      expect(tester.takeException(), isNull);
      await expectLater(
        find.byKey(_surface),
        matchesGoldenFile('goldens/obsidian/$name.png'),
      );
    });
  }

  testWidgets('transport, seek, favorite, and waveform use local state', (
    tester,
  ) async {
    _viewport(tester, const Size(1280, 900));
    await _pump(tester, page: GalleryPage.player, linux: true);
    final transport = find.byKey(const ValueKey('gallery-transport'));
    ObsidianTransport state() => tester.widget<ObsidianTransport>(transport);
    expect(state().playing, false);
    await tester.tap(
      find
          .descendant(
            of: transport,
            matching: find.bySemanticsLabel('Воспроизвести'),
          )
          .first,
    );
    await tester.pumpAndSettle();
    expect(state().playing, true);
    await tester.tap(
      find.descendant(
        of: transport,
        matching: find.byTooltip('Следующая композиция'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Медленная орбита'), findsWidgets);
    await tester.tap(find.byKey(const ValueKey('gallery-player-favorite')));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<KiyoraIconButton>(
            find.byKey(const ValueKey('gallery-player-favorite')),
          )
          .selected,
      true,
    );
    final seek = find.byKey(const ValueKey('gallery-seek'));
    final slider = find.descendant(of: seek, matching: find.byType(Slider));
    await tester.tapAt(tester.getCenter(slider));
    await tester.pumpAndSettle();
    expect(tester.widget<ObsidianSeekBar>(seek).progress, closeTo(.5, .07));
    final wave = find.widgetWithText(SettingsSwitchTile, 'Форма волны');
    await tester.ensureVisible(wave);
    await tester.tap(wave);
    await tester.pumpAndSettle();
    expect(tester.widget<ObsidianSeekBar>(seek).samples, isEmpty);
    final repeatOff = find.descendant(
      of: transport,
      matching: find.byTooltip('Повтор выключен'),
    );
    await tester.ensureVisible(repeatOff);
    await tester.tap(repeatOff);
    await tester.pumpAndSettle();
    expect(state().repeat, true);
    expect(state().repeatOne, false);
    await tester.tap(
      find.descendant(of: transport, matching: find.byTooltip('Повтор всех')),
    );
    await tester.pumpAndSettle();
    expect(state().repeatOne, true);
    await tester.tap(
      find.descendant(of: transport, matching: find.byTooltip('Повтор одного')),
    );
    await tester.pumpAndSettle();
    expect(state().repeat, false);
    final buffering = find.widgetWithText(SettingsSwitchTile, 'Буферизация');
    await tester.ensureVisible(buffering);
    await tester.tap(buffering);
    await tester.pump(const Duration(milliseconds: 250));
    expect(state().buffering, true);
    await tester.tap(buffering);
    await tester.pumpAndSettle();
    expect(state().buffering, false);
    expect(tester.takeException(), isNull);
  });

  testWidgets('settings selection, switch, theme, preview viewport', (
    tester,
  ) async {
    _viewport(tester, const Size(1280, 900));
    await _pump(tester, page: GalleryPage.settings, linux: true);
    final normalization = find.byKey(const ValueKey('gallery-normalization'));
    await tester.ensureVisible(normalization);
    await tester.tap(normalization);
    await tester.pumpAndSettle();
    expect(tester.widget<SettingsSwitchTile>(normalization).value, true);
    final theme = find.byKey(const ValueKey('gallery-settings-theme'));
    await tester.ensureVisible(theme);
    await tester.tap(theme);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Светлая').last);
    await tester.pumpAndSettle();
    expect(Theme.of(tester.element(theme)).brightness, Brightness.light);

    await tester.tap(find.byKey(const ValueKey('gallery-preview-options')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('gallery-viewport')));
    await tester.pumpAndSettle();
    await tester.tap(find.text(GalleryViewport.phone.label).last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('gallery-density')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Android').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('gallery-scale')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('130%').last);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Готово'));
    await tester.tap(find.text('Готово'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('gallery-resize')), findsNothing);
    final pageContext = tester.element(
      find.byKey(const ValueKey('gallery-page-settings')),
    );
    expect(MediaQuery.sizeOf(pageContext), const Size(393, 852));
    expect(MediaQuery.textScalerOf(pageContext).scale(10), 13);
    expect(
      ObsidianDensity.of(pageContext).pageInset,
      ObsidianDensity.android.pageInset,
    );
    expect(Theme.of(pageContext).platform, TargetPlatform.android);
    expect(tester.takeException(), isNull);
  });

  testWidgets('library search filters and recovers empty results', (
    tester,
  ) async {
    _viewport(tester, const Size(1280, 1000));
    await _pump(tester, page: GalleryPage.library, linux: true);
    final search = find.byKey(const ValueKey('gallery-search'));
    await tester.ensureVisible(search);
    await tester.enterText(search, 'не существует');
    await tester.pumpAndSettle();
    expect(find.text('Ничего не найдено'), findsOneWidget);
    expect(find.byKey(const ValueKey('gallery-track-0')), findsNothing);
    await tester.ensureVisible(find.text('Очистить поиск'));
    await tester.tap(find.text('Очистить поиск'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('gallery-track-0')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('control loading is disabled until explicitly completed', (
    tester,
  ) async {
    _viewport(tester, const Size(900, 700));
    await _pump(tester, page: GalleryPage.controls, linux: true);
    final button = find.byKey(const ValueKey('gallery-loading-button'));
    await tester.ensureVisible(button);
    await tester.tap(button);
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.widget<ObsidianButton>(button).loading, true);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    final done = find.text('Завершить загрузку');
    await tester.ensureVisible(done);
    await tester.tap(done);
    await tester.pumpAndSettle();
    expect(tester.widget<ObsidianButton>(button).loading, false);
    expect(tester.takeException(), isNull);
  });

  testWidgets('phone navigation, queue, overflow, and confirmation', (
    tester,
  ) async {
    _viewport(tester, const Size(393, 852));
    await _pump(tester, page: GalleryPage.library);
    for (final page in GalleryPage.values) {
      final nav = find.byKey(ValueKey('gallery-nav-${page.name}'));
      expect(nav.hitTestable(), findsOneWidget);
      await tester.tap(nav);
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('gallery-page-${page.name}')), findsOneWidget);
    }
    await tester.tap(find.byKey(const ValueKey('gallery-nav-player')));
    await tester.pumpAndSettle();
    final queue = find.text('Очередь');
    await tester.ensureVisible(queue);
    await tester.tap(queue);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Далеко отсюда').last);
    await tester.pumpAndSettle();
    expect(find.text('Далеко отсюда'), findsWidgets);
    final menu = find.byTooltip('Дополнительные действия');
    await tester.ensureVisible(menu);
    await tester.tap(menu);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Удалить').last);
    await tester.pumpAndSettle();
    expect(find.text('Удалить композицию?'), findsOneWidget);
    await tester.tap(find.text('Отмена'));
    await tester.pumpAndSettle();
    expect(find.text('Удалить композицию?'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  // Stress the package's actual components instead of wrapping scaled text
  // in a smaller text scaler to hide overflow.
  for (final page in GalleryPage.values) {
    testWidgets('compact 320 x 780, 200% text: ${page.name}', (tester) async {
      _viewport(tester, const Size(320, 780));
      await _pump(tester, page: page, scale: 2);
      expect(tester.takeException(), isNull);
      // SingleChildScrollView lays out the complete page, including content
      // below the fold. This also exercises the compact layout selection.
      final content = find.byKey(ValueKey('gallery-page-${page.name}'));
      expect(content, findsOneWidget);
    });
  }
}
