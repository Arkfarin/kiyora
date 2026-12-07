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

typedef _AudioSave = ({String session, int crossfade, bool normalization});

class _Native extends TestApi {
  final reads = <(String, Completer<api.AudioEffects>)>[];
  final saves = <_AudioSave>[];
  bool failSave = false;

  @override
  Future<api.AudioEffects> crateApiAudioEffects({required String sessionId}) {
    final read = Completer<api.AudioEffects>();
    reads.add((sessionId, read));
    return read.future;
  }

  @override
  Future<api.AudioEffects> crateApiSetAudioEffects({
    required String sessionId,
    required int crossfadeMs,
    required bool normalization,
  }) async {
    saves.add((
      session: sessionId,
      crossfade: crossfadeMs,
      normalization: normalization,
    ));
    if (failSave) {
      throw const api.BridgeError(
        code: 'Storage',
        message: 'Cannot save playback preferences',
        retryable: false,
      );
    }
    return api.AudioEffects(
      crossfadeMs: crossfadeMs,
      normalization: normalization,
    );
  }

  @override
  Future<offline.Cache> crateApiOfflineCache({
    required String sessionId,
    BigInt? quotaBytes,
    required auth.Operation operation,
  }) async => offline.Cache(
    entries: BigInt.zero,
    pinnedEntries: BigInt.zero,
    partialEntries: BigInt.zero,
    partialBytes: BigInt.zero,
    reservedBytes: BigInt.zero,
    usedBytes: BigInt.zero,
    quotaBytes: BigInt.from(1024 * 1024 * 1024),
  );
}

const _first = api.Session(
  profileId: 'first',
  sessionId: 'first-session',
  vaultId: 'first-vault',
);
const _second = api.Session(
  profileId: 'second',
  sessionId: 'second-session',
  vaultId: 'second-vault',
);

void main() {
  late _Native native;
  late BackendController backend;

  setUp(() {
    native = _Native();
    RustLib.initMock(api: native);
    backend = BackendController()..session = _first;
  });

  tearDown(() async {
    await backend.close();
    RustLib.dispose();
  });

  Future<void> mount(WidgetTester tester) async {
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
  }

  Future<void> openPlayback(WidgetTester tester) async {
    final category = find.byKey(const ValueKey('settings-category-playback'));
    await tester.scrollUntilVisible(
      category,
      250,
      scrollable: find.descendant(
        of: find.byKey(const PageStorageKey('settings-directory')),
        matching: find.byType(Scrollable),
      ),
    );
    await tester.tap(category);
    await tester.pump();
  }

  testWidgets('audio effects update profile without blocking global player', (
    tester,
  ) async {
    await mount(tester);
    expect(native.reads.map((r) => r.$1), ['first-session']);
    native.reads.single.$2.complete(
      const api.AudioEffects(crossfadeMs: 0, normalization: false),
    );
    await tester.pump();
    await openPlayback(tester);
    await tester.tap(find.text('Crossfade между треками'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('2 секунды').last);
    await tester.pumpAndSettle();
    expect(native.saves, [
      (session: 'first-session', crossfade: 2000, normalization: false),
    ]);
    await tester.tap(find.text('Нормализация громкости'));
    await tester.pumpAndSettle();
    expect(native.saves.last, (
      session: 'first-session',
      crossfade: 2000,
      normalization: true,
    ));
    expect(backend.busy, isFalse);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('old profile audio read does not override new profile', (
    tester,
  ) async {
    await mount(tester);
    backend.session = _second;
    backend.clearError();
    await tester.pump();
    expect(native.reads.map((r) => r.$1), ['first-session', 'second-session']);
    native.reads.first.$2.complete(
      const api.AudioEffects(crossfadeMs: 5000, normalization: true),
    );
    await tester.pump();
    native.reads.last.$2.complete(
      const api.AudioEffects(crossfadeMs: 500, normalization: false),
    );
    await tester.pump();
    await openPlayback(tester);
    expect(find.text('0,5 секунды'), findsOneWidget);
    expect(find.text('5 секунд'), findsNothing);
    expect(native.saves, isEmpty);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('selection opened for old profile cannot save to new profile', (
    tester,
  ) async {
    await mount(tester);
    native.reads.single.$2.complete(
      const api.AudioEffects(crossfadeMs: 0, normalization: false),
    );
    await tester.pump();
    await openPlayback(tester);
    await tester.tap(find.text('Crossfade между треками'));
    await tester.pumpAndSettle();
    backend.session = _second;
    backend.clearError();
    await tester.pump();
    native.reads.last.$2.complete(
      const api.AudioEffects(crossfadeMs: 500, normalization: false),
    );
    await tester.pump();
    await tester.tap(find.text('2 секунды'));
    await tester.pumpAndSettle();
    expect(native.saves, isEmpty);
    expect(find.text('0,5 секунды'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
