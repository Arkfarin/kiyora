import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../bridge/generated/api/auth.dart' as auth;
import '../bridge/generated/api/content.dart' as content;
import '../bridge/generated/api/edits.dart' as edits;
import '../bridge/generated/api.dart' as api;
import '../bridge/generated/api/vault.dart' as vault;
import 'profile_local_deletion.dart';
import 'ui_preferences.dart';
import '../../features/imports/import_draft_store.dart';

/// Process-owned projection of Rust state. Widgets only attach listeners.
class BackendController extends ChangeNotifier {
  BackendController() {
    libraryRevision.addListener(_refreshCurrentTrack);
  }

  ProfileLocalDeletion? _profileLocalDeletion;
  final Set<Future<void> Function()> _profileTransitionFlushers = {};

  /// Persist unsubmitted user intent before Rust closes the old session.
  /// An unsuccessful flush must abort switching/deletion/shutdown rather than
  /// silently discarding an editable draft or retrying under a new profile.
  void registerProfileTransitionFlush(Future<void> Function() flush) =>
      _profileTransitionFlushers.add(flush);

  void unregisterProfileTransitionFlush(Future<void> Function() flush) =>
      _profileTransitionFlushers.remove(flush);

  Future<void> _flushBeforeProfileTransition() async {
    for (final flush in _profileTransitionFlushers.toList(growable: false)) {
      await flush();
    }
  }

  /// Called after loading UI preferences, before native startup. Ensures a
  /// deletion interrupted after Rust's commit also clears Flutter-owned data.
  void configureProfileLocalData(UiPreferencesStore preferences) {
    _profileLocalDeletion = ProfileLocalDeletion(
      preferences,
      importDraftRoot: ImportDraftStore.recoveryRoot(),
    );
  }

  api.Session? session;
  List<api.Profile> profiles = [];
  auth.Authorization? authorization;
  vault.SessionDetails? details;
  vault.Status? runtime;
  bool starting = true;
  bool busy = false;
  bool get canCancel => busy && _operation != null;
  bool get switchingProfile => _switching != null;
  Object? error;
  Object? _locallyPresentedError;
  bool get errorPresentedLocally =>
      error != null && identical(error, _locallyPresentedError);
  final Set<String> _locallyPresentedCommands = <String>{};

  /// Dialogs that display command outcomes inline claim their operation only
  /// while open; later asynchronous failures can then reach the global notice.
  void presentCommandLocally(String operationId) =>
      _locallyPresentedCommands.add(operationId);
  void releaseLocalCommand(String operationId) =>
      _locallyPresentedCommands.remove(operationId);
  bool isCommandPresentedLocally(String operationId) =>
      _locallyPresentedCommands.contains(operationId);
  final playback = ValueNotifier<api.Playback>(const api.Playback.idle());
  final playbackVolume = ValueNotifier<double>(1.0);
  final queue = ValueNotifier<api.Queue?>(null);
  final currentTrack = ValueNotifier<content.TrackDetail?>(null);
  final syncRunning = ValueNotifier<bool>(false);
  final libraryRevision = ValueNotifier<int>(0);

  /// Heart/membership changes only invalidate favorite-related surfaces.
  /// A local favorite toggle must not request every home/library section again.
  final favoriteRevision = ValueNotifier<int>(0);
  final jobRevision = ValueNotifier<int>(0);
  final commandResults = ValueNotifier<edits.Command?>(null);
  api.EventFeed? _feed;
  Future<void>? _feedRecovery;
  Timer? _feedRetryTimer;
  Completer<void>? _feedRetryWake;
  bool _feedRecovering = false;
  bool get feedRecovering => _feedRecovering;
  auth.Operation? _operation;
  int _epoch = 0;
  int _trackRequest = 0;
  (String, int, int)? _favoriteKey;
  final _favoriteLookups = <String, Future<bool>>{};
  final _favoriteOverrides = <String, (String, int, bool)>{};
  final _favoriteEditTails = <String, Future<void>>{};
  int _favoriteEditToken = 0;
  int _authRequest = 0;
  bool _closing = false;
  Future<void>? _starting;
  Future<void>? _switching;
  Future<void>? _closeFuture;
  Future<void>? _interactiveTail;
  int _interactivePending = 0;
  static const int _maxInteractivePending = 16;
  int _localMutationPending = 0;
  static const int _maxLocalMutationPending = 16;
  bool _started = false;
  Timer? _refreshTimer;

