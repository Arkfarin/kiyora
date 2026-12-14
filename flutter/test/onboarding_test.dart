import 'dart:async';

import 'package:flutter/services.dart';
import 'package:kiyora_ui/kiyora_ui.dart' show KiyoraCodeField;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pinput/pinput.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/api/auth.dart' as auth;
import 'package:kiyora/core/bridge/generated/api/vault.dart' as vault;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/features/onboarding/onboarding.dart';
import 'package:kiyora/core/theme/kiyora_theme.dart';

import 'backend_controller_test.dart' show TestApi;

class LoginApi extends TestApi {
  int discoveries = 0;
  final discoveryScopes = <bool>[];
  vault.DiscoveryResult discoveryResult = const vault.DiscoveryResult(
    candidates: [],
    complete: true,
  );
  Object? discoveryError;
  Completer<vault.DiscoveryResult>? pendingDiscovery;
  @override
  Future<vault.DiscoveryResult> crateApiVaultDiscoverAll({
    required String sessionId,
    required bool extended,
    required auth.Operation operation,
  }) async {
    discoveries++;
    discoveryScopes.add(extended);
    if (discoveryError != null) throw discoveryError!;
    final pending = pendingDiscovery;
    return pending == null ? discoveryResult : await pending.future;
  }

  int creations = 0;
  api.Session? createdSession;
  String? attachedChatId;
  int attachments = 0;
  @override
  Future<vault.Status> crateApiVaultAttach({
    required String sessionId,
    required String chatId,
    required auth.Operation operation,
  }) async {
    attachments++;
    attachedChatId = chatId;
    return vault.Status(session: TestApi.session, mode: runtimeMode);
  }

  @override
  Future<vault.Status> crateApiVaultCreate({
    required String sessionId,
    String? title,
    required auth.Operation operation,
  }) async {
    creations++;
    if (createdSession case final session?) {
      activeSession = session;
      runtimeMode = vault.Mode.onlineReady;
    }
    return vault.Status(session: activeSession, mode: runtimeMode);
  }

  int connections = 0;
  late Completer<auth.Authorization> connection;
  auth.Login? lastInput;
  auth.Authorization result = const auth.Authorization.qrConfirmation(
    link: 'tg://login?token=test',
  );
  Object? loginError;
  int logouts = 0;
  @override
  Future<auth.Authorization> crateApiAuthStatus({
    required String sessionId,
  }) async => result;
  @override
  Future<void> crateApiAuthLogout({required String sessionId}) async {
    logouts++;
  }

  @override
  Future<auth.Authorization> crateApiAuthConnect({required String sessionId}) {
    expect(sessionId, TestApi.session.sessionId);
    connections++;
    connection = Completer<auth.Authorization>();
    return connection.future;
  }

  @override
  Future<auth.Authorization> crateApiAuthAuthenticate({
    required String sessionId,
    required auth.Login input,
    required auth.Operation operation,
  }) async {
    lastInput = input;
    if (loginError != null) throw loginError!;
    return result;
  }
}

