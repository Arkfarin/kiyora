import 'package:material_ui/material_ui.dart';
import 'package:smooth_sheets/smooth_sheets.dart';

import '../theme/kiyora_motion.dart';
import '../theme/kiyora_theme.dart';

/// The compact player's accessory panels share one modal gesture and route.
Future<T?> showKiyoraPlayerSheet<T>(
  BuildContext context, {
  required WidgetBuilder builder,
}) {
  final motion = KiyoraMotion.of(context);
  final duration = motion.duration(context, KiyoraMotionRole.panel);
  final localizations = MaterialLocalizations.of(context);
  final bottomSheet = Theme.of(context).bottomSheetTheme;
  return Navigator.of(context).push(
    ModalSheetRoute<T>(
      barrierLabel: localizations.modalBarrierDismissLabel,
      swipeDismissible: duration != Duration.zero,
      transitionDuration: duration,
      transitionCurve: motion.curve(KiyoraMotionRole.panel),
      builder: (context) => Sheet(
        dragConfiguration: duration == Duration.zero
            ? SheetDragConfiguration.disabled
            : const SheetDragConfiguration(),
        decoration: MaterialSheetDecoration(
          size: SheetSize.fit,
          shape:
              bottomSheet.shape ??
              const RoundedRectangleBorder(
                borderRadius: BorderRadius.vertical(
                  top: Radius.circular(KiyoraMetrics.sheetRadius),
                ),
              ),
          elevation: bottomSheet.modalElevation ?? bottomSheet.elevation ?? 0,
          color:
              bottomSheet.modalBackgroundColor ?? bottomSheet.backgroundColor,
          clipBehavior: Clip.antiAlias,
          animationDuration: duration,
        ),
        child: SafeArea(
          top: false,
          child: SizedBox(
            height: MediaQuery.sizeOf(context).height * .85,
            child: Column(
              children: [
                Center(
                  key: const ValueKey('kiyora-player-sheet-handle'),
                  child: Padding(
                    padding: const EdgeInsets.all(KiyoraMetrics.space12),
                    child: Container(
                      width: KiyoraMetrics.space32,
                      height: KiyoraMetrics.space4,
                      decoration: BoxDecoration(
                        color:
                            bottomSheet.dragHandleColor ??
                            Theme.of(context).colorScheme.onSurfaceVariant,
                        borderRadius: BorderRadius.circular(
                          KiyoraMetrics.smallRadius,
                        ),
                      ),
                    ),
                  ),
                ),
                Expanded(child: builder(context)),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}
