import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora_ui/kiyora_ui.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('narrow waveform preserves energy and silence, not peaks', (
    tester,
  ) async {
    final theme = kiyoraTheme(Brightness.dark);
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        home: Scaffold(
          body: ObsidianWaveformTrack(
            samples: const [0, 0, 1, 0, 0, 0, 0, 0],
            progress: 0,
            slider: Slider(value: 0, onChanged: (_) {}),
          ),
        ),
      ),
    );
    final painter = tester
        .widgetList<CustomPaint>(
          find.descendant(
            of: find.byType(ObsidianWaveformTrack),
            matching: find.byType(CustomPaint),
          ),
        )
        .firstWhere((widget) => widget.painter != null)
        .painter!;
    final canvas = TestRecordingCanvas();
    painter.paint(canvas, const Size(8, 48));
    final bars = canvas.invocations
        .map((record) => record.invocation)
        .where((call) => call.memberName == #drawRRect)
        .toList();
    expect(bars, hasLength(2));
    expect(
      (bars[0].positionalArguments.first as RRect).height,
      closeTo(22, .01),
    );
    expect((bars[1].positionalArguments.first as RRect).height, 2);
    final inactive = theme.extension<KiyoraColors>()!.border;
    expect(
      bars.map((bar) => (bar.positionalArguments[1] as Paint).color.toARGB32()),
      everyElement(inactive.toARGB32()),
    );
  });
}
