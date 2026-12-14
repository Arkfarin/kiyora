import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora_ui/kiyora_ui.dart';
import 'package:material_ui/material_ui.dart';

Widget app({bool reducedMotion = false}) => MaterialApp(
  theme: kiyoraTheme(Brightness.dark),
  home: MediaQuery(
    data: MediaQueryData(
      size: const Size(390, 800),
      disableAnimations: reducedMotion,
    ),
    child: Scaffold(
      body: Builder(
        builder: (context) => TextButton(
          onPressed: () => showKiyoraPlayerSheet<void>(
            context,
            builder: (_) => const Text('Содержимое очереди'),
          ),
          child: const Text('Показать очередь'),
        ),
      ),
    ),
  ),
);

void main() {
  testWidgets('player sheet opens and dismisses with a downward drag', (
    tester,
  ) async {
    await tester.pumpWidget(app());
    await tester.tap(find.text('Показать очередь'));
    await tester.pumpAndSettle();
    expect(find.text('Содержимое очереди'), findsOneWidget);
    await tester.drag(
      find.byKey(const ValueKey('kiyora-player-sheet-handle')),
      const Offset(0, 450),
    );
    await tester.pumpAndSettle();
    expect(find.text('Содержимое очереди'), findsNothing);
  });

  testWidgets('reduced motion allows opening and closing without animation', (
    tester,
  ) async {
    await tester.pumpWidget(app(reducedMotion: true));
    await tester.tap(find.text('Показать очередь'));
    await tester.pump();
    expect(find.text('Содержимое очереди'), findsOneWidget);
    expect(tester.hasRunningAnimations, isFalse);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Содержимое очереди'), findsNothing);
  });
}