  String get sessionId {
    final id = session?.sessionId;
    if (id == null) throw StateError('Choose a profile first');
    return id;
  }

  bool get hasLibrary => session?.vaultId != null;

  Future<void> start({String? resources, BigInt? windowHandle}) {
    if (_closing) return Future.error(StateError('KIYORA is closing'));
    if (_started) return Future.value();
    return _starting ??= _start(
      resources,
      windowHandle,
    ).whenComplete(() => _starting = null);
  }

  Future<void> _start(String? resources, BigInt? windowHandle) async {
    starting = true;
    error = null;
    notifyListeners();
    try {
      session = await api.initialize(
        resources: resources,
        windowHandle: windowHandle,
      );
      if (_closing) return;
      // The local profile is already open. Let the UI render its local library
      // while profile listing and the event-feed snapshot finish asynchronously.
      notifyListeners();
      profiles = await api.profiles();
      if (_closing) return;
      try {
        await _profileLocalDeletion?.reconcile(
          profiles.map((profile) => profile.id),
        );
      } catch (failure) {
        // Local cache cleanup is retryable; the durable marker remains.
        // Do not prevent another valid profile from opening.
        error = failure;
      }
      try {
        await _attach();
      } catch (failure) {
        // Permanent native errors need a visible user action; repeating a
        // corrupt projection or missing keyring indefinitely cannot heal it.
        if (failure is api.BridgeError && !failure.retryable) rethrow;
        // Initialization and the local profile succeeded. Recover a transient
        // feed/snapshot error without stranding the user on the startup page.
        unawaited(_reconnectFeed(_epoch));
      }
      _started = true;
    } catch (e) {
      error = e;
      rethrow;
    } finally {
      starting = false;
      notifyListeners();
    }
  }

  Future<void> chooseProfile(String id) =>
      _switching ??= _chooseProfile(id).whenComplete(() => _switching = null);

  Future<void> _chooseProfile(String id) async {
    await action(() async {
      await _flushBeforeProfileTransition();
      await _detach();
      try {
        final next = await api.switchProfile(profileId: id);
        _clearSession();
        session = next;
      } finally {
        // Backend validates the target before releasing the previous profile.
        // A rejected switch must restore subscriptions to that live session.
        await _attach();
      }
    });
  }

  Future<void> createProfile(String label) async {
    await action(() async {
      await _flushBeforeProfileTransition();
      final profile = await api.createProfile(label: label.trim());
      profiles = await api.profiles();
      await _detach();
      try {
        final next = await api.switchProfile(profileId: profile.id);
        _clearSession();
        session = next;
      } finally {
        await _attach();
      }
    });
  }

  Future<void> renameProfile(String id, String label) => action(() async {
    await api.renameProfile(profileId: id, label: label.trim());
    profiles = await api.profiles();
  });

  Future<void> deleteProfile(String id) => action(() async {
    await _flushBeforeProfileTransition();
    await _detach();
    try {
      await _profileLocalDeletion?.begin(id);
      final next = await api.deleteProfile(profileId: id);
      if (next?.sessionId != session?.sessionId) {
        _clearSession();
        session = next;
      }
    } catch (_) {
      // A cleanup failure can occur after the backend has closed the old session.
      // Reconcile with durable backend state before attaching any event listeners.
      final next = await api.initialize();
      if (next?.sessionId != session?.sessionId) {
        _clearSession();
        session = next;
      }
      rethrow;
    } finally {
      try {
        profiles = await api.profiles();
        await _profileLocalDeletion?.reconcile(
          profiles.map((profile) => profile.id),
        );
      } finally {
        await _attach();
      }
    }
  });

  void _clearSession() {
    _locallyPresentedCommands.clear();
    _locallyPresentedError = null;
    _trackRequest++;
    _authRequest++;
    authorization = null;
    details = null;
    runtime = null;
    playback.value = const api.Playback.idle();
    playbackVolume.value = 1.0;
    queue.value = null;
    currentTrack.value = null;
    _favoriteKey = null;
    _favoriteLookups.clear();
    _favoriteOverrides.clear();
    _favoriteEditTails.clear();
    syncRunning.value = false;
    commandResults.value = null;
    notifyListeners();
  }

