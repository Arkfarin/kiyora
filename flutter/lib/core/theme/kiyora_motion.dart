import 'package:material_ui/material_ui.dart';

/// A single semantic vocabulary for navigation, controls and player motion.
/// MediaQuery.reduceMotion takes priority over the user's intensity selection.
enum KiyoraMotionIntensity { minimal, standard, expressive }

extension KiyoraMotionIntensityLabel on KiyoraMotionIntensity {
  String get label => switch (this) {
    KiyoraMotionIntensity.minimal => 'Минимальная',
    KiyoraMotionIntensity.standard => 'Стандартная',
    KiyoraMotionIntensity.expressive => 'Выразительная',
  };
}

enum KiyoraMotionRole {
  press,
  iconMorph,
  textChange,
  artworkChange,
  fadeThrough,
  sharedAxis,
  containerTransform,
  panel,
  dialog,
  spring,
}

@immutable
class KiyoraMotion extends ThemeExtension<KiyoraMotion> {
  const KiyoraMotion(this.intensity);

  final KiyoraMotionIntensity intensity;

  static KiyoraMotion of(BuildContext context) =>
      Theme.of(context).extension<KiyoraMotion>() ??
      const KiyoraMotion(KiyoraMotionIntensity.standard);

  static const _base = <KiyoraMotionRole, int>{
    KiyoraMotionRole.press: 90,
    KiyoraMotionRole.iconMorph: 180,
    KiyoraMotionRole.textChange: 180,
    KiyoraMotionRole.artworkChange: 240,
    KiyoraMotionRole.fadeThrough: 220,
    KiyoraMotionRole.sharedAxis: 260,
    KiyoraMotionRole.containerTransform: 300,
    KiyoraMotionRole.panel: 240,
    KiyoraMotionRole.dialog: 180,
    KiyoraMotionRole.spring: 260,
  };

  Duration duration(BuildContext context, KiyoraMotionRole role) {
    if (MediaQuery.disableAnimationsOf(context)) return Duration.zero;
    final base = _base[role]!;
    return Duration(
      milliseconds: switch (intensity) {
        KiyoraMotionIntensity.minimal =>
          role == KiyoraMotionRole.press ? 50 : 0,
        KiyoraMotionIntensity.standard => base,
        KiyoraMotionIntensity.expressive => (base * 1.35).round(),
      },
    );
  }

  Curve curve(KiyoraMotionRole role) => switch (role) {
    KiyoraMotionRole.spring => Curves.easeOutBack,
    KiyoraMotionRole.fadeThrough => Curves.easeInOutCubicEmphasized,
    _ => Curves.easeOutCubic,
  };

  bool get continuousMotionEnabled =>
      intensity != KiyoraMotionIntensity.minimal;

  @override
  KiyoraMotion copyWith({KiyoraMotionIntensity? intensity}) =>
      KiyoraMotion(intensity ?? this.intensity);

  @override
  KiyoraMotion lerp(KiyoraMotion? other, double t) =>
      t < 0.5 || other == null ? this : other;
}

/// Transitions sibling pages through independent fade-out and fade-in stages.
/// The framework can interrupt/reverse the transition when navigating quickly.
class KiyoraFadeThrough extends StatelessWidget {
  const KiyoraFadeThrough({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final motion = KiyoraMotion.of(context);
    return AnimatedSwitcher(
      duration: motion.duration(context, KiyoraMotionRole.fadeThrough),
      switchInCurve: motion.curve(KiyoraMotionRole.fadeThrough),
      switchOutCurve: Curves.easeInCubic,
      transitionBuilder: (child, animation) {
        final position = Tween<Offset>(
          begin: const Offset(0, 0.02),
          end: Offset.zero,
        ).animate(animation);
        return FadeTransition(
          opacity: animation,
          child: SlideTransition(position: position, child: child),
        );
      },
      child: child,
    );
  }
}

/// For detail destinations along the same navigation axis; keeps the visual
/// relationship without introducing an additional animation controller.
class KiyoraSharedAxis extends StatelessWidget {
  const KiyoraSharedAxis({
    super.key,
    required this.child,
    this.reverse = false,
  });

  final Widget child;
  final bool reverse;

  @override
  Widget build(BuildContext context) {
    final motion = KiyoraMotion.of(context);
    return AnimatedSwitcher(
      duration: motion.duration(context, KiyoraMotionRole.sharedAxis),
      transitionBuilder: (content, animation) => FadeTransition(
        opacity: animation,
        child: SlideTransition(
          position:
              Tween<Offset>(
                begin: Offset(reverse ? -0.04 : 0.04, 0),
                end: Offset.zero,
              ).animate(
                CurvedAnimation(
                  parent: animation,
                  curve: motion.curve(KiyoraMotionRole.sharedAxis),
                ),
              ),
          child: content,
        ),
      ),
      child: child,
    );
  }
}
