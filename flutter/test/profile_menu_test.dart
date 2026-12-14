import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/api/auth.dart' as auth;
import 'package:kiyora/core/bridge/generated/api/vault.dart' as vault;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/core/state/ui_preferences.dart';
import 'package:kiyora/features/onboarding/onboarding.dart';
import 'package:kiyora/features/settings/profile_menu.dart';

import 'backend_controller_test.dart' show TestApi;

class ProfileActionsApi extends TestApi {
  api.Session active = TestApi.session;
  final savedProfiles = <api.Profile>[
    const api.Profile(id: 'profile', label: 'Основной'),
    const api.Profile(id: 'second', label: 'Второй'),
  ];
  final switched = <String>[];
  int logouts = 0;
  int connects = 0;
  String? createdName;

  @override
  Future<List<api.Profile>> crateApiProfiles() async => [...savedProfiles];

  @override
  Future<api.Profile> crateApiCreateProfile({required String label}) async {
    createdName = label;
    final profile = api.Profile(id: 'new', label: label);
    savedProfiles.add(profile);
    return profile;
  }

  final deletedProfiles = <String>[];
  Object? deletionError;
  @override
  Future<api.Profile> crateApiRenameProfile({
    required String profileId,
    required String label,
  }) async {
    final index = savedProfiles.indexWhere((p) => p.id == profileId);
    final profile = api.Profile(id: profileId, label: label);
    savedProfiles[index] = profile;
    return profile;
  }

  @override
  Future<api.Session?> crateApiDeleteProfile({
    required String profileId,
  }) async {
    if (deletionError != null) throw deletionError!;
    deletedProfiles.add(profileId);
    savedProfiles.removeWhere((p) => p.id == profileId);
    if (active.profileId == profileId) {
      if (savedProfiles.isEmpty) return null;
      active = api.Session(
        profileId: savedProfiles.first.id,
        sessionId: 'session-${savedProfiles.first.id}',
      );
    }
    return active;
  }

  @override
  Future<api.Session> crateApiSwitchProfile({required String profileId}) async {
    switched.add(profileId);
    active = api.Session(profileId: profileId, sessionId: 'session-$profileId');
    return active;
  }

  @override
  Future<vault.SessionDetails> crateApiVaultSessionDetails({
    required String sessionId,
  }) async => vault.SessionDetails(
    session: active,
    eventSequence: '0',
    apiConfigured: false,
    connection: 'not_started',
    serviceRunning: false,
    repairRequired: false,
    playbackVolume: 1.0,
  );

  @override
  Future<vault.Status> crateApiVaultStatus() async =>
      vault.Status(session: active, mode: vault.Mode.authRequired);

  @override
  Future<api.ProjectionMarker> crateApiProjectionMarker({
    required String sessionId,
  }) async => api.ProjectionMarker(
    session: active,
    sequence: '0',
    cursor: '',
    trackCount: BigInt.zero,
    playlistCount: BigInt.zero,
  );

  @override
  Future<void> crateApiAuthLogout({required String sessionId}) async {
    expect(sessionId, active.sessionId);
    logouts++;
  }

  @override
  Future<auth.Authorization> crateApiAuthConnect({
    required String sessionId,
  }) async {
    expect(sessionId, active.sessionId);
    connects++;
    return const auth.Authorization.ready();
  }
}