  Future<void> _detach({bool cancelOperation = true}) async {
    _epoch++;
    // Recovery loops are fenced by the old epoch; the next profile owns its
    // own loop and never waits for the previous profile's backoff timer.
    _feedRecovery = null;
    _feedRetryTimer?.cancel();
    _feedRetryTimer = null;
    if (_feedRetryWake case final wake?) {
      _feedRetryWake = null;
      if (!wake.isCompleted) wake.complete();
    }
    if (_feedRecovering) {
      _feedRecovering = false;
      notifyListeners();
    }
    _authRequest++;
    _refreshTimer?.cancel();
    _refreshTimer = null;
    final operation = cancelOperation ? _operation : null;
    if (cancelOperation) _operation = null;
    final feed = _feed;
    _feed = null;
    await operation?.cancel();
    await feed?.close();
  }

  Future<void> _resubscribe() async {
    // Fence the old consumer, delayed reconnects and outstanding reads before
    // subscribing again. The new feed buffers events while its snapshot loads.
    final detached = _detach(cancelOperation: false);
    final epoch = _epoch;
    await detached;
    if (_closing || epoch != _epoch) return;
    try {
      await _attach();
    } catch (e) {
      if (!_closing && epoch == _epoch) {
        error = e;
        notifyListeners();
        unawaited(_reconnectFeed(epoch));
      }
      rethrow;
    }
  }

  Future<void> _attach() async {
    if (_closing || session == null) return;
    final epoch = _epoch;
    // Subscribe before the snapshot so no transition can fall between them.
    final feed = await api.subscribe();
    if (epoch != _epoch || _closing) {
      await feed.close();
      return;
    }
    _feed = feed;
    try {
      final watermark = await _snapshot(epoch);
      if (epoch == _epoch) unawaited(_consume(feed, epoch, watermark));
    } catch (_) {
      await feed.close();
      if (identical(_feed, feed)) _feed = null;
      rethrow;
    }
  }

  Future<BigInt> _snapshot(int epoch) async {
    final id = sessionId;
    final info = await vault.sessionDetails(sessionId: id);
    if (epoch != _epoch) return BigInt.zero;
    if (info.session.sessionId != id) {
      throw StateError('The active profile changed while refreshing');
    }
    final bindingChanged = session != info.session;
    final creationChanged = details?.creation != info.creation;
    details = info;
    playbackVolume.value = info.playbackVolume.clamp(0.0, 1.0);
    session = info.session;
    // A durable binding/creation intent must be visible even when a later
    // projection or playback query fails. The retry can then safely resume it.
    if (bindingChanged || creationChanged) notifyListeners();
    BigInt watermark = BigInt.parse(info.eventSequence);
    if (info.session.vaultId != null) {
      final marker = await api.projectionMarker(sessionId: id);
      if (epoch != _epoch) return BigInt.zero;
      watermark = BigInt.parse(marker.sequence);
      session = marker.session;
    }
    final status = await vault.status();
    if (epoch != _epoch) return BigInt.zero;
    if (status.session.sessionId != id) {
      throw StateError('The active profile changed while refreshing');
    }
    final runtimeChanged = runtime != status || session != status.session;
    runtime = status;
    session = status.session;
    syncRunning.value = status.mode == vault.Mode.syncing;
    if (runtimeChanged) notifyListeners();
    final state = await api.playback(sessionId: id);
    final queued = await api.queue(sessionId: id, offset: 0, limit: 1);
    if (epoch != _epoch) return BigInt.zero;
    playback.value = state;
    queue.value = queued.queue;
    // An unconnected profile is valid and must still show onboarding.
    if (info.connection != 'not_started') {
      try {
        final latest = await auth.status(sessionId: id);
        if (epoch == _epoch) authorization = latest;
      } on api.BridgeError catch (e) {
        if (e.code != 'NotConnected' && e.code != 'AuthRequired') rethrow;
      }
    }
    if (epoch != _epoch) return BigInt.zero;
    libraryRevision.value++;
    jobRevision.value++;
    notifyListeners();
    return watermark;
  }

