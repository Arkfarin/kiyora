import 'dart:async';

import 'package:kiyora_ui/kiyora_ui.dart'
    show ObsidianButton, ObsidianButtonVariant;
import 'package:material_ui/material_ui.dart';

import '../../core/bridge/generated/api.dart' as api;
import '../../core/bridge/generated/api/vault.dart' as vault;
import '../../core/state/backend_controller.dart';
import '../../core/state/library_bootstrap.dart';
import '../../core/notifications/user_error.dart';
import '../../core/theme/kiyora_theme.dart';
import 'onboarding.dart';

/// The local projection is checked with a one-row query. On repeat launches a
/// positive result shows the saved library immediately, even without network.
/// A zero-row result must be paired with confirmed native sync state before
/// showing an empty library screen.
class InitialLibraryGate extends StatefulWidget {
  const InitialLibraryGate({
    super.key,
    required this.backend,
    required this.child,
  });

  final BackendController backend;
  final Widget child;

  @override
  State<InitialLibraryGate> createState() => _InitialLibraryGateState();
}

class _InitialLibraryGateState extends State<InitialLibraryGate>
    with WidgetsBindingObserver {
  // SQLite has a five-second busy timeout. Give the bridge sufficient time
  // to report that failure while still making a stalled local read retryable.
  static const _localProbeTimeout = Duration(seconds: 15);
  String? _sessionId;
  String? _vaultId;
  bool? _hasLocalTracks;
  Object? _probeError;
  bool _probing = false;
  bool _dirty = false;
  bool _wasReady = false;
  int _readyRevision = 0;
  DateTime? _lastProbe;
  Timer? _probeTimer;
  int _generation = 0;

  BackendController get b => widget.backend;

  @override
  void initState() {
    super.initState();
    _sessionId = b.session?.sessionId;
    _vaultId = b.session?.vaultId;
    _wasReady = _nativeReady;
    WidgetsBinding.instance.addObserver(this);
    _subscribe(b);
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _scheduleProbe(force: true),
    );
  }

  void _subscribe(BackendController controller) {
    controller.addListener(_backendChanged);
    controller.libraryRevision.addListener(_libraryChanged);
    controller.syncRunning.addListener(_syncChanged);
  }

  void _unsubscribe(BackendController controller) {
    controller.removeListener(_backendChanged);
    controller.libraryRevision.removeListener(_libraryChanged);
    controller.syncRunning.removeListener(_syncChanged);
  }

  @override
  void didUpdateWidget(covariant InitialLibraryGate oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.backend != b) {
      _unsubscribe(oldWidget.backend);
      _subscribe(b);
      _sessionId = null;
    }
    _backendChanged();
  }

  void _backendChanged() {
    final session = b.session?.sessionId;
    final vaultId = b.session?.vaultId;
    if (session != _sessionId || vaultId != _vaultId) {
      _generation++;
      _sessionId = session;
      _vaultId = vaultId;
      _hasLocalTracks = null;
      _probeError = null;
      _probeTimer?.cancel();
      _probing = false;
      _dirty = false;
      _lastProbe = null;
      _wasReady = _nativeReady;
      _scheduleProbe(force: true);
    }
    _observeReady();
    if (mounted) setState(() {});
  }

  bool get _nativeReady =>
      b.runtime?.mode == vault.Mode.onlineReady && !b.syncRunning.value;

  void _observeReady() {
    final ready = _nativeReady;
    if (ready && !_wasReady && _hasLocalTracks != true) {
      // A zero-row read taken before reconciliation cannot confirm emptiness.
      // Fence even an in-flight read and query again after the ready transition.
      _readyRevision++;
      _hasLocalTracks = null;
      _probeError = null;
      _scheduleProbe(force: true);
    }
    _wasReady = ready;
  }

  void _libraryChanged() {
    if (_hasLocalTracks != true) _scheduleProbe();
  }

  void _syncChanged() {
    _observeReady();
    if (mounted) setState(() {});
  }

  void _scheduleProbe({bool force = false}) {
    if (!mounted || _sessionId == null || _hasLocalTracks == true) return;
    _probeTimer?.cancel();
    if (_probing) {
      _dirty = true;
      return;
    }
    final since = _lastProbe == null
        ? const Duration(seconds: 2)
        : DateTime.now().difference(_lastProbe!);
    final delay = force || since >= const Duration(seconds: 1)
        ? Duration.zero
        : const Duration(seconds: 1) - since;
    if (delay == Duration.zero) {
      unawaited(_checkLocal());
    } else {
      _probeTimer = Timer(delay, () => unawaited(_checkLocal()));
    }
  }

  Future<void> _checkLocal() async {
    if (_probing || _hasLocalTracks == true) return;
    final session = _sessionId;
    if (session == null || !b.hasLibrary) return;
    final generation = _generation;
    final readyRevision = _readyRevision;
    _probing = true;
    try {
      final tracks = await api
          .library_(sessionId: session, query: null, offset: 0, limit: 1)
          .timeout(_localProbeTimeout);
      if (!mounted ||
          generation != _generation ||
          b.session?.sessionId != session) {
        return;
      }
      setState(() {
        if (tracks.isNotEmpty || readyRevision == _readyRevision) {
          _hasLocalTracks = tracks.isNotEmpty;
        }
        _probeError = null;
      });
    } catch (error) {
      if (mounted &&
          generation == _generation &&
          readyRevision == _readyRevision &&
          b.session?.sessionId == session) {
        setState(() => _probeError = error);
      }
    } finally {
      if (generation == _generation) {
        _lastProbe = DateTime.now();
        _probing = false;
        if (_dirty) {
          _dirty = false;
          _scheduleProbe(force: readyRevision != _readyRevision);
        }
      }
    }
  }

  Future<void> _login() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (routeContext) => Scaffold(
          appBar: AppBar(title: const Text('Подключить Telegram')),
          body: SafeArea(
            child: Onboarding(
              backend: b,
              onConnected: () => Navigator.of(routeContext).pop(),
            ),
          ),
        ),
      ),
    );
    if (mounted) _scheduleProbe(force: true);
  }

  Future<void> _retry() async {
    if (b.starting || b.busy || b.switchingProfile) return;
    final session = b.session?.sessionId;
    _scheduleProbe(force: true);
    if (_nativeReady) return; // Only the local read needs retrying.
    await b.refresh();
    if (!mounted ||
        b.session?.sessionId != session ||
        b.busy ||
        b.switchingProfile ||
        _nativeReady)
      return;
    if (b.runtime?.mode == vault.Mode.authRequired) return;
    if (b.details?.creation?.chatId case final String chatId) {
      await b.operateVault(
        (id, op) =>
            vault.resumeCreation(sessionId: id, chatId: chatId, operation: op),
      );
    } else if (b.runtime?.mode == vault.Mode.reconnecting ||
        b.runtime?.mode == vault.Mode.degradedReadonly) {
      await b.reconnect();
    } else if (b.hasLibrary && b.runtime?.mode == vault.Mode.syncing) {
      // Explicit user retry only. Rust serializes reconciliation, and the
      // controller's busy guard prevents duplicate concurrent user requests.
      await b.synchronize();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || _hasLocalTracks == true) return;
    _scheduleProbe(force: true);
    if (!_nativeReady && !b.starting && !b.busy && !b.switchingProfile) {
      unawaited(b.refresh());
    }
  }

  @override
  void dispose() {
    _generation++;
    WidgetsBinding.instance.removeObserver(this);
    _probeTimer?.cancel();
    _unsubscribe(b);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final status = chooseLibraryBootstrap(
      localTracksAvailable: _hasLocalTracks,
      mode: b.runtime?.mode,
      syncing: b.syncRunning.value,
      switchingProfile: b.switchingProfile,
      repairRequired: b.details?.repairRequired ?? false,
      probeFailed:
          _probeError != null ||
          (!_nativeReady &&
              !b.busy &&
              b.error != null &&
              !isSilentError(b.error) &&
              b.runtime?.mode == vault.Mode.syncing),
    );
    final hasLibrary =
        status == LibraryBootstrapStage.ready ||
        status == LibraryBootstrapStage.confirmedEmpty;
    return AnimatedSwitcher(
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : KiyoraMetrics.transition,
      child: hasLibrary
          ? KeyedSubtree(
              key: const ValueKey('saved-library'),
              child: widget.child,
            )
          : InitialLibraryScreen(
              key: ValueKey(status),
              stage: status,
              errorDescription: status == LibraryBootstrapStage.syncError
                  ? userErrorMessage(_probeError ?? b.error)
                  : null,
              onRetry:
                  !b.starting &&
                      !b.busy &&
                      !b.switchingProfile &&
                      (status == LibraryBootstrapStage.offline ||
                          status == LibraryBootstrapStage.syncError ||
                          status.isWaiting)
                  ? _retry
                  : null,
              onLogin:
                  status == LibraryBootstrapStage.connectingTelegram &&
                      !b.starting &&
                      !b.busy &&
                      !b.switchingProfile
                  ? _login
                  : null,
              onCancel: b.canCancel ? b.cancel : null,
            ),
    );
  }
}

