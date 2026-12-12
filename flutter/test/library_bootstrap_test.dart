import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/api/vault.dart' as vault;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/core/state/library_bootstrap.dart';
import 'package:kiyora/features/onboarding/initial_library.dart';

import 'backend_controller_test.dart' show TestApi;

class _GateApi extends TestApi {
  final probes = <Completer<List<api.Track>>>[];

  @override
  Future<List<api.Track>> crateApiLibrary({
    required String sessionId,
    String? query,
    required int offset,
    required int limit,
  }) {
    final pending = Completer<List<api.Track>>();
    probes.add(pending);
    return pending.future;
  }
}

void main() {
  test(
    'first launch does not interpret unknown or empty local query as success',
    () {
      expect(
        chooseLibraryBootstrap(
          localTracksAvailable: null,
          mode: vault.Mode.onlineReady,
          syncing: false,
        ),
        LibraryBootstrapStage.openingLocalDatabase,
      );
      expect(
        chooseLibraryBootstrap(
          localTracksAvailable: false,
          mode: vault.Mode.syncing,
          syncing: true,
        ),
        LibraryBootstrapStage.initialSync,
      );
    },
  );

  test(
    'locally saved music remains immediately available without Telegram',
    () {
      for (final mode in [
        vault.Mode.reconnecting,
        vault.Mode.degradedReadonly,
        vault.Mode.authRequired,
      ]) {
        expect(
          chooseLibraryBootstrap(
            localTracksAvailable: true,
            mode: mode,
            syncing: false,
          ),
          LibraryBootstrapStage.ready,
        );
      }
    },
  );

  test('empty music is confirmed only after a completed online sync', () {
    expect(
      chooseLibraryBootstrap(
        localTracksAvailable: false,
        mode: vault.Mode.onlineReady,
        syncing: false,
      ),
      LibraryBootstrapStage.confirmedEmpty,
    );
    expect(
      chooseLibraryBootstrap(
        localTracksAvailable: false,
        mode: vault.Mode.reconnecting,
        syncing: false,
      ),
      LibraryBootstrapStage.offline,
    );
    expect(
      chooseLibraryBootstrap(
        localTracksAvailable: false,
        mode: vault.Mode.syncing,
        syncing: true,
        repairRequired: true,
      ),
      LibraryBootstrapStage.restoringSnapshot,
    );
    expect(
      chooseLibraryBootstrap(
        localTracksAvailable: false,
        mode: vault.Mode.discovering,
        syncing: false,
        probeFailed: true,
      ),
      LibraryBootstrapStage.syncError,
    );
  });

  testWidgets('first-time loading state uses indeterminate real progress', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: InitialLibraryScreen(stage: LibraryBootstrapStage.initialSync),
      ),
    );
    expect(find.text('Синхронизируем вашу музыку'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    final indicator = tester.widget<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator),
    );
    expect(indicator.value, isNull);
    expect(find.textContaining('%'), findsNothing);
  });

  testWidgets('offline without local music presents recovery action', (
    tester,
  ) async {
    var retry = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: InitialLibraryScreen(
          stage: LibraryBootstrapStage.offline,
          onRetry: () => retry++,
        ),
      ),
    );
    expect(find.text('Нет подключения к Telegram'), findsOneWidget);
    await tester.tap(find.text('Повторить попытку'));
    expect(retry, 1);
  });

  testWidgets('first sync confirms empty only with a post-ready local read', (
    tester,
  ) async {
    const session = api.Session(
      profileId: 'profile',
      sessionId: 'session',
      vaultId: 'new-vault',
    );
    final native = _GateApi()
      ..activeSession = session
      ..runtimeMode = vault.Mode.syncing;
    RustLib.initMock(api: native);
    final backend = BackendController();
    addTearDown(() async {
      await backend.close();
      RustLib.dispose();
    });
    await backend.start();
    await tester.pumpWidget(
      MaterialApp(
        home: InitialLibraryGate(
          backend: backend,
          child: const Text('MAIN LIBRARY'),
        ),
      ),
    );
    expect(native.probes, hasLength(1));
    native.feeds.single.emit(
      const api.Notification(
        session: session,
        sequence: '1',
        change: api.Change.runtime(
          state: vault.Status(session: session, mode: vault.Mode.onlineReady),
        ),
      ),
    );
    await tester.pump();
    expect(backend.syncRunning.value, isFalse);
    native.probes.first.complete([]);
    await tester.pump();
    expect(native.probes, hasLength(2));
    expect(find.text('MAIN LIBRARY'), findsNothing);
    native.probes.last.complete([]);
    await tester.pump();
    await tester.pumpAndSettle();
    expect(find.text('MAIN LIBRARY'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'a stalled local read offers retry without creating another vault',
    (tester) async {
      const session = api.Session(
        profileId: 'profile',
        sessionId: 'session',
        vaultId: 'new-vault',
      );
      final native = _GateApi()
        ..activeSession = session
        ..runtimeMode = vault.Mode.onlineReady;
      RustLib.initMock(api: native);
      final backend = BackendController();
      addTearDown(() async {
        await backend.close();
        RustLib.dispose();
      });
      await backend.start();
      await tester.pumpWidget(
        MaterialApp(
          home: InitialLibraryGate(
            backend: backend,
            child: const Text('MAIN LIBRARY'),
          ),
        ),
      );
      expect(native.probes, hasLength(1));
      await tester.pump(const Duration(seconds: 15));
      await tester.pumpAndSettle();
      expect(find.text('Не удалось загрузить медиатеку'), findsOneWidget);
      expect(find.text('MAIN LIBRARY'), findsNothing);
      await tester.tap(find.text('Повторить попытку'));
      await tester.pump();
      expect(native.probes, hasLength(2));
      expect(native.subscriptions, 1);
      native.probes.last.complete([]);
      await tester.pumpAndSettle();
      expect(find.text('MAIN LIBRARY'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