  Future<void> _consume(api.EventFeed feed, int epoch, BigInt watermark) async {
    try {
      while (!_closing && epoch == _epoch) {
        final event = await feed.next();
        if (epoch != _epoch || _closing) return;
        if (event == null) break;
        if (event.change is api.Change_Resync) {
          // Replace the damaged feed before taking a fresh snapshot.
          await _resubscribe();
          return;
        }
        if (event.session?.sessionId != session?.sessionId) continue;
        final sequence = BigInt.tryParse(event.sequence ?? '');
        if (sequence != null && sequence <= watermark) continue;
        if (sequence != null) watermark = sequence;
        switch (event.change) {
          case api.Change_Playback(:final state):
            _setPlayback(state);
          case api.Change_Queue(:final state):
            queue.value = state;
          case api.Change_Runtime(:final state):
            runtime = state;
            session = state.session;
            // Runtime is the durable state; a missed Sync(false) must not
            // keep a newly created empty library behind the bootstrap gate.
            syncRunning.value = state.mode == vault.Mode.syncing;
            notifyListeners();
          case api.Change_AuthChanged():
            // A slow Telegram authorization lookup must not pause consumption
            // of playback/queue events from the same native event feed.
            unawaited(_refreshAuthorization(epoch));
          case api.Change_Job():
            jobRevision.value++;
          case api.Change_Command(:final result):
            commandResults.value = result;
          case api.Change_Warning(:final error):
            this.error = error;
            notifyListeners();
          case api.Change_Library() || api.Change_Playlist():
            _refreshTimer ??= Timer(const Duration(milliseconds: 120), () {
              _refreshTimer = null;
              if (epoch == _epoch) libraryRevision.value++;
            });
          case api.Change_Sync(:final running):
            syncRunning.value = running;
          case api.Change_Refresh():
            await _resubscribe();
            return;
          case api.Change_Resync():
            break;
        }
      }
    } catch (e) {
      if (epoch == _epoch && !_closing) {
        error = e;
        notifyListeners();
      }
    } finally {
      await feed.close();
      if (identical(_feed, feed)) _feed = null;
    }
    await _reconnectFeed(epoch);
  }

  Future<void> _refreshAuthorization(int epoch) async {
    final request = ++_authRequest;
    final profile = session?.sessionId;
    if (profile == null || _closing) return;
    try {
      final latest = await auth.status(sessionId: profile);
      if (!_closing &&
          epoch == _epoch &&
          request == _authRequest &&
          session?.sessionId == profile) {
        authorization = latest;
        notifyListeners();
      }
    } catch (e) {
      if (!_closing && epoch == _epoch && request == _authRequest) {
        error = e;
        notifyListeners();
      }
    }
  }

  Future<void> _reconnectFeed(int epoch) {
    if (_closing || epoch != _epoch || _feed != null) {
      return Future.value();
    }
    // Several consumers can observe the same feed closure. Only one recovery
    // resubscribes; Telegram connection recovery remains Rust-owned.
    if (_feedRecovery case final active?) return active;
    final recovery = _recoverFeed(epoch);
    _feedRecovery = recovery;
    unawaited(
      recovery.whenComplete(() {
        if (identical(_feedRecovery, recovery)) _feedRecovery = null;
      }),
    );
    return recovery;
  }

  Future<void> _recoverFeed(int epoch) async {
    _feedRecovering = true;
    notifyListeners();
    var seconds = 1;
    final jitter = Random();
    try {
      while (!_closing && epoch == _epoch && _feed == null) {
        // Jitter prevents several application instances from reconnecting in
        // lockstep. This never retries an unknown-outcome user mutation.
        final wake = Completer<void>();
        final timer = Timer(
          Duration(milliseconds: seconds * 1000 + jitter.nextInt(500)),
          wake.complete,
        );
        _feedRetryWake = wake;
        _feedRetryTimer = timer;
        await wake.future;
        timer.cancel();
        if (identical(_feedRetryWake, wake)) _feedRetryWake = null;
        if (identical(_feedRetryTimer, timer)) _feedRetryTimer = null;
        if (_closing || epoch != _epoch || _feed != null) return;
        try {
          await _attach();
          if (_feed != null) {
            error = null;
            notifyListeners();
            return;
          }
        } on api.BridgeError catch (failure) {
          if (!failure.retryable) {
            error = failure;
            notifyListeners();
            return;
          }
          seconds = (seconds * 2).clamp(1, 60);
        } catch (_) {
          // A lost event subscription is recoverable. Diagnostics remain in
          // the native layer and the shell has one passive status indicator.
          seconds = (seconds * 2).clamp(1, 60);
        }
      }
    } finally {
      if (!_closing && epoch == _epoch) {
        _feedRecovering = false;
        notifyListeners();
      }
    }
  }

  void _setPlayback(api.Playback state) {
    final oldTrack = playbackTrackId(playback.value);
    playback.value = state;
    if (oldTrack != playbackTrackId(state)) _refreshCurrentTrack();
  }

