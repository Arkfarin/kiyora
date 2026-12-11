import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/features/player/player.dart';

import 'backend_controller_test.dart' show TestApi;

void main() {
  late BackendController backend;

  setUp(() {
    RustLib.initMock(api: TestApi());
    backend = BackendController()..session = TestApi.session;
    backend.playback.value = api.Playback.playing(
      trackId: 'track',
      positionMs: BigInt.from(5000),
      durationMs: BigInt.from(120000),
    );
  });

  tearDown(() async {
    await backend.close();
    RustLib.dispose();
  });

  Widget progress({required bool visible, BackendController? controller}) =>
      MaterialApp(
        home: Scaffold(
          body: TickerMode(
            enabled: visible,
            child: PlaybackProgress(backend: controller ?? backend),
          ),
        ),
      );

  testWidgets('hidden progress unsubscribes and catches up on return', (
    tester,
  ) async {
    await tester.pumpWidget(progress(visible: true));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('0:06'), findsOneWidget);

    await tester.pumpWidget(progress(visible: false));
    backend.playback.value = api.Playback.playing(
      trackId: 'track',
      positionMs: BigInt.from(32000),
      durationMs: BigInt.from(120000),
    );
    await tester.pump(const Duration(seconds: 25));
    // The dormant widget consumes no playback progress notifications.
    expect(find.text('0:06'), findsOneWidget);

    await tester.pumpWidget(progress(visible: true));
    expect(find.text('0:32'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('0:33'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('replacing a visible backend releases the old listener', (
    tester,
  ) async {
    final replacement = BackendController()..session = TestApi.session;
    addTearDown(replacement.close);
    replacement.playback.value = api.Playback.paused(
      trackId: 'replacement',
      positionMs: BigInt.from(9000),
      durationMs: BigInt.from(20000),
    );
    await tester.pumpWidget(progress(visible: true));
    await tester.pumpWidget(progress(visible: true, controller: replacement));
    expect(find.text('0:09'), findsOneWidget);
    await tester.pumpWidget(progress(visible: false, controller: replacement));
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
