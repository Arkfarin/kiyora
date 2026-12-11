import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/theme/kiyora_motion.dart';
import 'package:kiyora/core/theme/kiyora_theme.dart';
import 'package:kiyora/core/widgets/equalizer_indicator.dart';

void main() {
  List<double> heights(WidgetTester tester) {
    final bars = find.descendant(
      of: find.byType(KiyoraEqualizerIndicator),
      matching: find.byType(Container),
    );
    return [for (var i = 0; i < 3; i++) tester.getSize(bars.at(i)).height];
  }

  testWidgets('equalizer runs only for a visible playing track', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: kiyoraTheme(Brightness.dark),
        home: const KiyoraEqualizerIndicator(active: true),
      ),
    );
    final initial = heights(tester);
    await tester.pump(const Duration(milliseconds: 120));
    expect(heights(tester), isNot(initial));

    await tester.pumpWidget(
      MaterialApp(
        theme: kiyoraTheme(Brightness.dark),
        home: const KiyoraEqualizerIndicator(active: false),
      ),
    );
    await tester.pump(const Duration(milliseconds: 120));
    final paused = heights(tester);
    await tester.pump(const Duration(milliseconds: 400));
    expect(heights(tester), paused);
    expect(find.byType(KiyoraEqualizerIndicator), findsOneWidget);
  });

  testWidgets('reduce motion and minimal intensity keep marker static', (
    tester,
  ) async {
    for (final reduced in [true, false]) {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(
        MaterialApp(
          theme: kiyoraTheme(
            Brightness.dark,
            motion: reduced
                ? KiyoraMotionIntensity.expressive
                : KiyoraMotionIntensity.minimal,
          ),
          home: MediaQuery(
            data: MediaQueryData(disableAnimations: reduced),
            child: const KiyoraEqualizerIndicator(active: true),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 400));
      final before = heights(tester);
      await tester.pump(const Duration(milliseconds: 350));
      expect(heights(tester), before);
    }
  });

  testWidgets('parent lifecycle TickerMode stops and restarts the marker', (
    tester,
  ) async {
    Widget scene(bool visible) => MaterialApp(
      theme: kiyoraTheme(Brightness.dark),
      home: TickerMode(
        enabled: visible,
        child: const KiyoraEqualizerIndicator(active: true),
      ),
    );

    await tester.pumpWidget(scene(true));
    final initial = heights(tester);
    await tester.pump(const Duration(milliseconds: 120));
    expect(heights(tester), isNot(initial));

    await tester.pumpWidget(scene(false));
    final hidden = heights(tester);
    await tester.pump(const Duration(milliseconds: 400));
    expect(heights(tester), hidden);

    await tester.pumpWidget(scene(true));
    final resumed = heights(tester);
    await tester.pump(const Duration(milliseconds: 120));
    expect(heights(tester), isNot(resumed));
  });
}