  void _refreshCurrentTrack() {
    if (!_closing) unawaited(_loadCurrentTrack(_epoch));
  }

  Future<void> _loadCurrentTrack(int epoch) async {
    final request = ++_trackRequest;
    final trackId = playbackTrackId(playback.value);
    // Keep the current artwork visible while refreshing its metadata.
    if (currentTrack.value?.id != trackId) currentTrack.value = null;
    if (trackId == null || session == null) return;
    bool isCurrent() =>
        !_closing &&
        epoch == _epoch &&
        request == _trackRequest &&
        playbackTrackId(playback.value) == trackId;
    try {
      final track = await content.track(sessionId: sessionId, trackId: trackId);
      if (isCurrent()) currentTrack.value = track;
    } catch (e) {
      if (isCurrent()) {
        error = e;
        notifyListeners();
      }
    }
  }

  /// A single indexed membership lookup is reused by the player and menus.
  /// Reading a heart never materializes an entire favorites list.
  Future<bool> isFavorite(String trackId) {
    final pending = _favoriteOverrides[trackId];
    if (pending != null && pending.$1 == sessionId) {
      return Future.value(pending.$3);
    }
    final key = (sessionId, libraryRevision.value, favoriteRevision.value);
    if (_favoriteKey != key) {
      _favoriteKey = key;
      _favoriteLookups.clear();
    }
    return _favoriteLookups.putIfAbsent(trackId, () async {
      try {
        final result = await edits.favoriteMembership(
          sessionId: key.$1,
          setName: 'liked',
          trackIds: [trackId],
        );
        if (_closing ||
            session?.sessionId != key.$1 ||
            libraryRevision.value != key.$2 ||
            favoriteRevision.value != key.$3 ||
            result.length != 1) {
          throw StateError('Favorite state changed while reading it');
        }
        return result.single;
      } catch (_) {
        if (_favoriteKey == key) _favoriteLookups.remove(trackId);
        rethrow;
      }
    });
  }

  /// Publish the user's desired heart immediately. Writes for the same track
  /// remain ordered even if the native bridge or SQLite is temporarily busy.
  /// A failed write restores the indexed membership read; a committed local
  /// write keeps its value in the small cache until the next library revision.
  Future<void> updateFavoriteOptimistically(
    String trackId,
    bool value,
    Future<bool> Function() persist,
  ) {
    final profile = session?.sessionId;
    if (_closing || profile == null || switchingProfile) return Future.value();
    final epoch = _epoch;
    final token = ++_favoriteEditToken;
    _favoriteOverrides[trackId] = (profile, token, value);
    favoriteRevision.value++;

    Future<void> submit() async {
      if (_closing || epoch != _epoch || session?.sessionId != profile) return;
      var committed = false;
      try {
        committed = await persist();
      } catch (exception) {
        if (!_closing && epoch == _epoch) {
          error = exception;
          notifyListeners();
        }
      } finally {
        if (_closing ||
            epoch != _epoch ||
            session?.sessionId != profile ||
            _favoriteOverrides[trackId]?.$2 != token) {
          return;
        }
        _favoriteOverrides.remove(trackId);
        favoriteRevision.value++;
        _favoriteKey = (profile, libraryRevision.value, favoriteRevision.value);
        _favoriteLookups.clear();
        if (committed) _favoriteLookups[trackId] = Future.value(value);
      }
    }

    final previous = _favoriteEditTails[trackId];
    final next = previous == null ? submit() : previous.then((_) => submit());
    _favoriteEditTails[trackId] = next;
    return next.whenComplete(() {
      if (identical(_favoriteEditTails[trackId], next)) {
        _favoriteEditTails.remove(trackId);
      }
    });
  }

