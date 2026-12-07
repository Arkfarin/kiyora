import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../theme/kiyora_motion.dart';

/// Lightweight queue marker. Ticks only when the row is visible and playback
/// is active, with Reduce Motion/static preferences honored automatically.
class KiyoraEqualizerIndicator extends StatefulWidget {
  const KiyoraEqualizerIndicator({
    super.key,
    required this.active,
    this.size = 18,
  });

  final bool active;
  final double size;

  @override
  State<KiyoraEqualizerIndicator> createState() =>
      _KiyoraEqualizerIndicatorState();
}

class _KiyoraEqualizerIndicatorState extends State<KiyoraEqualizerIndicator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 920),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(covariant KiyoraEqualizerIndicator oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  void _sync() {
    if (widget.active &&
        !MediaQuery.disableAnimationsOf(context) &&
        KiyoraMotion.of(context).continuousMotionEnabled &&
        TickerMode.valuesOf(context).enabled) {
      if (!_controller.isAnimating) _controller.repeat();
    } else {
      _controller.stop();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Semantics(
    label: widget.active ? 'Сейчас играет' : 'Воспроизведение приостановлено',
    child: AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        final progress = _controller.isAnimating ? _controller.value : 0;
        final heights = [
          for (var i = 0; i < 3; i++)
            widget.size *
                (0.3 +
                    0.7 *
                        (0.5 +
                            0.5 * math.sin(progress * 2 * math.pi + i * 2.13))),
        ];
        return SizedBox.square(
          dimension: widget.size,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              for (final height in heights)
                Container(
                  width: widget.size * 0.15,
                  height: height,
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.primary,
                    borderRadius: BorderRadius.circular(widget.size * 0.075),
                  ),
                ),
            ],
          ),
        );
      },
    ),
  );
}
