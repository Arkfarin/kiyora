import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/api/vault.dart' as vault;
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/core/widgets/connection_indicator.dart';

void main() {
  const session = api.Session(
    profileId: 'profile',
    sessionId: 'session',
    vaultId: 'vault',
  );

  test('status classification uses typed Rust modes', () {
    expect(
      connectionIndicatorState(
        mode: vault.Mode.onlineReady,
        feedRecovering: false,
        hasLibrary: true,
      ),
      ConnectionIndicatorState.hidden,
    );
    expect(
      connectionIndicatorState(
        mode: vault.Mode.syncing,
        feedRecovering: false,
        hasLibrary: true,
      ),
      ConnectionIndicatorState.hidden,
    );
    expect(
      connectionIndicatorState(
        mode: vault.Mode.reconnecting,
        feedRecovering: false,
        hasLibrary: true,
      ),
      ConnectionIndicatorState.recovering,
    );
    expect(
      connectionIndicatorState(
        mode: vault.Mode.degradedReadonly,
        feedRecovering: false,
        hasLibrary: true,
      ),
      ConnectionIndicatorState.offline,
    );
    expect(
      connectionIndicatorState(
        mode: vault.Mode.onlineReady,
        feedRecovering: true,
        hasLibrary: true,
      ),
      ConnectionIndicatorState.recovering,
    );
  });

  testWidgets('brief outages stay hidden, persistent outage recovers quietly', (
    tester,
  ) async {
    final backend = BackendController()..session = session;
    addTearDown(backend.dispose);
    void change(vault.Mode mode) {
      backend.runtime = vault.Status(session: session, mode: mode);
      backend.notifyListeners();
    }

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ConnectionStatusStrip(backend: backend)),
      ),
    );
    change(vault.Mode.reconnecting);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Восстанавливаем подключение…'), findsNothing);
    change(vault.Mode.onlineReady);
    await tester.pump(const Duration(seconds: 1));
    expect(find.byKey(const ValueKey('connection-status-strip')), findsNothing);

    change(vault.Mode.degradedReadonly);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Вы офлайн'), findsOneWidget);
    change(vault.Mode.onlineReady);
    await tester.pump();
    expect(find.text('Вы снова онлайн'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    expect(find.text('Вы снова онлайн'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('40 rapid status changes never create duplicate strips', (
    tester,
  ) async {
    final backend = BackendController()..session = session;
    addTearDown(backend.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ConnectionStatusStrip(backend: backend)),
      ),
    );
    for (var i = 0; i < 40; i++) {
      backend.runtime = vault.Status(
        session: session,
        mode: i.isEven ? vault.Mode.reconnecting : vault.Mode.onlineReady,
      );
      backend.notifyListeners();
      await tester.pump(const Duration(milliseconds: 10));
    }
    backend.runtime = const vault.Status(
      session: session,
      mode: vault.Mode.onlineReady,
    );
    backend.notifyListeners();
    await tester.pump(const Duration(seconds: 2));
    expect(find.byKey(const ValueKey('connection-status-strip')), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