class InitialLibraryScreen extends StatelessWidget {
  const InitialLibraryScreen({
    super.key,
    required this.stage,
    this.onRetry,
    this.onLogin,
    this.errorDescription,
    this.onCancel,
  });

  final LibraryBootstrapStage stage;
  final VoidCallback? onRetry;
  final VoidCallback? onLogin;
  final String? errorDescription;
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) {
    final waiting = stage.isWaiting;
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: Padding(
              padding: const EdgeInsets.all(KiyoraMetrics.space24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    waiting
                        ? Icons.library_music_rounded
                        : stage == LibraryBootstrapStage.offline
                        ? Icons.cloud_off_outlined
                        : Icons.info_outline,
                    color: Theme.of(context).colorScheme.primary,
                    size: 56,
                  ),
                  const SizedBox(height: KiyoraMetrics.space24),
                  Text(
                    stage.title,
                    style: Theme.of(context).textTheme.headlineSmall,
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: KiyoraMetrics.space12),
                  Text(
                    errorDescription ?? stage.description,
                    style: Theme.of(context).textTheme.bodyMedium
                        ?.copyWith(color: KiyoraColors.of(context).secondary),
                    textAlign: TextAlign.center,
                  ),
                  if (waiting) ...[
                    const SizedBox(height: KiyoraMetrics.space24),
                    const SizedBox(
                      width: 160,
                      child: LinearProgressIndicator(),
                    ),
                  ],
                  if (onRetry != null || onLogin != null) ...[
                    const SizedBox(height: KiyoraMetrics.space24),
                    FilledButton.icon(
                      onPressed: onRetry ?? onLogin,
                      icon: Icon(onRetry != null ? Icons.refresh : Icons.login),
                      label: Text(
                        onRetry != null
                            ? 'Повторить попытку'
                            : 'Войти в Telegram',
                      ),
                    ),
                  ],
                  if (onCancel != null) ...[
                    const SizedBox(height: KiyoraMetrics.space12),
                    ObsidianButton(
                      label: 'Отменить',
                      variant: ObsidianButtonVariant.subtle,
                      onPressed: onCancel,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