void main() {
  late LoginApi native;
  late BackendController backend;
  setUp(() {
    native = LoginApi();
    RustLib.initMock(api: native);
    backend = BackendController();
  });
  tearDown(() async {
    await backend.close();
    RustLib.dispose();
  });

  testWidgets('login needs no application credentials and preserves QR flow', (
    tester,
  ) async {
    await backend.start();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: Onboarding(backend: backend)),
      ),
    );
    expect(find.byType(TextField), findsNothing);
    expect(find.textContaining('API'), findsNothing);
    expect(find.textContaining('my.telegram.org'), findsNothing);
    final login = find.text('Войти в Telegram');
    await tester.tap(login);
    await tester.pump();
    await tester.tap(login);
    expect(native.connections, 1);
    native.connection.complete(const auth.Authorization.phoneRequired());
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget);
    expect(find.text('Номер телефона'), findsOneWidget);
    await tester.tap(find.text('Войти по QR-коду'));
    await tester.pumpAndSettle();
    expect(native.lastInput, const auth.Login.qr());
    expect(backend.authorization, isA<auth.Authorization_QrConfirmation>());
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('unconfigured build reports an error without credential fields', (
    tester,
  ) async {
    await backend.start();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: Onboarding(backend: backend)),
      ),
    );
    await tester.tap(find.text('Войти в Telegram'));
    native.connection.completeError(
      const api.BridgeError(
        code: 'AppConfigurationUnavailable',
        message: 'Установите настроенную сборку приложения.',
        retryable: false,
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.text('Установите настроенную сборку приложения.'),
      findsOneWidget,
    );
    expect(find.byType(TextField), findsNothing);
    expect(backend.busy, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('new Vault needs no name and auto-discovery precedes creation', (
    tester,
  ) async {
    await backend.start();
    backend.session = null;
    backend.authorization = null;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: Onboarding(backend: backend)),
      ),
    );
    await tester.enterText(find.byType(TextField), 'My personal profile');
    backend.session = TestApi.session;
    backend.authorization = const auth.Authorization.ready();
    backend.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.text('Название новой библиотеки'), findsNothing);
    expect(find.byType(TextField), findsNothing);
    expect(find.text('My personal profile'), findsNothing);
    expect(native.discoveries, 1);
    expect(find.text('Создать хранилище'), findsOneWidget);
    expect(
      find.text('Не удалось найти существующее хранилище'),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  Future<void> showStep(WidgetTester tester, auth.Authorization state) async {
    await backend.start();
    backend.authorization = state;
    native.result = state;
    await tester.pumpWidget(
      MaterialApp(
        theme: kiyoraTheme(Brightness.dark),
        home: Scaffold(body: Onboarding(backend: backend)),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('successful creation reconciles even without a runtime event', (
    tester,
  ) async {
    native.createdSession = const api.Session(
      profileId: 'profile',
      sessionId: 'session',
      vaultId: 'new-vault',
    );
    await showStep(tester, const auth.Authorization.ready());
    await tester.tap(find.text('Создать хранилище'));
    await tester.pumpAndSettle();
    expect(native.creations, 1);
    expect(backend.session, native.createdSession);
    expect(backend.runtime?.mode, vault.Mode.onlineReady);
    expect(backend.syncRunning.value, isFalse);
    expect(backend.busy, isFalse);
    expect(native.feeds, hasLength(2));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'failed discovery blocks creation and partial discovery requires confirmation',
    (tester) async {
      native.discoveryError = const api.BridgeError(
        code: 'Network',
        message: 'private details',
        retryable: true,
      );
      await showStep(tester, const auth.Authorization.ready());
      expect(find.text('Создать хранилище'), findsNothing);
      expect(find.text('Или создать новое'), findsNothing);
      expect(find.text('Нет подключения к интернету'), findsOneWidget);
      expect(find.text('private details'), findsNothing);
      native.discoveryError = null;
      native.discoveryResult = const vault.DiscoveryResult(
        candidates: [
          vault.Candidate(vaultId: 'v', chatId: 'c', title: 'Renamed Vault'),
        ],
        complete: false,
      );
      await tester.tap(find.text('Повторить поиск'));
      await tester.pumpAndSettle();
      expect(find.text('Renamed Vault'), findsOneWidget);
      expect(find.text('Подключить хранилище'), findsOneWidget);
      expect(
        find.text('Выберите хранилище, которое хотите подключить.'),
        findsOneWidget,
      );
      expect(find.textContaining('Поиск завершён не полностью'), findsNothing);
      expect(find.text('Или создать новое'), findsOneWidget);
      await tester.ensureVisible(find.text('Или создать новое'));
      await tester.tap(find.text('Или создать новое'));
      await tester.pumpAndSettle();
      expect(find.text('Создать отдельное хранилище?'), findsOneWidget);
      await tester.tap(find.text('Отмена'));
      await tester.pumpAndSettle();
      expect(native.creations, 0);
      native.discoveryResult = const vault.DiscoveryResult(
        candidates: [
          vault.Candidate(vaultId: 'v', chatId: 'c', title: 'Renamed Vault'),
        ],
        complete: true,
      );
      await tester.ensureVisible(find.text('Найти другие хранилища'));
      await tester.tap(find.text('Найти другие хранилища'));
      await tester.pumpAndSettle();
      expect(native.discoveryScopes, [false, false, true]);
      expect(find.text('Или создать новое'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('vault discovery displays exactly one progress indicator', (
    tester,
  ) async {
    native.pendingDiscovery = Completer<vault.DiscoveryResult>();
    await backend.start();
    backend.authorization = const auth.Authorization.ready();
    native.result = const auth.Authorization.ready();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: Onboarding(backend: backend)),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(native.discoveries, 1);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    native.pendingDiscovery!.complete(native.discoveryResult);
    await tester.pumpAndSettle();
    expect(find.byType(LinearProgressIndicator), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'extended discovery retains previously found vaults while loading',
    (tester) async {
      native.discoveryResult = const vault.DiscoveryResult(
        candidates: [
          vault.Candidate(
            vaultId: 'first',
            chatId: '-1001',
            title: 'My Archive',
          ),
        ],
        complete: false,
      );
      await showStep(tester, const auth.Authorization.ready());
      expect(find.text('My Archive'), findsOneWidget);
      native.pendingDiscovery = Completer<vault.DiscoveryResult>();
      await tester.ensureVisible(find.text('Найти другие хранилища'));
      await tester.tap(find.text('Найти другие хранилища'));
      await tester.pump();
      expect(find.text('My Archive'), findsOneWidget);
      expect(find.text('Мы нашли ваши хранилища'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      native.pendingDiscovery!.complete(
        const vault.DiscoveryResult(
          candidates: [
            vault.Candidate(
              vaultId: 'second',
              chatId: '-1002',
              title: 'My Library',
            ),
          ],
          complete: true,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('My Archive'), findsOneWidget);
      expect(find.text('My Library'), findsOneWidget);
      expect(find.text('Или создать новое'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('failed expanded search keeps known vaults selectable', (
    tester,
  ) async {
    native.discoveryResult = const vault.DiscoveryResult(
      candidates: [
        vault.Candidate(vaultId: 'v', chatId: '-1001', title: 'Value'),
      ],
      complete: true,
    );
    await showStep(tester, const auth.Authorization.ready());
    native.discoveryError = const api.BridgeError(
      code: 'Network',
      message: 'private details',
      retryable: true,
    );
    await tester.ensureVisible(find.text('Найти другие хранилища'));
    await tester.tap(find.text('Найти другие хранилища'));
    await tester.pumpAndSettle();
    expect(find.text('Value'), findsOneWidget);
    expect(find.text('Мы нашли ваши хранилища'), findsOneWidget);
    expect(find.text('Не удалось найти существующее хранилище'), findsNothing);
    expect(
      find.text('Не удалось завершить дополнительный поиск.'),
      findsOneWidget,
    );
    expect(find.text('Повторить поиск'), findsOneWidget);
    expect(find.text('Или создать новое'), findsNothing);
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, 'Подключить хранилище'),
          )
          .onPressed,
      isNotNull,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'partial empty stays incomplete and expanded retry can find a vault',
    (tester) async {
      native.discoveryResult = const vault.DiscoveryResult(
        candidates: [],
        complete: false,
      );
      await showStep(tester, const auth.Authorization.ready());
      expect(find.text('Не удалось завершить поиск'), findsOneWidget);
      expect(
        find.text('Не удалось найти существующее хранилище'),
        findsNothing,
      );
      expect(find.text('Создать хранилище'), findsNothing);
      expect(native.creations, 0);
      native.discoveryResult = const vault.DiscoveryResult(
        candidates: [
          vault.Candidate(
            vaultId: 'old',
            chatId: '-10042',
            title: 'Kiyora Valut',
          ),
        ],
        complete: true,
      );
      await tester.ensureVisible(find.text('Расширенный поиск'));
      await tester.tap(find.text('Расширенный поиск'));
      await tester.pumpAndSettle();
      expect(native.discoveryScopes, [false, true]);
      expect(find.text('Kiyora Valut'), findsOneWidget);
      expect(native.creations, 0);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'authorization loss and recovery between frames discard old results',
    (tester) async {
      final old = Completer<vault.DiscoveryResult>();
      native.pendingDiscovery = old;
      await backend.start();
      backend.authorization = const auth.Authorization.ready();
      native.result = const auth.Authorization.ready();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: Onboarding(backend: backend)),
        ),
      );
      await tester.pump();
      expect(native.discoveries, 1);

      // No frame is rendered between these notifications.
      backend.authorization = const auth.Authorization.closed();
      backend.notifyListeners();
      backend.authorization = const auth.Authorization.ready();
      backend.notifyListeners();
      native.pendingDiscovery = null;
      native.discoveryResult = const vault.DiscoveryResult(
        candidates: [
          vault.Candidate(
            vaultId: 'new',
            chatId: '-1002',
            title: 'Current vault',
          ),
        ],
        complete: true,
      );
      old.complete(
        const vault.DiscoveryResult(
          candidates: [
            vault.Candidate(
              vaultId: 'old',
              chatId: '-1001',
              title: 'Stale vault',
            ),
          ],
          complete: true,
        ),
      );
      await tester.pumpAndSettle();
      expect(native.discoveries, 2);
      expect(find.text('Stale vault'), findsNothing);
      expect(find.text('Current vault'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'discovery waits for startup and discards a different profile result',
    (tester) async {
      final old = Completer<vault.DiscoveryResult>();
      native.pendingDiscovery = old;
      await backend.start();
      backend.authorization = const auth.Authorization.ready();
      native.result = const auth.Authorization.ready();
      backend.starting = true;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: Onboarding(backend: backend)),
        ),
      );
      await tester.pump();
      expect(native.discoveries, 0);
      backend.starting = false;
      backend.notifyListeners();
      await tester.pump();
      await tester.pump();
      expect(native.discoveries, 1);
      backend.session = const api.Session(
        profileId: 'other',
        sessionId: 'other',
      );
      native.activeSession = backend.session!;
      backend.notifyListeners();
      native.pendingDiscovery = null;
      native.discoveryResult = const vault.DiscoveryResult(
        candidates: [
          vault.Candidate(
            vaultId: 'other',
            chatId: '-1002',
            title: 'Other vault',
          ),
        ],
        complete: true,
      );
      old.complete(const vault.DiscoveryResult(candidates: [], complete: true));
      await tester.pumpAndSettle();
      expect(native.discoveries, 2);
      expect(find.text('Создать хранилище'), findsNothing);
      expect(find.text('Other vault'), findsOneWidget);
      expect(native.creations, 0);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('unrelated busy operation does not restart discovery status', (
    tester,
  ) async {
    await showStep(tester, const auth.Authorization.ready());
    final operation = Completer<void>();
    unawaited(backend.action(() => operation.future));
    await tester.pump();
    expect(find.text('Ищем ваши хранилища'), findsNothing);
    expect(
      find.text('Не удалось найти существующее хранилище'),
      findsOneWidget,
    );
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    operation.complete();
    await tester.pumpAndSettle();
    expect(native.discoveries, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'manual vault chat ID rejects invalid input and attaches existing',
    (tester) async {
      native.discoveryResult = const vault.DiscoveryResult(
        candidates: [],
        complete: false,
      );
      await showStep(tester, const auth.Authorization.ready());
      final manual = find.text('Подключить по ID чата');
      await tester.ensureVisible(manual);
      await tester.tap(manual);
      await tester.pumpAndSettle();
      expect(find.text('ID чата'), findsOneWidget);
      await tester.enterText(find.byType(TextField), '0');
      await tester.tap(find.text('Подключить'));
      await tester.pumpAndSettle();
      expect(find.text('Введите корректный числовой ID чата'), findsOneWidget);
      expect(native.attachments, 0);
      await tester.enterText(find.byType(TextField), '-1001234567890');
      await tester.tap(find.text('Подключить'));
      await tester.pumpAndSettle();
      expect(native.attachments, 1);
      expect(native.attachedChatId, '-1001234567890');
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'empty partial discovery allows only confirmed separate creation',
    (tester) async {
      native.discoveryResult = const vault.DiscoveryResult(
        candidates: [],
        complete: false,
      );
      await showStep(tester, const auth.Authorization.ready());
      expect(find.text('Создать хранилище'), findsNothing);
      final separate = find.text('Создать отдельное хранилище');
      expect(separate, findsOneWidget);
      await tester.ensureVisible(separate);
      await tester.tap(separate);
      await tester.pumpAndSettle();
      expect(find.text('Создать отдельное хранилище?'), findsOneWidget);
      expect(native.creations, 0);
      await tester.tap(find.text('Отмена'));
      await tester.pumpAndSettle();
      expect(native.creations, 0);
      await tester.tap(separate);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Создать новое'));
      await tester.pumpAndSettle();
      expect(native.creations, 1);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'authorization loss in the same profile invalidates completed discovery',
    (tester) async {
      await showStep(tester, const auth.Authorization.ready());
      expect(find.text('Создать хранилище'), findsOneWidget);
      backend.authorization = const auth.Authorization.closed();
      backend.notifyListeners();
      await tester.pumpAndSettle();
      native.discoveryError = const api.BridgeError(
        code: 'Cancelled',
        message: 'cancelled',
        retryable: false,
      );
      backend.authorization = const auth.Authorization.ready();
      backend.notifyListeners();
      await tester.pumpAndSettle();
      expect(native.discoveries, 2);
      expect(find.text('Создать хранилище'), findsNothing);
      expect(find.text('Расширенный поиск'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'phone and QR actions are separated and code entry can switch methods',
    (tester) async {
      await showStep(tester, const auth.Authorization.phoneRequired());
      final primary = tester.getRect(
        find.widgetWithText(FilledButton, 'Продолжить'),
      );
      final qr = tester.getRect(
        find.widgetWithText(OutlinedButton, 'Войти по QR-коду'),
      );
      expect(qr.top - primary.bottom, greaterThanOrEqualTo(12));
      native.result = const auth.Authorization.codeRequired(
        delivery: 'TelegramMessage',
      );
      await tester.enterText(find.byType(TextField), '+996123456789');
      await tester.tap(find.text('Продолжить'));
      await tester.pumpAndSettle();
      expect(find.textContaining('TelegramMessage'), findsNothing);
      expect(
        tester.widget<TextField>(find.byType(TextField)).obscureText,
        isFalse,
      );
      await tester.tap(find.text('Изменить номер телефона'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '+996987654321');
      await tester.tap(find.text('Продолжить'));
      await tester.pumpAndSettle();
      expect(native.lastInput, const auth.Login.phone('+996987654321'));
      expect(find.text('Код подтверждения'), findsOneWidget);
      native.result = const auth.Authorization.qrConfirmation(
        link: 'tg://login?token=test',
      );
      await tester.tap(find.text('Войти по QR-коду'));
      await tester.pumpAndSettle();
      expect(native.lastInput, const auth.Login.qr());
      expect(find.text('Обновить QR-код'), findsNothing);
      await tester.ensureVisible(find.text('Войти по номеру телефона'));
      await tester.tap(find.text('Войти по номеру телефона'));
      await tester.pump();
      expect(native.logouts, 1);
      native.connection.complete(const auth.Authorization.phoneRequired());
      await tester.pumpAndSettle();
      expect(find.text('Номер телефона'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('a pasted numeric code keeps all digits and submits explicitly', (
    tester,
  ) async {
    await showStep(
      tester,
      const auth.Authorization.codeRequired(
        delivery: 'TelegramMessage',
        expectedLength: 5,
      ),
    );
    final field = find.byType(KiyoraCodeField);
    expect(field, findsOneWidget);
    await tester.tap(
      find.descendant(of: field, matching: find.byType(EditableText)),
    );
    await tester.pump();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') return {'text': '01234'};
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    final editable = tester.state<EditableTextState>(
      find.descendant(of: field, matching: find.byType(EditableText)),
    );
    await editable.pasteText(SelectionChangedCause.keyboard);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(editable.widget.controller.text, '01234');
    expect(native.lastInput, isNull);
    native.loginError = StateError('Invalid code');
    await tester.tap(find.text('Продолжить'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(native.lastInput, const auth.Login.code('01234'));
    expect(tester.widget<KiyoraCodeField>(field).controller.text, '01234');
  });

  testWidgets('Telegram SMS phrases remain free text even with a length', (
    tester,
  ) async {
    await showStep(
      tester,
      const auth.Authorization.codeRequired(
        delivery: 'SmsPhrase',
        expectedLength: 5,
      ),
    );
    expect(find.byType(KiyoraCodeField), findsNothing);
    await tester.enterText(find.byType(TextField), 'two words');
    await tester.tap(find.text('Продолжить'));
    await tester.pumpAndSettle();
    expect(native.lastInput, const auth.Login.code('two words'));
  });

  testWidgets(
    'resend respects server delay and a rejected code remains editable',
    (tester) async {
      await showStep(
        tester,
        const auth.Authorization.codeRequired(
          delivery: 'Sms',
          nextDelivery: 'Call',
          timeoutSeconds: 3,
        ),
      );
      expect(find.text('Проверьте СМС'), findsOneWidget);
      expect(native.lastInput, isNull);
      await tester.enterText(find.byType(TextField), '12345');
      native.loginError = StateError('Invalid code');
      await tester.tap(find.text('Продолжить'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        '12345',
      );
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      native.loginError = null;
      await tester.tap(find.text('Получить код: звонок'));
      await tester.pumpAndSettle();
      expect(native.lastInput, const auth.Login.resendCode());
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final email in [false, true]) {
    testWidgets(
      'known ${email ? 'email' : 'Telegram'} code accepts whole paste',
      (tester) async {
        await showStep(
          tester,
          email
              ? const auth.Authorization.emailCodeRequired(expectedLength: 6)
              : const auth.Authorization.codeRequired(
                  delivery: 'TelegramMessage',
                  expectedLength: 6,
                ),
        );
        final pin = find.byType(Pinput);
        expect(tester.widget<Pinput>(pin).length, 6);
        await tester.enterText(
          find.descendant(of: pin, matching: find.byType(EditableText)),
          '012345',
        );
        await tester.pumpAndSettle();
        expect(native.lastInput, isNull);
        native.loginError = StateError('Invalid code');
        await tester.tap(find.text('Продолжить'));
        await tester.pumpAndSettle();
        expect(
          native.lastInput,
          email
              ? const auth.Login.emailCode('012345')
              : const auth.Login.code('012345'),
        );
        expect(tester.widget<Pinput>(pin).controller!.text, '012345');
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets('word code retains unrestricted text entry', (tester) async {
    await showStep(
      tester,
      const auth.Authorization.codeRequired(
        delivery: 'SmsWord',
        expectedLength: 6,
      ),
    );
    expect(find.byType(Pinput), findsNothing);
    await tester.enterText(find.byType(TextField), 'слово');
    await tester.tap(find.text('Продолжить'));
    await tester.pumpAndSettle();
    expect(native.lastInput, const auth.Login.code('слово'));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'switching away from a QR that just completed never logs out the account',
    (tester) async {
      await showStep(
        tester,
        const auth.Authorization.qrConfirmation(link: 'tg://login?token=test'),
      );
      native.result = const auth.Authorization.ready();
      await tester.ensureVisible(find.text('Войти по номеру телефона'));
      await tester.tap(find.text('Войти по номеру телефона'));
      await tester.pumpAndSettle();
      expect(native.logouts, 0);
      expect(backend.authorization, const auth.Authorization.ready());
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