void main() {
  late ProfileActionsApi native;
  late BackendController backend;

  setUp(() async {
    native = ProfileActionsApi();
    RustLib.initMock(api: native);
    backend = BackendController();
    await backend.start();
  });

  tearDown(() async {
    await backend.close();
    RustLib.dispose();
  });

  Future<void> mountMenu(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          appBar: AppBar(actions: [ProfileMenuButton(backend: backend)]),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'current profile is visible and a different profile can be chosen',
    (tester) async {
      await mountMenu(tester);
      expect(find.text('Основной'), findsOneWidget);
      await tester.tap(find.byTooltip('Сменить профиль или выйти'));
      await tester.pumpAndSettle();
      expect(find.text('Сменить профиль'), findsOneWidget);
      await tester.tap(find.text('Второй'));
      await tester.pumpAndSettle();
      expect(native.switched, ['second']);
      expect(backend.session?.profileId, 'second');
      expect(find.text('Второй'), findsOneWidget);
      expect(backend.error, isNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Telegram logout is confirmed and retains the local profile', (
    tester,
  ) async {
    await mountMenu(tester);
    await tester.tap(find.byTooltip('Сменить профиль или выйти'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Выйти из Telegram'));
    await tester.pumpAndSettle();
    expect(find.text('Выйти из Telegram?'), findsOneWidget);
    expect(find.textContaining('Локальная медиатека'), findsOneWidget);
    expect(native.logouts, 0);
    await tester.tap(find.text('Отмена'));
    await tester.pumpAndSettle();
    expect(native.logouts, 0);

    await tester.tap(find.byTooltip('Сменить профиль или выйти'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Выйти из Telegram'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Выйти', skipOffstage: false));
    await tester.pumpAndSettle();
    expect(native.logouts, 1);
    expect(backend.authorization, const auth.Authorization.closed());
    expect(backend.session, TestApi.session);
    expect(backend.profiles, hasLength(2));
    expect(backend.error, isNull);
  });

  testWidgets('create profile validates the label and switches to it', (
    tester,
  ) async {
    await mountMenu(tester);
    await tester.tap(find.byTooltip('Сменить профиль или выйти'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Добавить профиль'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(FilledButton, 'Создать'), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, 'Создать'))
          .onPressed,
      isNull,
    );
    await tester.enterText(find.byType(TextField), '  Рабочий  ');
    await tester.pump();
    await tester.tap(find.text('Создать'));
    await tester.pumpAndSettle();
    expect(native.createdName, 'Рабочий');
    expect(native.switched, ['new']);
    expect(backend.session?.profileId, 'new');
    expect(find.text('Рабочий'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('rename preserves session and deletion requires confirmation', (
    tester,
  ) async {
    await mountMenu(tester);
    await tester.tap(find.byTooltip('Сменить профиль или выйти'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Переименовать профиль'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Переименованный');
    await tester.tap(find.text('Сохранить'));
    await tester.pumpAndSettle();
    expect(backend.session, TestApi.session);
    expect(find.text('Переименованный'), findsOneWidget);
    await tester.tap(find.byTooltip('Сменить профиль или выйти'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Удалить профиль'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Хранилище и музыка в Telegram сохранятся'),
      findsOneWidget,
    );
    await tester.tap(find.text('Отмена'));
    await tester.pumpAndSettle();
    expect(native.deletedProfiles, isEmpty);
    await tester.tap(find.byTooltip('Сменить профиль или выйти'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Удалить профиль'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Удалить'));
    await tester.pumpAndSettle();
    expect(native.deletedProfiles, ['profile']);
    expect(backend.session?.profileId, 'second');
    expect(backend.profiles, hasLength(1));
    expect(find.text('Второй'), findsOneWidget);
    expect(backend.error, isNull);
    expect(tester.takeException(), isNull);
  });

  test(
    'failed deletion preserves backend error and restores current profile',
    () async {
      final failure = const api.BridgeError(
        code: 'ProfileBusy',
        message: 'private detail',
        retryable: true,
      );
      native.deletionError = failure;
      await backend.deleteProfile('profile');
      expect(backend.error, failure);
      expect(backend.session, TestApi.session);
      expect(backend.profiles, hasLength(2));
      expect(native.deletedProfiles, isEmpty);
      expect(backend.busy, isFalse);
    },
  );

  test(
    'backend deletion also removes only its Flutter-owned profile data',
    () async {
      const removedId = '123e4567-e89b-42d3-a456-426614174000';
      const retainedId = '123e4567-e89b-42d3-a456-426614174001';
      final root = await Directory.systemTemp.createTemp(
        'kiyora-backend-delete-',
      );
      addTearDown(() => root.delete(recursive: true));
      final preferences = UiPreferencesStore(
        File('${root.path}/ui-preferences.json'),
      );
      await preferences.setDesktopLayout(
        removedId,
        const DesktopLayout(page: 'library'),
      );
      await preferences.setDesktopLayout(
        retainedId,
        const DesktopLayout(page: 'search'),
      );
      await preferences.setSearchHistory(removedId, ['private']);
      await preferences.setSearchHistory(retainedId, ['keep']);
      await preferences.setLastAudibleVolume(removedId, 0.3);
      await preferences.setLastAudibleVolume(retainedId, 0.7);
      await Directory('${root.path}/enrichment').create();
      final removedCache = File(
        '${root.path}/enrichment/track-$removedId.json',
      );
      final retainedCache = File(
        '${root.path}/enrichment/track-$retainedId.json',
      );
      await removedCache.writeAsString('private');
      await retainedCache.writeAsString('keep');

      native.savedProfiles.add(
        const api.Profile(id: removedId, label: 'Remove'),
      );
      native.savedProfiles.add(
        const api.Profile(id: retainedId, label: 'Keep'),
      );
      backend.configureProfileLocalData(preferences);
      await backend.deleteProfile(removedId);

      expect(backend.error, isNull);
      expect(native.deletedProfiles, [removedId]);
      expect(preferences.value.desktopLayouts, isNot(contains(removedId)));
      expect(preferences.value.desktopLayouts, contains(retainedId));
      expect(preferences.value.searchHistory, isNot(contains(removedId)));
      expect(preferences.value.searchHistory[retainedId], ['keep']);
      expect(preferences.value.lastAudibleVolume, isNot(contains(removedId)));
      expect(preferences.value.lastAudibleVolume[retainedId], 0.7);
      expect(await removedCache.exists(), isFalse);
      expect(await retainedCache.readAsString(), 'keep');
    },
  );

  testWidgets('profile menu stays available without an attached library', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: Onboarding(backend: backend)),
      ),
    );
    expect(find.byTooltip('Сменить профиль или выйти'), findsOneWidget);
    await tester.tap(find.byTooltip('Сменить профиль или выйти'));
    await tester.pumpAndSettle();
    expect(find.text('Второй'), findsOneWidget);
    await tester.tap(find.text('Второй'));
    await tester.pumpAndSettle();
    expect(backend.session?.profileId, 'second');
    expect(tester.takeException(), isNull);
  });

  for (final width in [320.0, 400.0, 720.0]) {
    testWidgets('profile menu fits onboarding width $width', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 700);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: Onboarding(backend: backend)),
        ),
      );
      await tester.tap(find.byTooltip('Сменить профиль или выйти'));
      await tester.pumpAndSettle();
      expect(find.text('Добавить профиль'), findsOneWidget);
      expect(find.text('Выйти из Telegram'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('signed-out library offers a route back to Telegram login', (
    tester,
  ) async {
    native.active = const api.Session(
      profileId: 'profile',
      sessionId: 'session',
      vaultId: 'vault',
    );
    backend.session = native.active;
    backend.authorization = const auth.Authorization.closed();
    var opened = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          appBar: AppBar(
            actions: [
              ProfileMenuButton(backend: backend, onLogin: () => opened++),
            ],
          ),
        ),
      ),
    );
    await tester.tap(find.byTooltip('Сменить профиль или выйти'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Войти в Telegram'));
    await tester.pumpAndSettle();
    expect(opened, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'reauthentication with an existing library returns to the player',
    (tester) async {
      native.active = const api.Session(
        profileId: 'profile',
        sessionId: 'session',
        vaultId: 'vault',
      );
      backend.session = native.active;
      backend.authorization = const auth.Authorization.closed();
      var returned = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Onboarding(
              backend: backend,
              onConnected: () => returned = true,
            ),
          ),
        ),
      );
      await tester.tap(find.text('Войти в Telegram'));
      await tester.pumpAndSettle();
      expect(native.connects, 1);
      expect(find.text('Telegram подключён'), findsOneWidget);
      expect(find.text('Создать библиотеку'), findsNothing);
      await tester.tap(find.text('Вернуться к медиатеке'));
      expect(returned, isTrue);
      expect(tester.takeException(), isNull);
    },
  );
}
