import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/api/auth.dart' as auth;
import 'package:kiyora/core/bridge/generated/api/offline.dart' as offline;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/features/settings/settings_view.dart';

import 'backend_controller_test.dart' show TestApi;

class CacheApi extends TestApi {
  final requests = <(String, Completer<offline.Cache>)>[];

  @override
  Future<offline.Cache> crateApiOfflineCache({
    required String sessionId,
    BigInt? quotaBytes,
    required auth.Operation operation,
  }) {
    final completer = Completer<offline.Cache>();
    requests.add((sessionId, completer));
    return completer.future;
  }
}

offline.Cache stats(int used) => offline.Cache(
  entries: BigInt.one,
  pinnedEntries: BigInt.one,
  partialEntries: BigInt.zero,
  partialBytes: BigInt.zero,
  reservedBytes: BigInt.zero,
  usedBytes: BigInt.from(used),
  quotaBytes: BigInt.from(2 * 1024 * 1024 * 1024),
);

void main() {
  late CacheApi native;
  late BackendController backend;
  setUp(() {
    native = CacheApi();
    RustLib.initMock(api: native);
    backend = BackendController()
      ..session = const api.Session(
        profileId: 'first',
        sessionId: 'first-session',
        vaultId: 'vault',
      );
  });
  tearDown(() async {
    await backend.close();
    RustLib.dispose();
  });

  testWidgets(
    'cache loads automatically and stale old-profile response is ignored',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SettingsView(
              backend: backend,
              themeMode: ThemeMode.system,
              onThemeChanged: (_) {},
            ),
          ),
        ),
      );
      await tester.pump();
      // Settings uses a lazy ListView; the cache tile is below the initial
      // viewport and has not built until it is scrolled into view.
      await tester.scrollUntilVisible(find.text('Локальный кэш'), 320);
      await tester.pump();
      expect(native.requests.map((r) => r.$1), ['first-session']);
      expect(find.text('Загрузка размера кэша…'), findsOneWidget);
      expect(backend.busy, isFalse);

      backend.session = const api.Session(
        profileId: 'second',
        sessionId: 'second-session',
        vaultId: 'vault',
      );
      backend.clearError(); // Announce the changed profile to settings.
      await tester.pump();
      expect(native.requests.map((r) => r.$1), [
        'first-session',
        'second-session',
      ]);
      native.requests.first.$2.complete(stats(1024));
      await tester.pump();
      expect(find.text('1.0 КиБ из 2.00 ГиБ'), findsNothing);
      native.requests.last.$2.complete(stats(2048));
      await tester.pump();
      expect(find.text('2.0 КиБ из 2.00 ГиБ'), findsOneWidget);
      expect(backend.busy, isFalse);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
