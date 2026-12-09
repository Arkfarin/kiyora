import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:kiyora_ui/kiyora_ui.dart';

import '../bridge/generated/api/vault.dart' as vault;
import '../state/backend_controller.dart';

/// The strip is a projection of native runtime status. A Flutter event-feed
/// interruption only changes the subscription state, never Telegram retries.
enum ConnectionIndicatorState {
  hidden,
  offline,
  recovering,
  restored,
  authRequired,
}

ConnectionIndicatorState connectionIndicatorState({
  required vault.Mode? mode,
  required bool feedRecovering,
  required bool hasLibrary,
}) {
  if (feedRecovering) return ConnectionIndicatorState.recovering;
  return switch (mode) {
    vault.Mode.reconnecting => ConnectionIndicatorState.recovering,
    vault.Mode.degradedReadonly => ConnectionIndicatorState.offline,
    vault.Mode.authRequired when hasLibrary =>
      ConnectionIndicatorState.authRequired,
    _ => ConnectionIndicatorState.hidden,
  };
}

/// Sits in shell layout: never covers the player, navigation or action areas.
/// Hysteresis prevents transient reconnect/sync transitions from flashing.
class ConnectionStatusStrip extends StatefulWidget {
  const ConnectionStatusStrip({super.key, required this.backend});

  final BackendController backend;

  @override
  State<ConnectionStatusStrip> createState() => _ConnectionStatusStripState();
}

class _ConnectionStatusStripState extends State<ConnectionStatusStrip> {
  static const _outageDelay = Duration(milliseconds: 850);
  static const _restoredDuration = Duration(seconds: 2);
  ConnectionIndicatorState _shown = ConnectionIndicatorState.hidden;
  Timer? _outageTimer;
  Timer? _restoredTimer;

  @override
  void initState() {
    super.initState();
    widget.backend.addListener(_observe);
    _observe();
  }

  @override
  void didUpdateWidget(covariant ConnectionStatusStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.backend == widget.backend) return;
    oldWidget.backend.removeListener(_observe);
    _outageTimer?.cancel();
    _restoredTimer?.cancel();
    _shown = ConnectionIndicatorState.hidden;
    widget.backend.addListener(_observe);
    _observe();
  }

  void _display(ConnectionIndicatorState state) {
    if (mounted && _shown != state) setState(() => _shown = state);
  }

  ConnectionIndicatorState get _target => connectionIndicatorState(
    mode: widget.backend.runtime?.mode,
    feedRecovering: widget.backend.feedRecovering,
    hasLibrary: widget.backend.hasLibrary,
  );

  void _observe() {
    if (!mounted) return;
    final next = _target;
    if (next == ConnectionIndicatorState.hidden) {
      _outageTimer?.cancel();
      _outageTimer = null;
      if (_shown == ConnectionIndicatorState.hidden ||
          _shown == ConnectionIndicatorState.restored) {
        return;
      }
      if (widget.backend.runtime?.mode == vault.Mode.onlineReady &&
          _shown != ConnectionIndicatorState.authRequired) {
        _display(ConnectionIndicatorState.restored);
        _restoredTimer?.cancel();
        _restoredTimer = Timer(_restoredDuration, () {
          if (_target == ConnectionIndicatorState.hidden) {
            _display(ConnectionIndicatorState.hidden);
          }
        });
      } else {
        _display(ConnectionIndicatorState.hidden);
      }
      return;
    }

    _restoredTimer?.cancel();
    _restoredTimer = null;
    if (_shown == next) return;
    if (_shown != ConnectionIndicatorState.hidden &&
        _shown != ConnectionIndicatorState.restored) {
      _outageTimer?.cancel();
      _outageTimer = null;
      _display(next);
      return;
    }
    if (_outageTimer != null) return;
    if (_shown == ConnectionIndicatorState.restored) {
      _display(ConnectionIndicatorState.hidden);
    }
    _outageTimer = Timer(_outageDelay, () {
      _outageTimer = null;
      if (_target != ConnectionIndicatorState.hidden) _display(_target);
    });
  }

  @override
  void dispose() {
    widget.backend.removeListener(_observe);
    _outageTimer?.cancel();
    _restoredTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = _shown;
    final colors = KiyoraColors.of(context);
    final foreground = switch (state) {
      ConnectionIndicatorState.restored => colors.success,
      ConnectionIndicatorState.authRequired ||
      ConnectionIndicatorState.offline => colors.warning,
      _ => colors.secondary,
    };
    final label = switch (state) {
      ConnectionIndicatorState.offline => 'Вы офлайн',
      ConnectionIndicatorState.recovering => 'Восстанавливаем подключение…',
      ConnectionIndicatorState.restored => 'Вы снова онлайн',
      ConnectionIndicatorState.authRequired => 'Требуется повторный вход',
      ConnectionIndicatorState.hidden => '',
    };
    final glyph = switch (state) {
      ConnectionIndicatorState.offline => Icons.cloud_off_outlined,
      ConnectionIndicatorState.recovering => Icons.sync_rounded,
      ConnectionIndicatorState.restored => Icons.cloud_done_outlined,
      ConnectionIndicatorState.authRequired => Icons.lock_outline_rounded,
      ConnectionIndicatorState.hidden => Icons.info_outline,
    };
    final reduced = MediaQuery.disableAnimationsOf(context);
    return AnimatedSize(
      duration: reduced ? Duration.zero : KiyoraMetrics.transition,
      curve: KiyoraMetrics.motionCurve,
      alignment: Alignment.bottomCenter,
      child: state == ConnectionIndicatorState.hidden
          ? const SizedBox.shrink()
          : Semantics(
              key: const ValueKey('connection-status-strip'),
              liveRegion: true,
              label: label,
              child: ColoredBox(
                color: colors.panel,
                child: Container(
                  height: KiyoraMetrics.compactControlHeight,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    border: Border(top: BorderSide(color: colors.border)),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        glyph,
                        color: foreground,
                        size: KiyoraMetrics.iconSmall,
                      ),
                      const SizedBox(width: KiyoraMetrics.space8),
                      Text(
                        label,
                        style: Theme.of(context).textTheme.labelMedium
                            ?.copyWith(color: foreground),
                      ),
                    ],
                  ),
                ),
              ),
            ),
    );
  }
}
