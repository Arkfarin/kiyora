import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora/core/performance/frame_monitor.dart';

void main() {
  test('frame stats capture tail latency and jank with bounded samples', () {
    final monitor = KiyoraFrameMonitor(budgetMicros: 8333, capacity: 100);
    for (var i = 0; i < 100; i++) {
      monitor.record(
        FrameSample(
          buildMicros: 1000 + i,
          rasterMicros: 2000 + i,
          spanMicros: 4000 + i * 50,
        ),
      );
    }
    final stats = monitor.statistics()!;
    expect(stats.samples, 100);
    expect(stats.span.p50, 6450);
    expect(stats.span.p95, 8700);
    expect(stats.span.p99, 8900);
    expect(stats.span.max, 8950);
    expect(stats.overBudget, 13);
    monitor.record(
      const FrameSample(buildMicros: 20, rasterMicros: 30, spanMicros: 100),
    );
    expect(monitor.statistics()!.samples, 100);
  });
}
