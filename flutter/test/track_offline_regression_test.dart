import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/api/auth.dart' as auth;
import 'package:kiyora/core/bridge/generated/api/content.dart' as content;
import 'package:kiyora/core/bridge/generated/api/offline.dart' as offline;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/features/library/track_offline.dart';

import 'backend_controller_test.dart' show TestApi, TestOperation;

class _OfflineApi extends TestApi {
  int ids = 0;
  String? preferred = 'source';
  String? activeId;
  var availability = offline.Availability.remoteOnly;
  bool pinned = false;
  final starts = <String>[];
  final cancels = <String>[];
  final pins = <(String, bool)>[];
  final statusSources = <String>[];
  Completer<void>? cancelGate;
  Completer<void>? statusGate;
  bool failStatus = false;
  bool failStatusAfterCancel = false;
  final terminalReceipts = <String, offline.Availability>{};

  @override
  Future<String> crateApiNewOperationId() async => 'id-${++ids}';

  @override
  Future<auth.Operation> crateApiAuthOperationNew() async => TestOperation();

  @override
  Future<content.TrackDetail?> crateApiContentTrack({
    required String sessionId,
    required String trackId,
  }) async => content.TrackDetail(
    id: trackId,
    revision: '1',
    metadata: content.Metadata(
      title: 'Track',
      artist: '',
      album: '',
      albumArtist: '',
      durationMs: BigInt.zero,
      year: 0,
      genre: '',
      trackNumber: 0,
      trackTotal: 0,
      discNumber: 0,
      bitrate: 0,
      codec: '',
      composer: '',
      comment: '',
      copyright: '',
      publisher: '',
      language: '',
    ),
    preferredSourceId: preferred,
    sources: [if (preferred != null) content.Source(id: preferred!)],
  );

  offline.Download result(String id, String trackId) {
    final state = terminalReceipts[id] ?? availability;
    final isActive =
        state == offline.Availability.downloading ||
        state == offline.Availability.queued;
    return offline.Download(
      id: isActive ? activeId! : id,
      trackId: trackId,
      state: state,
      bytesDownloaded: BigInt.from(isActive ? 1024 : 0),
      totalBytes: BigInt.from(2048),
      pinned: pinned,
    );
  }

  void automatic(String id) {
    activeId = id;
    availability = offline.Availability.downloading;
    pinned = false;
  }

  @override
  Future<offline.Download> crateApiOfflineStatus({
    required String sessionId,
    required String downloadId,
    required String trackId,
    required String sourceId,
    required auth.Operation operation,
  }) async {
    statusSources.add(sourceId);
    if (failStatus) {
      failStatus = false;
      throw StateError('status failed');
    }
    final snapshot = result(downloadId, trackId);
    await statusGate?.future;
    return snapshot;
  }

  @override
  Future<offline.Download> crateApiOfflineDownload({
    required String sessionId,
    required String downloadId,
    required String trackId,
    required String sourceId,
    required bool pinned,
    required auth.Operation operation,
  }) async {
    starts.add(sourceId);
    activeId = downloadId;
    availability = offline.Availability.downloading;
    this.pinned = pinned;
    return result(downloadId, trackId);
  }

  @override
  Future<offline.Download> crateApiOfflineCancel({
    required String sessionId,
    required String downloadId,
    required auth.Operation operation,
  }) async {
    cancels.add(downloadId);
    await cancelGate?.future;
    failStatus = failStatusAfterCancel;
    return result(downloadId, 'track');
  }

  @override
  Future<void> crateApiOfflinePin({
    required String sessionId,
    required String trackId,
    required String sourceId,
    required bool pinned,
    required auth.Operation operation,
  }) async {
    pins.add((sourceId, pinned));
    if (availability != offline.Availability.fullyCached) {
      throw StateError('cache entry missing');
    }
    this.pinned = pinned;
  }
}

