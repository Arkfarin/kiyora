import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/app/music_shell.dart';
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/routing/navigation.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/core/state/ui_preferences.dart';
import 'package:kiyora/core/theme/kiyora_theme.dart';
import 'package:kiyora/core/widgets/kiyora_controls.dart';
import 'package:kiyora/features/library/library_view.dart';
import 'package:kiyora/features/library/track_details.dart';
import 'package:kiyora/features/queue/queue_view.dart';

import 'backend_controller_test.dart' show TestApi;
import 'desktop_shell_test.dart' show EmptyLibrary;

void main() {
  test(
    'desktop layout and window flags round-trip with legacy preferences',
    () async {
      final dir = await Directory.systemTemp.createTemp('kiyora-layout-');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/ui-preferences.json');
      await file.writeAsString(
        jsonEncode({
          'theme': 'dark',
          'width': 1280,
          'height': 800,
          'maximized': false,
          'searchHistory': {
            'first': ['Music'],
          },
        }),
      );
      final store = UiPreferencesStore(file);
      await store.load();
      expect(store.value.desktopLayouts, isEmpty);
      expect(store.value.minimized, isFalse);
      expect(store.value.fullscreen, isFalse);
      const first = DesktopLayout(
        leftWidth: 389.5,
        rightWidth: 370,
        compact: true,
        panel: 'lyrics',
        page: 'playlist',
        id: 'playlist-id',
        title: 'Songs',
        libraryFilter: 'albums',
        searchFilter: 'artists',
        sidebarFilter: 'downloaded',
      );
      const second = DesktopLayout(page: 'favorites', panel: 'queue');
      await Future.wait([
        store.setDesktopLayout('first', first),
        store.setWindow({'width': 1400, 'height': 900, 'maximized': true}),
        store.setDesktopLayout('second', second),
        store.setWindow({'fullscreen': true, 'minimized': true}),
        store.setTheme('light'),
      ]);
      final reopened = UiPreferencesStore(file);
      await reopened.load();
      expect(reopened.value.desktopLayouts['first']!.toJson(), first.toJson());
      expect(
        reopened.value.desktopLayouts['second']!.toJson(),
        second.toJson(),
      );
      expect(reopened.value.width, 1400);
      expect(reopened.value.height, 900);
      expect(reopened.value.maximized, isTrue);
      expect(reopened.value.fullscreen, isTrue);
      expect(reopened.value.minimized, isTrue);
      expect(reopened.value.theme, 'light');
      expect(reopened.value.searchHistory['first'], ['Music']);
      await reopened.setWindow({'fullscreen': false, 'minimized': false});
      final normal = UiPreferencesStore(file);
      await normal.load();
      expect(normal.value.fullscreen, isFalse);
      expect(normal.value.minimized, isFalse);
      expect(normal.value.maximized, isTrue);
      expect(normal.value.desktopLayouts['first']!.toJson(), first.toJson());
    },
  );

  test('malformed layout falls back without losing other preferences', () {
    final prefs = UiPreferences.fromJson({
      'theme': 'dark',
      'desktopLayouts': {
        'profile': {
          'leftWidth': -100,
          'rightWidth': 'wide',
          'compact': 'yes',
          'panel': 'unknown',
          'page': 'playlist',
          'libraryFilter': 'future',
          'searchFilter': 'albums',
        },
      },
    });
    final layout = prefs.desktopLayouts['profile']!;
    expect(layout.leftWidth, 220);
    expect(layout.rightWidth, 320);
    expect(layout.compact, isFalse);
    expect(layout.panel, isNull);
    expect(layout.page, 'home');
    expect(layout.libraryFilter, 'tracks');
    expect(layout.searchFilter, 'albums');
    expect(prefs.theme, 'dark');
  });

  testWidgets(
    'desktop preferences restore actual widths, page, filters and context after restart',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1600, 900);
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      RustLib.initMock(api: EmptyLibrary());
      final backend = BackendController()..session = TestApi.session;
      addTearDown(() async {
        await backend.close();
        RustLib.dispose();
      });

      var saved = const DesktopLayout(
        leftWidth: 360,
        rightWidth: 380,
        page: 'library',
        panel: 'queue',
        libraryFilter: 'albums',
        sidebarFilter: 'artists',
        searchFilter: 'playlists',
      );
      var writes = 0;
      Future<void> mount() async {
        await tester.pumpWidget(
          MaterialApp(
            theme: kiyoraTheme(Brightness.dark),
            home: MusicShell(
              backend: backend,
              themeMode: ThemeMode.dark,
              onThemeChanged: (_) {},
              desktopLayout: saved,
              onDesktopLayoutChanged: (layout) {
                saved = layout;
                writes++;
              },
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      Finder sidebar() => find.byWidgetPredicate(
        (w) =>
            w is LibraryView &&
            w.location.destination == Destination.library &&
            w.key == null,
      );
      Finder center() => find.byWidgetPredicate(
        (w) =>
            w is LibraryView &&
            w.location.destination == Destination.library &&
            w.key != null,
      );
      Finder leftHandle() =>
          find.byKey(const ValueKey('desktop-left-panel-resize'));
      Finder rightHandle() =>
          find.byKey(const ValueKey('desktop-right-panel-resize'));

      await mount();
      expect(tester.getSize(sidebar()).width, 360);
      expect(tester.getSize(find.byType(QueueView)).width, 380);
      expect(
        tester.widget<LibraryView>(center()).initialFilter,
        LibraryFilter.albums,
      );
      expect(
        tester.widget<LibraryView>(sidebar()).initialFilter,
        LibraryFilter.artists,
      );
      expect(writes, 0);
      // Context tabs switch directly and keep the active panel in the
      // existing per-profile desktop layout, even when clicked twice.
      final playingTab = find.byKey(const ValueKey('desktop-context-playing'));
      final queueTab = find.byKey(const ValueKey('desktop-context-queue'));
      await tester.tap(playingTab);
      await tester.pumpAndSettle();
      expect(saved.panel, 'playing');
      expect(find.byType(TrackDetails), findsOneWidget);
      final tabWrites = writes;
      await tester.tap(playingTab);
      await tester.pumpAndSettle();
      expect(writes, tabWrites);
      expect(find.byType(TrackDetails), findsOneWidget);
      await tester.tap(queueTab);
      await tester.pumpAndSettle();
      expect(saved.panel, 'queue');
      expect(find.byType(QueueView), findsOneWidget);
      await tester.drag(leftHandle(), const Offset(35, 0));
      await tester.pumpAndSettle();
      await tester.drag(rightHandle(), const Offset(40, 0));
      await tester.pumpAndSettle();
      final preferredLeft = saved.leftWidth;
      final preferredRight = saved.rightWidth;
      expect(preferredLeft, greaterThan(360));
      expect(preferredRight, lessThan(380));
      expect(tester.getSize(sidebar()).width, preferredLeft);
      expect(tester.getSize(find.byType(QueueView)).width, preferredRight);

      final beforeResize = writes;
      tester.view.physicalSize = const Size(900, 720);
      await tester.pumpAndSettle();
      expect(find.byType(QueueView), findsNothing);
      expect(leftHandle(), findsNothing);
      expect(rightHandle(), findsNothing);
      expect(writes, beforeResize);
      tester.view.physicalSize = const Size(1600, 900);
      await tester.pumpAndSettle();
      expect(tester.getSize(sidebar()).width, preferredLeft);
      expect(tester.getSize(find.byType(QueueView)).width, preferredRight);

      final centerFilter = find.descendant(
        of: center(),
        matching: find.byWidgetPredicate(
          (w) => w is KiyoraFilterChip && w.label == 'Плейлисты',
        ),
      );
      await tester.tap(centerFilter);
      await tester.pumpAndSettle();
      expect(saved.libraryFilter, 'playlists');

      await tester.tap(find.byTooltip('Свернуть медиатеку'));
      await tester.pumpAndSettle();
      expect(saved.compact, isTrue);
      expect(saved.leftWidth, preferredLeft);
      await tester.pumpWidget(const SizedBox.shrink());
      await mount();
      expect(find.byTooltip('Раскрыть медиатеку'), findsOneWidget);
      expect(tester.getSize(find.byType(QueueView)).width, preferredRight);
      expect(
        tester.widget<LibraryView>(center()).initialFilter,
        LibraryFilter.playlists,
      );
      await tester.tap(find.byTooltip('Раскрыть медиатеку'));
      await tester.pumpAndSettle();
      expect(tester.getSize(sidebar()).width, preferredLeft);
      expect(
        tester.widget<LibraryView>(sidebar()).initialFilter,
        LibraryFilter.artists,
      );

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(saved.page, 'search');
      expect(saved.searchFilter, 'playlists');
      await tester.tap(find.byTooltip('Закрыть панель'));
      await tester.pumpAndSettle();
      expect(saved.panel, isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await mount();
      expect(find.byType(QueueView), findsNothing);
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is LibraryView &&
              w.location.destination == Destination.search &&
              w.initialFilter == LibraryFilter.playlists,
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
