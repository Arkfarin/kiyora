import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora_ui/kiyora_ui.dart' show kiyoraPlayerRoute;
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/state/ui_preferences.dart';
import 'package:kiyora/core/theme/kiyora_motion.dart';
import 'package:kiyora/core/theme/kiyora_theme.dart';

void main() {
  testWidgets('expressive intensity enables longer semantic motion', (
    tester,
  ) async {
    Duration? duration;
    await tester.pumpWidget(
      MaterialApp(
        theme: kiyoraTheme(
          Brightness.dark,
          motion: KiyoraMotionIntensity.expressive,
        ),
        home: Builder(
          builder: (context) {
            duration = KiyoraMotion.of(context)
                .duration(context, KiyoraMotionRole.containerTransform);
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    expect(duration, greaterThan(const Duration(milliseconds: 300)));
  });

  testWidgets('Reduce Motion disables every semantic transition', (
    tester,
  ) async {
    final samples = <Duration>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: kiyoraTheme(
          Brightness.dark,
          motion: KiyoraMotionIntensity.expressive,
        ),
        home: MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: Builder(
            builder: (context) {
              final motion = KiyoraMotion.of(context);
              for (final role in KiyoraMotionRole.values) {
                samples.add(motion.duration(context, role));
              }
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );
    expect(samples, isNotEmpty);
    expect(samples.every((duration) => duration == Duration.zero), isTrue);
  });

  testWidgets('fade through can be interrupted by immediate navigation', (
    tester,
  ) async {
    final active = ValueNotifier<int>(0);
    addTearDown(active.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: kiyoraTheme(Brightness.dark),
        home: ValueListenableBuilder<int>(
          valueListenable: active,
          builder: (context, page, _) => KiyoraFadeThrough(
            child: SizedBox(key: ValueKey(page), child: Text('Страница $page')),
          ),
        ),
      ),
    );
    active.value = 1;
    await tester.pump();
    active.value = 2;
    await tester.pump();
    await tester.pumpAndSettle();
    expect(find.text('Страница 2'), findsOneWidget);
    expect(find.text('Страница 0'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'page transitions immediately replace children in Reduce Motion',
    (tester) async {
      for (final sharedAxis in [false, true]) {
        Widget page(int index) => MaterialApp(
          theme: kiyoraTheme(Brightness.dark),
          home: MediaQuery(
            data: const MediaQueryData(disableAnimations: true),
            child: sharedAxis
                ? KiyoraSharedAxis(
                    reverse: true,
                    child: Text('Page $index', key: ValueKey(index)),
                  )
                : KiyoraFadeThrough(
                    child: Text('Page $index', key: ValueKey(index)),
                  ),
          ),
        );
        await tester.pumpWidget(page(0));
        await tester.pumpWidget(page(1));
        expect(find.text('Page 0'), findsNothing);
        expect(find.text('Page 1'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
  );

  testWidgets('shared axis reverses the incoming horizontal direction', (
    tester,
  ) async {
    Future<double> incomingX(bool reverse) async {
      Widget page(int index) => MaterialApp(
        theme: kiyoraTheme(Brightness.dark),
        home: Center(
          child: KiyoraSharedAxis(
            reverse: reverse,
            child: SizedBox(
              key: ValueKey(index),
              width: 100,
              height: 100,
              child: Text('Page $index'),
            ),
          ),
        ),
      );
      await tester.pumpWidget(page(0));
      await tester.pumpWidget(page(1));
      await tester.pump(const Duration(milliseconds: 130));
      final moving = tester.getCenter(find.byKey(const ValueKey(1))).dx;
      await tester.pumpAndSettle();
      final settled = tester.getCenter(find.byKey(const ValueKey(1))).dx;
      await tester.pumpWidget(const SizedBox.shrink());
      return moving - settled;
    }

    expect(await incomingX(false), greaterThan(0));
    expect(await incomingX(true), lessThan(0));
  });

  testWidgets('shared axis can reverse before navigation settles', (
    tester,
  ) async {
    final active = ValueNotifier<int>(0);
    addTearDown(active.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: kiyoraTheme(Brightness.dark),
        home: ValueListenableBuilder<int>(
          valueListenable: active,
          builder: (context, page, _) => KiyoraSharedAxis(
            reverse: page == 0,
            child: SizedBox(key: ValueKey(page), child: Text('Детали $page')),
          ),
        ),
      ),
    );
    active.value = 1;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    active.value = 0;
    await tester.pump();
    await tester.pumpAndSettle();
    expect(find.text('Детали 0'), findsOneWidget);
    expect(find.text('Детали 1'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('player route preserves open, close and motion intensity', (
    tester,
  ) async {
    PageRoute<void>? route;
    await tester.pumpWidget(
      MaterialApp(
        theme: kiyoraTheme(
          Brightness.dark,
          motion: KiyoraMotionIntensity.expressive,
        ),
        home: Builder(
          builder: (context) => Center(
            child: TextButton(
              onPressed: () {
                route = kiyoraPlayerRoute<void>(
                  context,
                  builder: (context) => Scaffold(
                    body: Center(
                      child: TextButton(
                        onPressed: () => Navigator.of(context).pop(),
                        child: const Text('Закрыть плеер'),
                      ),
                    ),
                  ),
                );
                Navigator.of(context).push(route!);
              },
              child: const Text('Открыть плеер'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Открыть плеер'));
    await tester.pumpAndSettle();
    expect(route!.transitionDuration, const Duration(milliseconds: 405));
    expect(route!.reverseTransitionDuration, const Duration(milliseconds: 324));
    expect(find.text('Закрыть плеер'), findsOneWidget);
    await tester.tap(find.text('Закрыть плеер'));
    await tester.pumpAndSettle();
    expect(find.text('Закрыть плеер'), findsNothing);
    expect(find.text('Открыть плеер'), findsOneWidget);
  });

  test(
    'motion preference is validated and persisted independently of colors',
    () async {
      final temp = await Directory.systemTemp.createTemp('kiyora-motion-');
      addTearDown(() => temp.delete(recursive: true));
      final store = UiPreferencesStore(File('${temp.path}/ui.json'));
      await store.setMotionIntensity('expressive');
      final loaded = UiPreferencesStore(store.file);
      await loaded.load();
      expect(loaded.value.motionIntensity, 'expressive');
      expect(loaded.value.theme, 'system');
      expect(
        UiPreferences.fromJson({'motionIntensity': 'unknown'}).motionIntensity,
        'standard',
      );
    },
  );

  test('OLED Blue tokens remain fixed for either motion intensity', () {
    final minimal = kiyoraTheme(
      Brightness.dark,
      motion: KiyoraMotionIntensity.minimal,
    );
    final expressive = kiyoraTheme(
      Brightness.dark,
      motion: KiyoraMotionIntensity.expressive,
    );
    expect(minimal.scaffoldBackgroundColor, const Color(0xFF000000));
    expect(expressive.scaffoldBackgroundColor, const Color(0xFF000000));
    expect(minimal.colorScheme.primary, const Color(0xFF3B82F6));
    expect(expressive.colorScheme.primary, const Color(0xFF3B82F6));
  });
}
