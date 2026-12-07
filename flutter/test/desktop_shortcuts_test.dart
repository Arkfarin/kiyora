import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/app/music_shell.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/core/theme/kiyora_theme.dart';

import 'backend_controller_test.dart' show TestApi;
import 'desktop_shell_test.dart' show EmptyLibrary;

class _ShortcutController extends BackendController {
  final commands = <api.Transport>[];

  @override
  Future<void> transport(api.Transport action) async => commands.add(action);
}

Future<void> _shortcut(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(key);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'remapped shortcut operates the queue without keeping old binding',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      RustLib.initMock(api: EmptyLibrary());
      final backend = _ShortcutController()..session = TestApi.session;
      addTearDown(() async {
        await backend.close();
        RustLib.dispose();
      });
      backend.queue.value = api.Queue(
        id: 'queue',
        revision: BigInt.one,
        total: BigInt.one,
        shuffle: false,
        repeat: api.Repeat.off,
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: kiyoraTheme(Brightness.dark),
          home: MusicShell(
            backend: backend,
            themeMode: ThemeMode.dark,
            onThemeChanged: (_) {},
            shortcutOverrides: const {'next': 'Ctrl+J'},
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _shortcut(tester, LogicalKeyboardKey.keyJ);
      expect(backend.commands, [const api.Transport.next()]);
      await _shortcut(tester, LogicalKeyboardKey.arrowRight);
      expect(backend.commands, hasLength(1));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('desktop queue shortcuts honor focus and disabled queue', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1120, 760);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    RustLib.initMock(api: EmptyLibrary());
    final backend = _ShortcutController()..session = TestApi.session;
    addTearDown(() async {
      await backend.close();
      RustLib.dispose();
    });
    backend.queue.value = api.Queue(
      id: 'queue',
      revision: BigInt.one,
      total: BigInt.one,
      shuffle: false,
      repeat: api.Repeat.off,
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: kiyoraTheme(Brightness.dark),
        home: MusicShell(
          backend: backend,
          themeMode: ThemeMode.dark,
          onThemeChanged: (_) {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    await _shortcut(tester, LogicalKeyboardKey.arrowRight);
    await _shortcut(tester, LogicalKeyboardKey.arrowLeft);
    expect(backend.commands, [
      const api.Transport.next(),
      const api.Transport.previous(),
    ]);

    await _shortcut(tester, LogicalKeyboardKey.keyL);
    expect(find.text('Моя медиатека'), findsWidgets);
    await _shortcut(tester, LogicalKeyboardKey.comma);
    expect(find.text('Настройки'), findsWidgets);

    await _shortcut(tester, LogicalKeyboardKey.keyK);
    expect(find.text('Поиск'), findsWidgets);
    expect(find.byType(TextField), findsWidgets);
    await tester.enterText(find.byType(TextField).first, 'hello world');
    await tester.pump();
    await _shortcut(tester, LogicalKeyboardKey.arrowLeft);
    await _shortcut(tester, LogicalKeyboardKey.arrowRight);
    expect(backend.commands, hasLength(2));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('desktop skip key is inert when no queue is loaded', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    RustLib.initMock(api: EmptyLibrary());
    final backend = _ShortcutController()..session = TestApi.session;
    addTearDown(() async {
      await backend.close();
      RustLib.dispose();
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: kiyoraTheme(Brightness.dark),
        home: MusicShell(
          backend: backend,
          themeMode: ThemeMode.dark,
          onThemeChanged: (_) {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _shortcut(tester, LogicalKeyboardKey.arrowRight);
    expect(backend.commands, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
