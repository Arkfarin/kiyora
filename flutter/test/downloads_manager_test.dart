import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/api/auth.dart' as auth;
import 'package:kiyora/core/bridge/generated/api/offline.dart' as offline;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/features/settings/downloads_view.dart';

import 'backend_controller_test.dart' show TestApi, TestOperation;

offline.DownloadRow row(
  String id,
  offline.Availability state, {
  String? title,
  int bytes = 0,
}) => offline.DownloadRow(
  title: title,
  artist: 'Artist',
  download: offline.Download(
    id: id,
    trackId: 'track-$id',
    state: state,
    bytesDownloaded: BigInt.from(bytes),
    totalBytes: BigInt.from(2048),
    pinned: true,
  ),
);

class _DownloadsApi extends TestApi {
  List<offline.DownloadRow> rows = [];
  int omitted = 0;
  int reads = 0;
  bool failRead = false;
  bool failCancel = false;
  bool failChange = false;
  Completer<offline.DownloadList>? readGate;
  Completer<void>? cancelGate;
  Completer<void>? changeGate;
  Completer<auth.Operation>? operationGate;
  final cancels = <(String, String)>[];
  final pauses = <(String, String)>[];
  final resumes = <(String, String)>[];

  offline.Download _changeRow(String id, offline.Availability state) {
    if (failChange) throw StateError('change failed');
    final previous = rows.firstWhere((row) => row.download.id == id);
    final changed = offline.Download(
      id: previous.download.id,
      trackId: previous.download.trackId,
      state: state,
      bytesDownloaded: previous.download.bytesDownloaded,
      totalBytes: previous.download.totalBytes,
      pinned: previous.download.pinned,
    );
    rows = [
      for (final row in rows)
        if (row.download.id == id)
          offline.DownloadRow(
            download: changed,
            title: row.title,
            artist: row.artist,
          )
        else
          row,
    ];
    return changed;
  }

  @override
  Future<offline.Download> crateApiOfflinePause({
    required String sessionId,
    required String downloadId,
    required auth.Operation operation,
  }) async {
    pauses.add((sessionId, downloadId));
    await changeGate?.future;
    return _changeRow(downloadId, offline.Availability.paused);
  }

  @override
  Future<offline.Download> crateApiOfflineResume({
    required String sessionId,
    required String downloadId,
    required auth.Operation operation,
  }) async {
    resumes.add((sessionId, downloadId));
    await changeGate?.future;
    return _changeRow(downloadId, offline.Availability.queued);
  }

  @override
  Future<offline.DownloadList> crateApiOfflineDownloads({
    required String sessionId,
  }) async {
    expect(sessionId, 'session');
    reads++;
    if (failRead) throw StateError('read failed');
    return readGate?.future ??
        offline.DownloadList(rows: List.of(rows), omittedHistory: omitted);
  }

  @override
  Future<auth.Operation> crateApiAuthOperationNew() async =>
      operationGate?.future ?? TestOperation();

  @override
  Future<offline.Download> crateApiOfflineCancel({
    required String sessionId,
    required String downloadId,
    required auth.Operation operation,
  }) async {
    cancels.add((sessionId, downloadId));
    await cancelGate?.future;
    if (failCancel) throw StateError('cancel failed');
    return rows.firstWhere((r) => r.download.id == downloadId).download;
  }
}

Future<BackendController> mount(
  WidgetTester tester,
  _DownloadsApi native,
) async {
  RustLib.initMock(api: native);
  final backend = BackendController()..session = TestApi.session;
  addTearDown(() async {
    await backend.close();
    RustLib.dispose();
  });
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.of(context).push<void>(
              MaterialPageRoute<void>(
                builder: (_) => DownloadsView(backend: backend),
              ),
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  await tester.pump();
  return backend;
}

Future<void> tick(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 2));
  await tester.pump();
}

