import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api/vault.dart' as vault;
import 'package:kiyora/core/state/library_bootstrap.dart';
import 'package:kiyora/features/onboarding/initial_library.dart';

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
}
