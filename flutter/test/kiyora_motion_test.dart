import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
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