  /// User commands aren't automatically replayed after timeout.
  Future<void> action(
    Future<void> Function() command, {
    bool localErrorFeedback = false,
  }) async {
    if (_closing) return;
    if (busy) {
      error = StateError('Another profile or library operation is in progress');
      _locallyPresentedError = localErrorFeedback ? error : null;
      notifyListeners();
      return;
    }
    busy = true;
    error = null;
    _locallyPresentedError = null;
    notifyListeners();
    try {
      await command();
    } catch (e) {
      error = e;
      _locallyPresentedError = localErrorFeedback ? e : null;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> operate(
    Future<void> Function(auth.Operation) command, {
    bool localErrorFeedback = false,
  }) => action(() async {
    final operation = await auth.Operation.newInstance();
    _operation = operation;
    notifyListeners(); // The wait is cancellable only once the handle exists.
    try {
      await command(operation);
    } finally {
      if (identical(_operation, operation)) _operation = null;
      await operation.cancel();
    }
  }, localErrorFeedback: localErrorFeedback);

  /// Device-local edits must remain responsive during Telegram sync/import.
  /// They use their own bounded lane, independent of the audio transport lane
  /// and the global profile/long-operation busy indicator.
  Future<void> localMutation(
    Future<void> Function(auth.Operation) command, {
    bool localErrorFeedback = false,
  }) async {
    if (_closing || session == null || switchingProfile) return;
    if (_localMutationPending >= _maxLocalMutationPending) {
      error = StateError('Too many local edits are pending');
      _locallyPresentedError = localErrorFeedback ? error : null;
      notifyListeners();
      return;
    }
    final epoch = _epoch;
    _localMutationPending++;
    try {
      final operation = await auth.Operation.newInstance();
      try {
        if (_closing || epoch != _epoch || session == null) return;
        await command(operation);
      } finally {
        await operation.cancel();
      }
    } catch (e) {
      if (!_closing && epoch == _epoch) {
        error = e;
        _locallyPresentedError = localErrorFeedback ? e : null;
        notifyListeners();
      }
    } finally {
      _localMutationPending--;
    }
  }

  Future<void> cancel() async => _operation?.cancel();

  /// Surface a failed user-initiated read that runs outside the command lanes.
  void reportError(Object failure) {
    if (_closing) return;
    error = failure;
    _locallyPresentedError = null;
    notifyListeners();
  }

  void clearError() {
    error = null;
    _locallyPresentedError = null;
    notifyListeners();
  }

  Future<void> refresh() => action(_resubscribe);

  /// Creation/attachment can change the vault within the same profile session.
  /// Reconcile even when the runtime event was missed or the command failed
  /// after persisting a creation intent. Never automatically repeat a create.
  Future<void> operateVault(
    Future<vault.Status> Function(String sessionId, auth.Operation operation)
    command,
  ) => operate((operation) async {
    final id = sessionId;
    try {
      final status = await command(id, operation);
      if (_closing || session?.sessionId != id) return;
      if (status.session.sessionId != id) {
        throw StateError('The active profile changed while updating the vault');
      }
      // Retain the verified binding even if the subsequent subscription fails.
      if (!hasLibrary && status.session.vaultId != null) {
        session = status.session;
        runtime = status;
        syncRunning.value = status.mode == vault.Mode.syncing;
        notifyListeners();
      }
    } catch (_) {
      if (!_closing && session?.sessionId == id) {
        try {
          await _resubscribe();
        } catch (_) {
          // Keep the original command failure; feed recovery is independent.
        }
      }
      rethrow;
    }
    if (!_closing && session?.sessionId == id) await _resubscribe();
  });

  /// Ordered, bounded interactive commands use a separate lane from imports,
  /// Telegram authentication, sync and other long-running cancellable work.
  /// A command is never silently dropped due to a background busy flag.
  Future<void> _interactive(Future<void> Function() command) {
    if (_closing) return Future<void>.value();
    if (_interactivePending >= _maxInteractivePending) {
      error = StateError('Too many playback commands are pending');
      notifyListeners();
      return Future<void>.value();
    }
    final epoch = _epoch;
    _interactivePending++;
    Future<void> run() async {
      if (_closing || epoch != _epoch || session == null) return;
      try {
        await command();
      } catch (e) {
        if (!_closing && epoch == _epoch) {
          error = e;
          notifyListeners();
        }
      }
    }

    // Begin the first control request immediately. A deferred first command
    // adds latency and can stall a widget-test fake async clock.
    final previous = _interactiveTail;
    final next = previous == null ? run() : previous.then((_) => run());
    _interactiveTail = next;
    return next.whenComplete(() {
      _interactivePending--;
      if (identical(_interactiveTail, next)) _interactiveTail = null;
    });
  }

  Future<void> transport(api.Transport command) => _interactive(() async {
    final epoch = _epoch;
    final state = await api.control(sessionId: sessionId, action: command);
    if (epoch == _epoch) _setPlayback(state);
  });
  Future<void> setVolume(double value) async {
    if (!value.isFinite) return;
    final adjusted = value.clamp(0.0, 1.0);
    playbackVolume.value = adjusted;
    await transport(api.Transport.setVolume(volume: adjusted));
  }

  Future<void> togglePlayback() => transport(
    playbackWantsAudio(playback.value)
        ? const api.Transport.pause()
        : const api.Transport.resume(),
  );
  Future<void> play(List<String> tracks, int index) => _interactive(() async {
    final epoch = _epoch;
    final state = await api.play(
      sessionId: sessionId,
      trackIds: tracks,
      position: index,
    );
    if (epoch == _epoch) queue.value = state;
  });
  Future<void> playContext(
    Future<api.Queue> Function(String sessionId) command,
  ) => _interactive(() async {
    final epoch = _epoch;
    final state = await command(sessionId);
    if (epoch == _epoch) queue.value = state;
  });
  Future<void> editQueue(api.QueueEdit edit) => _interactive(() async {
    final q = queue.value;
    if (q == null) return;
    final epoch = _epoch;
    try {
      final state = await api.editQueue(
        sessionId: sessionId,
        queueId: q.id,
        revision: q.revision,
        edit: edit,
      );
      if (epoch == _epoch) queue.value = state;
    } catch (_) {
      final fresh = await api.queue(sessionId: sessionId, offset: 0, limit: 1);
      if (epoch == _epoch) queue.value = fresh.queue;
      rethrow; // A conflict is shown; never silently apply to a different order.
    }
  });
  Future<void> connect() => action(() async {
    authorization = await auth.connect(sessionId: sessionId);
    await _resubscribe();
  });
  Future<void> login(auth.Login input) => operate((operation) async {
    authorization = await auth.authenticate(
      sessionId: sessionId,
      input: input,
      operation: operation,
    );
    await _resubscribe();
  });
  Future<void> reconnect() => action(() async {
    authorization = await auth.reconnect(sessionId: sessionId);
    await _resubscribe();
  });

  /// Sign out of Telegram without deleting the local profile or its library.
  Future<void> logoutTelegram() => action(() async {
    await auth.logout(sessionId: sessionId);
    authorization = const auth.Authorization.closed();
    await _resubscribe();
  });

  /// Cancel an unfinished QR login before returning to phone entry. Reconnect
  /// alone restores the same QR state from TDLib's persisted authorization.
  Future<void> restartLogin() => action(() async {
    final latest = await auth.status(sessionId: sessionId);
    if (latest is auth.Authorization_Ready) {
      authorization = latest;
      await _resubscribe();
      return;
    }
    if (latest is! auth.Authorization_QrConfirmation) {
      authorization = latest;
      return;
    }
    await auth.logout(sessionId: sessionId);
    authorization = await auth.connect(sessionId: sessionId);
    await _resubscribe();
  });
  Future<void> synchronize() => operate((operation) async {
    await vault.synchronize(sessionId: sessionId, operation: operation);
    await _resubscribe();
  });
  Future<void> close() =>
      _closeFuture ??= _close().whenComplete(() => _closeFuture = null);

  Future<void> _close() async {
    _closing = true;
    try {
      await _flushBeforeProfileTransition();
      await _detach();
      // If exit races startup, let initialization settle before shutting down
      // the runtime it created. An initialization error is already displayed.
      try {
        await _starting;
      } catch (e) {
        error = e;
      }
      await api.shutdown();
      _started = false;
      session = null;
      _clearSession();
    } catch (e) {
      _closing = false;
      error = e;
      notifyListeners();
      rethrow;
    }
  }
}

String? playbackTrackId(api.Playback state) => switch (state) {
  api.Playback_Playing(:final trackId) ||
  api.Playback_Paused(:final trackId) ||
  api.Playback_Buffering(:final trackId) ||
  api.Playback_Ended(:final trackId) => trackId,
  api.Playback_Failed(:final trackId) => trackId,
  _ => null,
};

bool playbackWantsAudio(api.Playback state) =>
    state is api.Playback_Playing || state is api.Playback_Buffering;

(int, int) playbackTime(api.Playback state) => switch (state) {
  api.Playback_Playing(:final positionMs, :final durationMs) ||
  api.Playback_Paused(:final positionMs, :final durationMs) ||
  api.Playback_Buffering(
    :final positionMs,
    :final durationMs,
  ) => (positionMs.toInt(), durationMs.toInt()),
  _ => (0, 0),
};
