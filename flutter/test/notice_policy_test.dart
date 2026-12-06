import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/api/edits.dart' as edits;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/notifications/notice_presenter.dart';
import 'package:kiyora/core/state/backend_controller.dart';

import 'backend_controller_test.dart' show TestApi;

void main() {
  test('only actionable command states request global notices', () {
    for (final state in [
      edits.CommandState.created,
      edits.CommandState.sending,
      edits.CommandState.serverAck,
      edits.CommandState.reconciling,
      edits.CommandState.applied,
    ]) {
      expect(commandNeedsAttention(state), isFalse, reason: state.name);
    }
    for (final state in [
      edits.CommandState.rejected,
      edits.CommandState.telegramError,
      edits.CommandState.unknown,
    ]) {
      expect(commandNeedsAttention(state), isTrue, reason: state.name);
    }
  });

  testWidgets('distinct errors wait for their turn; duplicates are coalesced', (
    tester,
  ) async {
    final presenter = KiyoraNoticePresenter();
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (builderContext) {
              context = builderContext;
              return const SizedBox();
            },
          ),
        ),
      ),
    );

    expect(
      presenter.show(context, code: 'error.a', message: 'Первая ошибка'),
      isTrue,
    );
    expect(
      presenter.show(context, code: 'error.a', message: 'Первая ошибка'),
      isFalse,
    );
    expect(
      presenter.show(context, code: 'error.b', message: 'Вторая ошибка'),
      isTrue,
    );
    await tester.pump();
    expect(find.text('Первая ошибка'), findsOneWidget);
    expect(find.text('Вторая ошибка'), findsNothing);

    await tester.pump(const Duration(seconds: 5));
    expect(find.text('Первая ошибка'), findsNothing);
    expect(find.text('Вторая ошибка'), findsOneWidget);

    presenter.dispose();
    await tester.pump();
    expect(find.text('Вторая ошибка'), findsNothing);
  });

  testWidgets('cancelled errors are silent but failures remain visible', (
    tester,
  ) async {
    final presenter = KiyoraNoticePresenter();
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (builderContext) {
              context = builderContext;
              return const SizedBox();
            },
          ),
        ),
      ),
    );
    expect(
      presenter.showError(
        context,
        const api.BridgeError(
          code: 'Cancelled',
          message: 'user cancelled',
          retryable: false,
        ),
      ),
      isFalse,
    );
    expect(
      presenter.showError(
        context,
        const api.BridgeError(
          code: 'Storage',
          message: 'token must not be shown',
          retryable: true,
        ),
      ),
      isTrue,
    );
    await tester.pump();
    expect(
      find.text('Не удалось сохранить данные на устройстве'),
      findsOneWidget,
    );
    expect(find.textContaining('token'), findsNothing);
    presenter.dispose();
  });

  test(
    'dialog-scoped errors and commands stop being suppressed on release',
    () async {
      final native = TestApi();
      RustLib.initMock(api: native);
      final backend = BackendController();
      try {
        await backend.start();
        backend.presentCommandLocally('first-operation');
        expect(backend.isCommandPresentedLocally('first-operation'), isTrue);
        expect(backend.isCommandPresentedLocally('second-operation'), isFalse);
        backend.releaseLocalCommand('first-operation');
        expect(backend.isCommandPresentedLocally('first-operation'), isFalse);

        await backend.action(
          () async => throw StateError('local'),
          localErrorFeedback: true,
        );
        expect(backend.errorPresentedLocally, isTrue);
        backend.clearError();
        expect(backend.errorPresentedLocally, isFalse);
        await backend.action(() async => throw StateError('global'));
        expect(backend.errorPresentedLocally, isFalse);
      } finally {
        await backend.close();
        RustLib.dispose();
      }
    },
  );
}
