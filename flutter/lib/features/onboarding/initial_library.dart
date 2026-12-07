import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/bridge/generated/api.dart' as api;
import '../../core/state/backend_controller.dart';
import '../../core/state/library_bootstrap.dart';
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

class _InitialLibraryGateState extends State<InitialLibraryGate> {
  String? _sessionId;
  bool? _hasLocalTracks;
  Object? _probeError;
  bool _probing = false;
  bool _dirty = false;
  bool _wasSyncing = false;
  DateTime? _lastProbe;
  Timer? _probeTimer;
  int _generation = 0;

  BackendController get b => widget.backend;

  @override
  void initState() {
    super.initState();
    _sessionId = b.session?.sessionId;
    _wasSyncing = b.syncRunning.value;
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
    }
    _backendChanged();
  }

  void _backendChanged() {
    final session = b.session?.sessionId;
    if (session != _sessionId) {
      _generation++;
      _sessionId = session;
      _hasLocalTracks = null;
      _probeError = null;
      _probeTimer?.cancel();
      _probing = false;
      _scheduleProbe(force: true);
    }
    if (mounted) setState(() {});
  }

  void _libraryChanged() {
    if (_hasLocalTracks != true) _scheduleProbe();
  }

  void _syncChanged() {
    final syncing = b.syncRunning.value;
    if (_wasSyncing && !syncing && _hasLocalTracks != true) {
      _scheduleProbe(force: true);
    }
    _wasSyncing = syncing;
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
    _probing = true;
    try {
      final tracks = await api.library_(
        sessionId: session,
        query: null,
        offset: 0,
        limit: 1,
      );
      if (!mounted ||
          generation != _generation ||
          b.session?.sessionId != session) {
        return;
      }
      setState(() {
        _hasLocalTracks = tracks.isNotEmpty;
        _probeError = null;
      });
    } catch (error) {
      if (mounted &&
          generation == _generation &&
          b.session?.sessionId == session) {
        setState(() => _probeError = error);
      }
    } finally {
      _lastProbe = DateTime.now();
      if (generation == _generation) {
        _probing = false;
        if (_dirty) {
          _dirty = false;
          _scheduleProbe();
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

  void _retry() {
    _scheduleProbe(force: true);
    if (!b.busy && !b.switchingProfile) {
      unawaited(b.reconnect());
    }
  }

  @override
  void dispose() {
    _generation++;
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
      probeFailed: _probeError != null,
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
              onRetry:
                  status == LibraryBootstrapStage.offline ||
                      status == LibraryBootstrapStage.syncError
                  ? _retry
                  : null,
              onLogin: status == LibraryBootstrapStage.connectingTelegram
                  ? _login
                  : null,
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
  });

  final LibraryBootstrapStage stage;
  final VoidCallback? onRetry;
  final VoidCallback? onLogin;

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
                    stage.description,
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
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
