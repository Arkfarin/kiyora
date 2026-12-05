import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/scheduler.dart';

/// Enable in a profile/release build with --dart-define=KIYORA_PROFILE=true.
/// This is deliberately off in normal runs: printing from a UI frame callback
/// would itself invalidate the frame-time measurements.
class KiyoraFrameMonitor {
  KiyoraFrameMonitor({this.budgetMicros = 16667, this.capacity = 4096});

  final int budgetMicros;
  final int capacity;
  final List<FrameSample> _samples = [];
  int _writeIndex = 0;
  Timer? _reporter;
  bool _installed = false;

  void install() {
    if (_installed) return;
    _installed = true;
    SchedulerBinding.instance.addTimingsCallback(_onTimings);
    _reporter = Timer.periodic(const Duration(seconds: 30), (_) {
      final snapshot = statistics();
      if (snapshot == null) return;
      stdout.writeln(
        jsonEncode({
          'kind': 'kiyora_frame_timing',
          ...snapshot.toJson(),
          'rss_bytes': ProcessInfo.currentRss,
          'max_rss_bytes': ProcessInfo.maxRss,
        }),
      );
    });
  }

  void _onTimings(List<FrameTiming> timings) {
    for (final frame in timings) {
      record(
        FrameSample(
          buildMicros: frame.buildDuration.inMicroseconds,
          rasterMicros: frame.rasterDuration.inMicroseconds,
          spanMicros: frame.totalSpan.inMicroseconds,
        ),
      );
    }
  }

  void record(FrameSample sample) {
    if (capacity <= 0) return;
    if (_samples.length < capacity) {
      _samples.add(sample);
    } else {
      // O(1) write per frame; shifting 4096 elements on every sampled frame
      // would make the profiler itself a source of 120 Hz jank.
      _samples[_writeIndex] = sample;
      _writeIndex = (_writeIndex + 1) % capacity;
    }
  }

  FrameStatistics? statistics() {
    if (_samples.isEmpty) return null;
    final build = _samples.map((f) => f.buildMicros).toList()..sort();
    final raster = _samples.map((f) => f.rasterMicros).toList()..sort();
    final span = _samples.map((f) => f.spanMicros).toList()..sort();
    final late = span.where((t) => t > budgetMicros).length;
    return FrameStatistics(
      samples: span.length,
      budgetMicros: budgetMicros,
      overBudget: late,
      build: FramePercentiles.fromSorted(build),
      raster: FramePercentiles.fromSorted(raster),
      span: FramePercentiles.fromSorted(span),
    );
  }

  void dispose() {
    if (!_installed) return;
    _installed = false;
    _reporter?.cancel();
    _reporter = null;
    SchedulerBinding.instance.removeTimingsCallback(_onTimings);
  }
}

class FrameSample {
  const FrameSample({
    required this.buildMicros,
    required this.rasterMicros,
    required this.spanMicros,
  });
  final int buildMicros;
  final int rasterMicros;
  final int spanMicros;
}

class FramePercentiles {
  const FramePercentiles(this.p50, this.p95, this.p99, this.max);
  final int p50;
  final int p95;
  final int p99;
  final int max;

  factory FramePercentiles.fromSorted(List<int> sorted) {
    int at(int percentage) =>
        sorted[((sorted.length * percentage + 99) ~/ 100 - 1).clamp(
          0,
          sorted.length - 1,
        )];
    return FramePercentiles(at(50), at(95), at(99), sorted.last);
  }

  Map<String, int> toJson() => {'p50': p50, 'p95': p95, 'p99': p99, 'max': max};
}

class FrameStatistics {
  const FrameStatistics({
    required this.samples,
    required this.budgetMicros,
    required this.overBudget,
    required this.build,
    required this.raster,
    required this.span,
  });

  final int samples;
  final int budgetMicros;
  final int overBudget;
  final FramePercentiles build;
  final FramePercentiles raster;
  final FramePercentiles span;

  Map<String, Object> toJson() => {
    'samples': samples,
    'budget_us': budgetMicros,
    'over_budget_frames': overBudget,
    'over_budget_ratio': overBudget / samples,
    'build_us': build.toJson(),
    'raster_us': raster.toJson(),
    'span_us': span.toJson(),
  };
}
