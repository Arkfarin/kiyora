import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/api/auth.dart' as auth;
import 'package:kiyora/core/bridge/generated/api/content.dart' as content;
import 'package:kiyora/core/bridge/generated/api/vault.dart' as vault;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/core/state/library_bootstrap.dart';

// Deliberately isolated controller tests. These do not claim native playback or
// Telegram acceptance; the Rust lifecycle tests exercise the real Backend.
class Feed implements api.EventFeed {
  final _events = <api.Notification>[];
  Completer<api.Notification?>? _pending;
  bool closed = false;
  void emit(api.Notification event) {
    if (closed) throw StateError('feed closed');
    final pending = _pending;
    if (pending == null) {
      _events.add(event);
    } else {
      _pending = null;
      pending.complete(event);
    }
  }

  @override
  Future<api.Notification?> next() {
    if (closed) return Future.value(null);
    if (_events.isNotEmpty) return Future.value(_events.removeAt(0));
    return (_pending = Completer<api.Notification?>()).future;
  }

  @override
  Future<void> close() async {
    closed = true;
    _pending?.complete(null);
    _pending = null;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class TestOperation implements auth.Operation {
  bool cancelled = false;
  @override
  Future<void> cancel() async {
    cancelled = true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class TestApi extends RustLibApi {
  final operation = TestOperation();
  @override
  Future<auth.Operation> crateApiAuthOperationNew() async => operation;
  static const session = api.Session(
    profileId: 'profile',
    sessionId: 'session',
  );
  api.Session activeSession = session;
  int initializations = 0;
  int shutdowns = 0;
  int subscriptions = 0;
  int failedSubscriptions = 0;
  Object? subscribeError;
  api.Notification? onSubscribe;
  final feeds = <Feed>[];
  Completer<api.Session?>? startup;
  Object? startupError;
  Object? shutdownError;
  Object? switchError;
  var runtimeMode = vault.Mode.authRequired;
  vault.Creation? creation;
  Completer<api.Playback>? playbackRead;
  api.Playback playbackState = const api.Playback.idle();
  Completer<api.Playback>? controlGate;
  Completer<auth.Authorization>? authorizationRead;
  int authorizationReads = 0;
  final controls = <api.Transport>[];
  @override
  Future<auth.Authorization> crateApiAuthStatus({required String sessionId}) {
    authorizationReads++;
    return authorizationRead?.future ??
        Future.value(const auth.Authorization.ready());
  }

  String sequence = '0';
  final trackReads = <(String, Completer<content.TrackDetail?>)>[];
  @override
  Future<content.TrackDetail?> crateApiContentTrack({
    required String sessionId,
    required String trackId,
  }) {
    final pending = Completer<content.TrackDetail?>();
    trackReads.add((trackId, pending));
    return pending.future;
  }

  @override
  Future<api.Playback> crateApiControl({
    required String sessionId,
    required api.Transport action,
  }) async {
    controls.add(action);
    return controlGate == null ? playbackState : await controlGate!.future;
  }

  @override
  Future<vault.Status> crateApiVaultStatus() async =>
      vault.Status(session: activeSession, mode: runtimeMode);
  @override
  Future<api.Session?> crateApiInitialize({
    String? resources,
    BigInt? windowHandle,
  }) async {
    initializations++;
    if (startupError case final Object e) throw e;
    return startup == null ? activeSession : await startup!.future;
  }

  @override
  Future<List<api.Profile>> crateApiProfiles() async => [
    const api.Profile(id: 'profile', label: 'Test'),
  ];
  @override
  Future<api.EventFeed> crateApiSubscribe() async {
    subscriptions++;
    if (subscribeError case final failure?) throw failure;
    if (failedSubscriptions > 0) {
      failedSubscriptions--;
      throw StateError('subscription unavailable');
    }
    final feed = Feed();
    feeds.add(feed);
    if (onSubscribe case final api.Notification event) {
      onSubscribe = null;
      feed.emit(event);
    }
    return feed;
  }

  @override
  Future<vault.SessionDetails> crateApiVaultSessionDetails({
    required String sessionId,
  }) async => vault.SessionDetails(
    session: activeSession,
    eventSequence: sequence,
    apiConfigured: false,
    connection: 'not_started',
    serviceRunning: false,
    repairRequired: false,
    playbackVolume: 1.0,
    creation: creation,
  );
  @override
  Future<api.ProjectionMarker> crateApiProjectionMarker({
    required String sessionId,
  }) async => api.ProjectionMarker(
    session: activeSession,
    sequence: sequence,
    cursor: '0',
    trackCount: BigInt.one,
    playlistCount: BigInt.zero,
  );
  @override
  Future<api.Playback> crateApiPlayback({required String sessionId}) async =>
      playbackRead == null ? playbackState : await playbackRead!.future;
  @override
  Future<api.QueuePage> crateApiQueue({
    required String sessionId,
    required int offset,
    required int limit,
  }) async => api.QueuePage(
    queue: api.Queue(
      id: 'queue',
      revision: BigInt.zero,
      total: BigInt.zero,
      shuffle: false,
      repeat: api.Repeat.off,
    ),
    offset: 0,
    trackIds: [],
    details: [],
  );
  @override
  Future<api.Session> crateApiSwitchProfile({required String profileId}) async {
    if (switchError case final Object e) throw e;
    return session;
  }

  @override
  Future<void> crateApiShutdown() async {
    shutdowns++;
    if (shutdownError case final Object e) throw e;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late TestApi native;
  late BackendController controller;
  setUp(() {
    native = TestApi();
    RustLib.initMock(api: native);
    controller = BackendController();
  });
  tearDown(() async {
    native.shutdownError = null;
    await controller.close();
    RustLib.dispose();
  });

  test(
    'repeated and concurrent starts attach one backend and one feed',
    () async {
      await Future.wait([controller.start(), controller.start()]);
      await controller.start();
      expect(native.initializations, 1);
      expect(native.feeds, hasLength(1));
    },
  );
  test('startup errors reach the application and allow retry', () async {
    native.startupError = StateError('startup failed');
    await expectLater(controller.start(), throwsStateError);
    expect(controller.starting, isFalse);
    native.startupError = null;
    await controller.start();
    expect(controller.session, TestApi.session);
  });
  testWidgets('offline feed at launch keeps local session and recovers', (
    tester,
  ) async {
    native.failedSubscriptions = 2;
    await controller.start();
    expect(controller.session, TestApi.session);
    expect(controller.starting, isFalse);
    expect(controller.feedRecovering, isTrue);
    expect(native.initializations, 1);
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(seconds: 4));
    expect(native.feeds.where((feed) => !feed.closed), hasLength(1));
    expect(controller.feedRecovering, isFalse);
    expect(native.initializations, 1);
  });
  testWidgets('permanent native subscription errors do not spin retry loops', (
    tester,
  ) async {
    native.subscribeError = const api.BridgeError(
      code: 'DatabaseCorrupt',
      message: 'confidential internal detail',
      retryable: false,
    );
    await expectLater(controller.start(), throwsA(isA<api.BridgeError>()));
    expect(native.subscriptions, 1);
    await tester.pump(const Duration(minutes: 3));
    expect(native.subscriptions, 1);
    expect(controller.feedRecovering, isFalse);
    expect(controller.error, isA<api.BridgeError>());
  });
  test(
    'failed profile switch restores the existing session subscription',
    () async {
      await controller.start();
      native.switchError = StateError('profile busy');
      await controller.chooseProfile('locked-profile');
      expect(controller.error, isStateError);
      expect(controller.session, TestApi.session);
      expect(native.feeds, hasLength(2));
      expect(native.feeds.first.closed, isTrue);
      expect(native.feeds.last.closed, isFalse);
    },
  );
  test(
    'exit racing initialization waits and shuts down the initialized runtime',
    () async {
      native.startup = Completer();
      final start = controller.start();
      final close = controller.close();
      native.startup!.complete(TestApi.session);
      await Future.wait([start, close]);
      expect(native.shutdowns, 1);
      expect(native.feeds, isEmpty);
      expect(controller.session, isNull);
    },
  );
  test('failed exit allows another exit attempt', () async {
    await controller.start();
    native.shutdownError = StateError('shutdown failed');
    await expectLater(controller.close(), throwsStateError);
    native.shutdownError = null;
    await controller.close();
    expect(native.shutdowns, 2);
  });
  test('snapshot restores runtime mode after missed status events', () async {
    await controller.start();
    expect(controller.runtime?.mode, vault.Mode.authRequired);
    native.runtimeMode = vault.Mode.degradedReadonly;
    await controller.refresh();
    expect(controller.runtime?.mode, vault.Mode.degradedReadonly);
  });
  const readonly = api.BridgeError(
    code: 'Readonly',
    message: 'shared changes require ONLINE_READY',
    retryable: true,
  );
  const savedSession = api.Session(
    profileId: 'profile',
    sessionId: 'session',
    vaultId: 'vault',
  );

  test('snapshot clears a sync flag whose completion event was lost', () async {
    native.activeSession = savedSession;
    native.runtimeMode = vault.Mode.syncing;
    await controller.start();
    expect(controller.syncRunning.value, isTrue);
    native.runtimeMode = vault.Mode.onlineReady;
    native.sequence = '4';
    // The old event feed did not deliver Sync(false) or Runtime(OnlineReady).
    await controller.refresh();
    expect(controller.runtime?.mode, vault.Mode.onlineReady);
    expect(controller.syncRunning.value, isFalse);
    expect(
      chooseLibraryBootstrap(
        localTracksAvailable: false,
        mode: controller.runtime?.mode,
        syncing: controller.syncRunning.value,
      ),
      LibraryBootstrapStage.confirmedEmpty,
    );
  });

  testWidgets(
    'failed creation preserves binding before a playback read fails',
    (tester) async {
      await controller.start();
      const failure = api.BridgeError(
        code: 'Timeout',
        message: 'Initialization did not complete',
        retryable: true,
      );
      const intent = vault.Creation(
        vaultId: 'vault',
        chatId: '-1001234567890',
        stage: 'initializing',
      );
      native.playbackRead = Completer<api.Playback>();
      final create = controller.operateVault((id, op) async {
        native.activeSession = savedSession;
        native.runtimeMode = vault.Mode.syncing;
        native.creation = intent;
        throw failure;
      });
      await tester.pump();
      expect(controller.session, savedSession);
      expect(controller.details?.creation, intent);
      expect(controller.runtime?.mode, vault.Mode.syncing);
      expect(controller.busy, isTrue);
      native.playbackRead!.completeError(StateError('Playback read failed'));
      await create;
      expect(controller.error, failure);
      expect(controller.hasLibrary, isTrue);
      expect(controller.details?.creation, intent);
      expect(controller.busy, isFalse);
      await controller.close();
    },
  );

  testWidgets(
    'slow startup opens local library before snapshot and keeps sync state',
    (tester) async {
      native.activeSession = savedSession;
      native.runtimeMode = vault.Mode.syncing;
      native.playbackRead = Completer();
      final start = controller.start();
      await tester.pump();
      expect(controller.starting, isTrue);
      expect(controller.hasLibrary, isTrue);
      final feed = native.feeds.single;
      feed.emit(
        const api.Notification(
          session: savedSession,
          sequence: '1',
          change: api.Change.runtime(
            state: vault.Status(
              session: savedSession,
              mode: vault.Mode.syncing,
            ),
          ),
        ),
      );
      feed.emit(
        const api.Notification(
          session: savedSession,
          sequence: '2',
          change: api.Change.sync_(running: true),
        ),
      );
      native.playbackRead!.complete(const api.Playback.idle());
      await start;
      await tester.pump();
      expect(controller.error, isNull);
      expect(controller.runtime?.mode, vault.Mode.syncing);
      expect(controller.syncRunning.value, isTrue);
      expect(
        chooseLibraryBootstrap(
          localTracksAvailable: false,
          mode: controller.runtime?.mode,
          syncing: controller.syncRunning.value,
        ),
        LibraryBootstrapStage.initialSync,
      );
      expect(
        chooseLibraryBootstrap(
          localTracksAvailable: true,
          mode: controller.runtime?.mode,
          syncing: controller.syncRunning.value,
        ),
        LibraryBootstrapStage.ready,
      );
    },
  );

  testWidgets(
    'offline startup and recovery update runtime without user errors',
    (tester) async {
      native.activeSession = savedSession;
      native.runtimeMode = vault.Mode.reconnecting;
      await controller.start();
      final feed = native.feeds.single;
      feed.emit(
        const api.Notification(
          session: savedSession,
          sequence: '1',
          change: api.Change.runtime(
            state: vault.Status(
              session: savedSession,
              mode: vault.Mode.reconnecting,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(controller.error, isNull);
      expect(controller.hasLibrary, isTrue);
      expect(controller.runtime?.mode, vault.Mode.reconnecting);
      expect(
        chooseLibraryBootstrap(
          localTracksAvailable: false,
          mode: controller.runtime?.mode,
          syncing: controller.syncRunning.value,
        ),
        LibraryBootstrapStage.offline,
      );
      feed.emit(
        const api.Notification(
          session: savedSession,
          sequence: '2',
          change: api.Change.runtime(
            state: vault.Status(
              session: savedSession,
              mode: vault.Mode.onlineReady,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(controller.error, isNull);
      expect(controller.runtime?.mode, vault.Mode.onlineReady);
    },
  );

  testWidgets('normal startup and explicit command errors remain independent', (
    tester,
  ) async {
    native.activeSession = savedSession;
    native.runtimeMode = vault.Mode.onlineReady;
    await controller.start();
    expect(controller.error, isNull);
    expect(controller.runtime?.mode, vault.Mode.onlineReady);
    expect(controller.hasLibrary, isTrue);
    expect(controller.syncRunning.value, isFalse);
    await controller.action(() async => throw readonly);
    expect(controller.error, same(readonly));
    expect(controller.errorPresentedLocally, isFalse);
    await controller.action(
      () async => throw readonly,
      localErrorFeedback: true,
    );
    expect(controller.error, same(readonly));
    expect(controller.errorPresentedLocally, isTrue);
    controller.clearError();
    native.feeds.single.emit(
      const api.Notification(
        session: savedSession,
        sequence: '1',
        change: api.Change.warning(error: readonly),
      ),
    );
    await tester.pump();
    expect(controller.error, same(readonly));
    expect(controller.errorPresentedLocally, isFalse);
    controller.clearError();
    const corruption = api.BridgeError(
      code: 'DatabaseCorrupt',
      message: 'corrupt',
      retryable: false,
    );
    native.feeds.single.emit(
      const api.Notification(
        session: savedSession,
        sequence: '2',
        change: api.Change.warning(error: corruption),
      ),
    );
    await tester.pump();
    expect(controller.error, same(corruption));
  });
  test('background operation cannot block interactive transport', () async {
    await controller.start();
    final importWork = Completer<void>();
    final background = controller.action(() => importWork.future);
    expect(controller.busy, true);
    await controller.transport(const api.Transport.next());
    expect(native.controls, [const api.Transport.next()]);
    importWork.complete();
    await background;
  });
  test('rapid interactive commands remain ordered and bounded', () async {
    await controller.start();
    native.controlGate = Completer<api.Playback>();
    final first = controller.transport(const api.Transport.next());
    final second = controller.transport(const api.Transport.previous());
    await Future<void>.delayed(Duration.zero);
    expect(native.controls, [const api.Transport.next()]);
    native.controlGate!.complete(const api.Playback.idle());
    await Future.wait([first, second]);
    expect(native.controls, [
      const api.Transport.next(),
      const api.Transport.previous(),
    ]);
  });
  testWidgets('slow auth refresh cannot hold up playback events', (
    tester,
  ) async {
    await controller.start();
    native.authorizationRead = Completer<auth.Authorization>();
    final feed = native.feeds.single;
    feed.emit(
      const api.Notification(
        session: TestApi.session,
        sequence: '1',
        change: api.Change.authChanged(),
      ),
    );
    await tester.pump();
    expect(native.authorizationReads, 1);
    feed.emit(
      const api.Notification(
        session: TestApi.session,
        sequence: '2',
        change: api.Change.playback(
          state: api.Playback.failed(code: 'Synthetic playback state'),
        ),
      ),
    );
    await tester.pump();
    expect(controller.playback.value, isA<api.Playback_Failed>());
    native.authorizationRead!.complete(const auth.Authorization.ready());
    await tester.pump();
    expect(controller.authorization, const auth.Authorization.ready());
  });

  testWidgets('sync progress is isolated from the global backend notifier', (
    tester,
  ) async {
    await controller.start();
    var rootNotifications = 0;
    controller.addListener(() => rootNotifications++);
    native.feeds.single.emit(
      const api.Notification(
        session: TestApi.session,
        sequence: '1',
        change: api.Change.sync_(running: true),
      ),
    );
    await tester.pump();
    expect(controller.syncRunning.value, true);
    expect(rootNotifications, 0);
  });

  testWidgets('late A read cannot overwrite metadata after A to B to A', (
    tester,
  ) async {
    await controller.start();
    for (final id in ['a', 'b', 'a']) {
      native.playbackState = api.Playback.ended(trackId: id);
      await controller.transport(const api.Transport.next());
    }
    expect(native.trackReads.map((read) => read.$1), ['a', 'b', 'a']);
    final latest = trackDetail('a', 'Updated title');
    native.trackReads[2].$2.complete(latest);
    await tester.pump();
    native.trackReads[0].$2.complete(trackDetail('a', 'Old title'));
    native.trackReads[1].$2.completeError(StateError('stale read failed'));
    await tester.pump();
    expect(controller.currentTrack.value, latest);
    expect(controller.error, isNull);
  });

  testWidgets(
    'library changes refresh playing metadata without clearing artwork',
    (tester) async {
      await controller.start();
      native.playbackState = const api.Playback.ended(trackId: 'a');
      await controller.transport(const api.Transport.next());
      final before = trackDetail('a', 'Before edit');
      native.trackReads.single.$2.complete(before);
      await tester.pump();
      controller.libraryRevision.value++;
      expect(controller.currentTrack.value, before);
      final after = trackDetail('a', 'After edit');
      native.trackReads.last.$2.complete(after);
      await tester.pump();
      expect(controller.currentTrack.value, after);
    },
  );

  testWidgets('track read after shutdown cannot restore cleared metadata', (
    tester,
  ) async {
    await controller.start();
    native.playbackState = const api.Playback.ended(trackId: 'a');
    await controller.transport(const api.Transport.next());
    await controller.close();
    native.trackReads.single.$2.complete(trackDetail('a', 'Late result'));
    await tester.pump();
    expect(controller.currentTrack.value, isNull);
  });

  testWidgets('manual refresh supersedes a pending automatic reconnect', (
    tester,
  ) async {
    await controller.start();
    await native.feeds.single.close();
    await tester.pump();
    await controller.refresh();
    expect(native.feeds.where((feed) => !feed.closed), hasLength(1));
    await tester.pump(const Duration(seconds: 2));
    expect(native.feeds.where((feed) => !feed.closed), hasLength(1));
  });

  testWidgets('refresh buffers events until the snapshot is applied', (
    tester,
  ) async {
    await controller.start();
    native.playbackRead = Completer();
    final refresh = controller.refresh();
    await tester.pump();
    const latest = api.Playback.failed(code: 'AudioDeviceUnavailable');
    native.feeds.last.emit(
      const api.Notification(
        session: TestApi.session,
        sequence: '2',
        change: api.Change.playback(state: latest),
      ),
    );
    await tester.pump();
    native.playbackRead!.complete(const api.Playback.idle());
    await refresh;
    await tester.pump();
    expect(controller.playback.value, latest);
  });

  testWidgets('resync replaces the feed and rejects pre-snapshot events', (
    tester,
  ) async {
    await controller.start();
    native.sequence = '10';
    native.runtimeMode = vault.Mode.reconnecting;
    native.feeds.single.emit(
      const api.Notification(change: api.Change.resync(missedEvents: '3')),
    );
    await tester.pump();
    expect(native.feeds, hasLength(2));
    expect(native.feeds.first.closed, isTrue);
    expect(controller.runtime?.mode, vault.Mode.reconnecting);
    native.feeds.last.emit(
      const api.Notification(
        session: TestApi.session,
        sequence: '9',
        change: api.Change.playback(state: api.Playback.failed(code: 'old')),
      ),
    );
    await tester.pump();
    expect(controller.playback.value, const api.Playback.idle());
    native.feeds.last.emit(
      const api.Notification(
        session: TestApi.session,
        sequence: '11',
        change: api.Change.playback(state: api.Playback.failed(code: 'new')),
      ),
    );
    await tester.pump();
    expect(controller.playback.value, const api.Playback.failed(code: 'new'));
  });

  testWidgets('failed resync retries and restores one live feed', (
    tester,
  ) async {
    await controller.start();
    native.failedSubscriptions = 1;
    native.feeds.single.emit(
      const api.Notification(change: api.Change.resync(missedEvents: '1')),
    );
    await tester.pump();
    expect(controller.error, isStateError);
    expect(native.subscriptions, 2);
    await tester.pump(const Duration(seconds: 2));
    expect(native.subscriptions, 3);
    expect(native.feeds.where((feed) => !feed.closed), hasLength(1));
  });

  testWidgets('reconnect continues after five failures with one live feed', (
    tester,
  ) async {
    await controller.start();
    native.failedSubscriptions = 6;
    await controller.refresh();
    for (var attempt = 0; attempt < 7; attempt++) {
      await tester.pump(const Duration(seconds: 66));
    }
    expect(native.subscriptions, 8);
    expect(native.feeds.where((feed) => !feed.closed), hasLength(1));
    expect(controller.feedRecovering, isFalse);
    expect(controller.error, isNull);
  });

  testWidgets(
    'another overflow during reattachment starts a fresh subscription',
    (tester) async {
      await controller.start();
      native.onSubscribe = const api.Notification(
        change: api.Change.resync(missedEvents: '2'),
      );
      await controller.refresh();
      await tester.pump();
      expect(native.subscriptions, 3);
      expect(native.feeds.where((feed) => !feed.closed), hasLength(1));
    },
  );
  testWidgets('event resync does not cancel an active user operation', (
    tester,
  ) async {
    await controller.start();
    final completed = Completer<void>();
    final operation = controller.operate((_) => completed.future);
    await tester.pump();
    native.feeds.single.emit(
      const api.Notification(change: api.Change.resync(missedEvents: '1')),
    );
    await tester.pump();
    expect(native.feeds, hasLength(2));
    expect(native.operation.cancelled, isFalse);
    completed.complete();
    await operation;
    expect(native.operation.cancelled, isTrue);
  });
}

content.TrackDetail trackDetail(String id, String title) => content.TrackDetail(
  id: id,
  revision: '1',
  metadata: content.Metadata(
    title: title,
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
  sources: [],
);