Future<BackendController> _mount(
  WidgetTester tester,
  _OfflineApi native,
) async {
  RustLib.initMock(api: native);
  final backend = BackendController()..session = TestApi.session;
  addTearDown(() async {
    await backend.close();
    RustLib.dispose();
  });
  final track = api.Track(
    id: 'track',
    revision: '1',
    title: 'Track',
    artist: '',
    album: '',
    durationMs: BigInt.zero,
  );
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showTrackOffline(context, backend, track),
            child: const Text('Open'),
          ),
        ),
      ),
    ),
  );
  await _tap(tester, 'Open');
  return backend;
}

Future<void> _tap(WidgetTester tester, String text) async {
  await tester.tap(find.text(text));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  await tester.pump();
}

Future<void> _dispose(WidgetTester tester) =>
    tester.pumpWidget(const SizedBox.shrink());

void main() {
  testWidgets('offline polling stops in background and catches up on resume', (
    tester,
  ) async {
    final native = _OfflineApi();
    await _mount(tester, native);
    await tester.pump();
    expect(find.text('Не скачано'), findsOneWidget);
    final reads = native.statusSources.length;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    native.automatic('background-job');
    await tester.pump(const Duration(seconds: 10));
    expect(native.statusSources.length, reads);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump();
    expect(native.statusSources.length, reads + 1);
    expect(find.text('Загрузка…'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 500));
    expect(native.statusSources.length, reads + 2);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump(const Duration(seconds: 10));
    expect(native.statusSources.length, reads + 2);
    expect(native.starts, isEmpty);
    expect(native.cancels, isEmpty);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await _dispose(tester);
  });

  testWidgets('covered offline panel stops polling and refreshes on return', (
    tester,
  ) async {
    final native = _OfflineApi()..automatic('background-job');
    await _mount(tester, native);
    final navigator = Navigator.of(tester.element(find.text('Офлайн-доступ')));
    unawaited(
      navigator.push<void>(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('Cover')),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    final reads = native.statusSources.length;
    native.availability = offline.Availability.fullyCached;
    await tester.pump(const Duration(seconds: 10));
    expect(native.statusSources.length, reads);

    navigator.pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(
      find.text('В кэше, может быть удалено автоматически'),
      findsOneWidget,
    );
    expect(native.starts, isEmpty);
    expect(native.cancels, isEmpty);
    final cachedReads = native.statusSources.length;
    await tester.pump(const Duration(seconds: 10));
    expect(native.statusSources.length, cachedReads);
    await _dispose(tester);
  });

  testWidgets('resuming with pending offline read does not overlap polling', (
    tester,
  ) async {
    final native = _OfflineApi();
    await _mount(tester, native);
    native.statusGate = Completer<void>();
    await tester.pump(const Duration(seconds: 2));
    final reads = native.statusSources.length;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 5));
    native.automatic('background-job');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(const Duration(seconds: 5));
    expect(native.statusSources.length, reads);
    final gate = native.statusGate!;
    native.statusGate = null;
    gate.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump();
    expect(native.statusSources.length, reads + 1);
    expect(find.text('Загрузка…'), findsOneWidget);
    await _dispose(tester);
  });

  testWidgets('download preflight adopts a newly started automatic job', (
    tester,
  ) async {
    final native = _OfflineApi();
    await _mount(tester, native);
    expect(find.text('Скачать'), findsOneWidget);
    native.automatic('automatic');
    await _tap(tester, 'Скачать');
    expect(native.starts, isEmpty);
    expect(find.text('Загрузка…'), findsOneWidget);
    expect(find.textContaining('обычный кэш'), findsOneWidget);
    expect(find.text('Скачать'), findsNothing);
    await _dispose(tester);
  });

  testWidgets(
    'open uncached panel discovers automatic job and replacement after terminal receipt',
    (tester) async {
      final native = _OfflineApi();
      await _mount(tester, native);
      native.automatic('first');
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(find.text('Загрузка…'), findsOneWidget);
      native.terminalReceipts['first'] = offline.Availability.cancelled;
      native.automatic('second');
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(find.text('Загрузка…'), findsOneWidget);
      await _tap(tester, 'Отменить загрузку');
      expect(native.cancels, ['second']);
      await _dispose(tester);
    },
  );

  testWidgets('download preflight pins a file cached since opening', (
    tester,
  ) async {
    final native = _OfflineApi();
    await _mount(tester, native);
    native.availability = offline.Availability.fullyCached;
    await _tap(tester, 'Скачать');
    expect(native.starts, isEmpty);
    expect(native.pins, [('source', true)]);
    expect(find.text('Сохранено для офлайн-доступа'), findsOneWidget);
    await _dispose(tester);
  });

  testWidgets(
    'accepted cancel survives status failure and reopening with one progress bar',
    (tester) async {
      final native = _OfflineApi()
        ..automatic('automatic')
        ..cancelGate = Completer<void>()
        ..failStatusAfterCancel = true;
      await _mount(tester, native);
      await _tap(tester, 'Отменить загрузку');
      expect(native.cancels, ['automatic']);
      expect(find.text('Отмена загрузки…'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      native.cancelGate!.complete();
      await tester.pump();
      expect(find.textContaining('status failed'), findsOneWidget);
      await _tap(tester, 'Закрыть');
      await _tap(tester, 'Open');
      expect(find.text('Отмена загрузки…'), findsOneWidget);
      final cancel = tester.widget<TextButton>(
        find.ancestor(
          of: find.text('Отменить загрузку'),
          matching: find.byType(TextButton),
        ),
      );
      expect(cancel.onPressed, isNull);
      expect(native.cancels, ['automatic']);
      native.availability = offline.Availability.cancelled;
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(find.text('Загрузка отменена'), findsOneWidget);
      await _dispose(tester);
    },
  );

  testWidgets(
    'changed source refreshes without dispatching the stale download',
    (tester) async {
      final native = _OfflineApi();
      await _mount(tester, native);
      native.preferred = 'replacement';
      await _tap(tester, 'Скачать');
      expect(native.starts, isEmpty);
      expect(native.statusSources.last, 'replacement');
      expect(find.textContaining('Источник аудио изменился'), findsOneWidget);
      await _tap(tester, 'Скачать');
      expect(native.starts, ['replacement']);
      await _dispose(tester);
    },
  );

  testWidgets(
    'changed vault binding invalidates a panel even if session ID is reused',
    (tester) async {
      final native = _OfflineApi();
      final backend = await _mount(tester, native);
      backend.session = const api.Session(
        profileId: 'profile',
        sessionId: 'session',
        vaultId: 'new-vault',
      );
      backend.notifyListeners();
      await tester.pump();
      expect(
        find.text('Активный профиль изменился. Откройте трек заново.'),
        findsOneWidget,
      );
      expect(find.text('Скачать'), findsNothing);
      expect(native.starts, isEmpty);
      await _dispose(tester);
    },
  );

  testWidgets(
    'evicted cached entry reconciles to downloadable state on failed pin',
    (tester) async {
      final native = _OfflineApi()
        ..availability = offline.Availability.fullyCached;
      await _mount(tester, native);
      native.availability = offline.Availability.remoteOnly;
      await _tap(tester, 'Сохранить для офлайн-доступа');
      expect(find.text('Не скачано'), findsOneWidget);
      expect(find.text('Скачать'), findsOneWidget);
      expect(find.textContaining('cache entry missing'), findsOneWidget);
      await _dispose(tester);
    },
  );

  testWidgets('unavailable source can refresh without starting a download', (
    tester,
  ) async {
    final native = _OfflineApi()
      ..availability = offline.Availability.unavailable;
    await _mount(tester, native);
    expect(find.text('Источник недоступен'), findsOneWidget);
    expect(find.text('Скачать'), findsNothing);
    native.availability = offline.Availability.remoteOnly;
    await _tap(tester, 'Обновить состояние');
    expect(find.text('Скачать'), findsOneWidget);
    expect(native.starts, isEmpty);
    await _dispose(tester);
  });
}
