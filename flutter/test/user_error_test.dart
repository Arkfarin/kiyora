import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/notifications/diagnostics.dart';
import 'package:kiyora/core/notifications/user_error.dart';

void main() {
  test('maps structured codes without displaying diagnostic payloads', () {
    const readonly = api.BridgeError(
      code: 'Readonly',
      message: 'shared changes require ONLINE_READY',
      retryable: true,
    );
    expect(userErrorMessage(readonly), 'Дождитесь подключения к хранилищу');
    expect(userErrorMessage(readonly), isNot(contains('ONLINE_READY')));
    expect(errorDiagnosticCode(readonly), 'bridge.Readonly');
    expect(isTransientConnectivityError(readonly), isTrue);
    expect(isTransientConnectivityError(TimeoutException('secret')), isTrue);
    expect(isTransientConnectivityError(StateError('fatal')), isFalse);
    expect(
      userErrorMessage(TimeoutException('secret')),
      contains('не ответил'),
    );
    expect(
      userErrorMessage(StateError('password=secret')),
      'Не удалось выполнить действие',
    );
    expect(
      userErrorMessage(
        const api.BridgeError(
          code: 'NewCodeFromBackend',
          message: 'token=secret',
          retryable: false,
        ),
      ),
      'Не удалось выполнить действие',
    );
  });

  test('silences canceled operations and coalesces safe diagnostics', () async {
    const canceled = api.BridgeError(
      code: 'Cancelled',
      message: 'some sensitive data',
      retryable: false,
    );
    expect(isSilentError(canceled), isTrue);
    final logs = KiyoraDiagnostics.instance;
    await logs.clear();
    logs.recordError(canceled);
    logs.recordError(canceled);
    expect(logs.entries, hasLength(1));
    expect(logs.entries.single.count, 2);
    expect(logs.exportText(), contains('bridge.Cancelled'));
    expect(logs.exportText(), isNot(contains('sensitive')));
    await logs.clear();
  });
}