void main() {
  testWidgets(
    'lists active, queued and completed receipts with progress and bounded history notice',
    (tester) async {
      final native = _DownloadsApi()
        ..rows = [
          row(
            'running',
            offline.Availability.downloading,
            title: 'Running',
            bytes: 1024,
          ),
          row('queued', offline.Availability.queued, title: 'Queued'),
          row('done', offline.Availability.fullyCached, title: 'Done'),
        ]
        ..omitted = 5;
      await mount(tester, native);
      expect(find.text('Running'), findsOneWidget);
      expect(find.textContaining('В очереди на загрузку'), findsOneWidget);
      expect(find.textContaining('Загрузка завершена'), findsOneWidget);
      expect(find.textContaining('Скрыто старых записей: 5'), findsOneWidget);
      expect(find.textContaining('не гарантирует'), findsOneWidget);
      expect(find.byTooltip('Отменить загрузку'), findsNWidgets(2));
      expect(
        tester
            .widget<LinearProgressIndicator>(
              find.byType(LinearProgressIndicator),
            )
            .value,
        .5,
      );
      expect(native.reads, 1);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'cancel is single-flight until terminal snapshot; progress polls and stops on close',
    (tester) async {
      final native = _DownloadsApi()
        ..rows = [
          row(
            'job',
            offline.Availability.downloading,
            title: 'Running',
            bytes: 512,
          ),
        ]
        ..cancelGate = Completer<void>();
      final backend = await mount(tester, native);
      await tester.tap(find.byTooltip('Отменить загрузку'));
      await tester.pump();
      expect(native.cancels, [('session', 'job')]);
      expect(
        tester
            .widget<IconButton>(
              find.byWidgetPredicate(
                (w) => w is IconButton && w.tooltip == 'Отменить загрузку',
              ),
            )
            .onPressed,
        isNull,
      );
      expect(backend.busy, isFalse);
      native.cancelGate!.complete();
      await tester.pump();
      expect(find.textContaining('Отмена загрузки…'), findsOneWidget);
      expect(
        tester
            .widget<IconButton>(
              find.byWidgetPredicate(
                (w) => w is IconButton && w.tooltip == 'Отменить загрузку',
              ),
            )
            .onPressed,
        isNull,
      );
      native.rows = [
        row('job', offline.Availability.cancelled, title: 'Running'),
      ];
      await tick(tester);
      expect(find.textContaining('Загрузка отменена'), findsOneWidget);
      expect(find.byTooltip('Отменить загрузку'), findsNothing);
      await tester.pageBack();
      await tester.pumpAndSettle();
      final reads = native.reads;
      await tick(tester);
      expect(native.reads, reads);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('refresh failure retains last snapshot and retry updates it', (
    tester,
  ) async {
    final native = _DownloadsApi()
      ..rows = [row('job', offline.Availability.queued, title: 'Known')];
    await mount(tester, native);
    native.failRead = true;
    await tick(tester);
    expect(find.text('Known'), findsOneWidget);
    expect(find.textContaining('Не удалось обновить загрузки'), findsOneWidget);
    expect(
      find.text('Показано последнее полученное состояние.'),
      findsOneWidget,
    );
    native.failRead = false;
    native.rows = [];
    await tester.tap(find.text('Повторить'));
    await tester.pump();
    expect(find.text('Загрузок пока нет.'), findsOneWidget);
    expect(find.text('Known'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('profile switch fences delayed list result and stops polling', (
    tester,
  ) async {
    final native = _DownloadsApi()
      ..readGate = Completer<offline.DownloadList>();
    final backend = await mount(tester, native);
    backend.session = const api.Session(
      profileId: 'profile',
      sessionId: 'session',
      vaultId: 'new-vault',
    );
    backend.notifyListeners();
    native.readGate!.complete(
      offline.DownloadList(
        rows: [
          row('old', offline.Availability.downloading, title: 'Old profile'),
        ],
        omittedHistory: 0,
      ),
    );
    await tester.pump();
    expect(find.textContaining('Активный профиль изменился'), findsOneWidget);
    expect(find.text('Old profile'), findsNothing);
    await tick(tester);
    expect(native.reads, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'profile switch while allocating cancel handle never dispatches stale cancel',
    (tester) async {
      final native = _DownloadsApi()
        ..rows = [row('old', offline.Availability.queued, title: 'Old')];
      final backend = await mount(tester, native);
      native.operationGate = Completer<auth.Operation>();
      await tester.tap(find.byTooltip('Отменить загрузку'));
      await tester.pump();
      backend.session = const api.Session(
        profileId: 'different',
        sessionId: 'different',
      );
      backend.notifyListeners();
      final operation = TestOperation();
      native.operationGate!.complete(operation);
      await tester.pump();
      expect(native.cancels, isEmpty);
      expect(operation.cancelled, isTrue);
      expect(find.text('Old'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'failed cancel is retryable and missing track metadata has a fallback',
    (tester) async {
      final native = _DownloadsApi()
        ..rows = [row('job', offline.Availability.queued)]
        ..failCancel = true;
      await mount(tester, native);
      expect(find.text('Композиция track-job'), findsOneWidget);
      await tester.tap(find.byTooltip('Отменить загрузку'));
      await tester.pump();
      expect(find.text('Не удалось выполнить действие'), findsOneWidget);
      expect(
        tester
            .widget<IconButton>(
              find.byWidgetPredicate(
                (w) => w is IconButton && w.tooltip == 'Отменить загрузку',
              ),
            )
            .onPressed,
        isNotNull,
      );
      native.failCancel = false;
      await tester.tap(find.byTooltip('Отменить загрузку'));
      await tester.pump();
      expect(native.cancels.length, 2);
      expect(find.textContaining('Отмена загрузки…'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'pause survives list refresh and resumes without creating a new job',
    (tester) async {
      final native = _DownloadsApi()
        ..rows = [
          row(
            'manual',
            offline.Availability.downloading,
            title: 'Manual',
            bytes: 512,
          ),
        ];
      final backend = await mount(tester, native);
      expect(find.byTooltip('Приостановить загрузку'), findsOneWidget);
      expect(find.byTooltip('Отменить загрузку'), findsOneWidget);
      await tester.tap(find.byTooltip('Приостановить загрузку'));
      await tester.pump();
      expect(native.pauses, [('session', 'manual')]);
      expect(find.textContaining('Загрузка приостановлена'), findsOneWidget);
      expect(find.byTooltip('Продолжить загрузку'), findsOneWidget);
      expect(backend.busy, isFalse);
      await tester.tap(find.byTooltip('Продолжить загрузку'));
      await tester.pump();
      expect(native.resumes, [('session', 'manual')]);
      expect(find.textContaining('В очереди на загрузку'), findsOneWidget);
      expect(find.byTooltip('Приостановить загрузку'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'retry action uses existing id and a failed request can be retried',
    (tester) async {
      final native = _DownloadsApi()
        ..rows = [
          row('retry-id', offline.Availability.failedRetryable, title: 'Retry'),
        ]
        ..failChange = true;
      await mount(tester, native);
      expect(find.byTooltip('Повторить загрузку'), findsOneWidget);
      await tester.tap(find.byTooltip('Повторить загрузку'));
      await tester.pump();
      expect(native.resumes, [('session', 'retry-id')]);
      expect(find.text('Не удалось выполнить действие'), findsOneWidget);
      native.failChange = false;
      await tester.tap(find.byTooltip('Повторить загрузку'));
      await tester.pump();
      expect(native.resumes, [
        ('session', 'retry-id'),
        ('session', 'retry-id'),
      ]);
      expect(find.textContaining('В очереди на загрузку'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'pausing is single-flight and profile switch fences a late response',
    (tester) async {
      final native = _DownloadsApi()
        ..rows = [row('stale', offline.Availability.queued, title: 'Stale')]
        ..changeGate = Completer<void>();
      final backend = await mount(tester, native);
      await tester.tap(find.byTooltip('Приостановить загрузку'));
      await tester.pump();
      expect(native.pauses, [('session', 'stale')]);
      expect(
        tester
            .widget<IconButton>(
              find.byWidgetPredicate(
                (w) => w is IconButton && w.tooltip == 'Приостановить загрузку',
              ),
            )
            .onPressed,
        isNull,
      );
      backend.session = const api.Session(
        profileId: 'different',
        sessionId: 'other-session',
      );
      backend.notifyListeners();
      native.changeGate!.complete();
      await tester.pump();
      expect(find.text('Stale'), findsNothing);
      expect(find.textContaining('Активный профиль изменился'), findsOneWidget);
      expect(native.pauses.length, 1);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'screen off stops list polling and resume reads the latest jobs',
    (tester) async {
      final native = _DownloadsApi()
        ..rows = [
          row('job', offline.Availability.downloading, title: 'Running'),
        ];
      await mount(tester, native);
      expect(native.reads, 1);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      native.rows = [
        row('job', offline.Availability.fullyCached, title: 'Done'),
      ];
      await tester.pump(const Duration(seconds: 20));
      expect(native.reads, 1);
      expect(native.pauses, isEmpty);
      expect(native.cancels, isEmpty);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      await tester.pump();
      expect(native.reads, 2);
      expect(find.text('Done'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'covered downloads route stops its 2s timer and refreshes on pop',
    (tester) async {
      final native = _DownloadsApi()
        ..rows = [
          row('job', offline.Availability.downloading, title: 'Running'),
        ];
      await mount(tester, native);
      final navigator = Navigator.of(tester.element(find.text('Running')));
      unawaited(
        navigator.push<void>(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('Cover')),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      final reads = native.reads;
      native.rows = [
        row('job', offline.Availability.fullyCached, title: 'Done'),
      ];
      await tester.pump(const Duration(seconds: 20));
      expect(native.reads, reads);

      navigator.pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(native.reads, reads + 1);
      expect(find.text('Done'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'resume with a pending list read does not start overlapping reads',
    (tester) async {
      final native = _DownloadsApi()
        ..rows = [
          row('job', offline.Availability.downloading, title: 'Running'),
        ];
      await mount(tester, native);
      native.readGate = Completer<offline.DownloadList>();
      await tick(tester);
      final reads = native.reads;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      native.rows = [
        row('job', offline.Availability.fullyCached, title: 'Done'),
      ];
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump(const Duration(seconds: 4));
      expect(native.reads, reads);

      final gate = native.readGate!;
      native.readGate = null;
      gate.complete(
        offline.DownloadList(
          rows: [
            row('job', offline.Availability.downloading, title: 'Running'),
          ],
          omittedHistory: 0,
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(native.reads, reads + 1);
      expect(find.text('Done'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
