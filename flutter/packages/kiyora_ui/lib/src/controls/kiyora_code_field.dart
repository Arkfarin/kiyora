import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pinput/pinput.dart';

import '../theme/kiyora_motion.dart';
import '../theme/kiyora_theme.dart';

/// A fixed-length code is one editable field, even when rendered as cells.
/// Clipboard submission stays explicit: never read clipboard content on focus.
class KiyoraCodeField extends StatelessWidget {
  const KiyoraCodeField({
    super.key,
    required this.controller,
    required this.label,
    required this.length,
    required this.onSubmitted,
    this.enabled = true,
  });

  final TextEditingController controller;
  final String label;
  final int length;
  final ValueChanged<String> onSubmitted;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final shape = BorderRadius.circular(KiyoraMetrics.surfaceRadius);
    final duration = KiyoraMotion.of(context)
        .duration(context, KiyoraMotionRole.textChange);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: KiyoraMetrics.space8,
      children: [
        Text(label, style: theme.textTheme.labelLarge),
        LayoutBuilder(
          builder: (context, constraints) {
            const gap = KiyoraMetrics.space4;
            final width = math.min(
              KiyoraMetrics.interactiveTarget.toDouble(),
              (constraints.maxWidth - gap * (length - 1)) / length,
            );
            final pin = PinTheme(
              width: math.max(0.0, width),
              height: KiyoraMetrics.interactiveTarget.toDouble(),
              textStyle: theme.textTheme.titleMedium,
              decoration: BoxDecoration(
                color: KiyoraColors.of(context).raised,
                border: Border.all(color: theme.colorScheme.outlineVariant),
                borderRadius: shape,
              ),
            );
            return Semantics(
              label: label,
              child: Pinput(
                controller: controller,
                length: length,
                enabled: enabled,
                mainAxisAlignment: MainAxisAlignment.start,
                separatorBuilder: (_) => const SizedBox(width: gap),
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                defaultPinTheme: pin,
                focusedPinTheme: pin.copyDecorationWith(
                  border: Border.all(color: theme.colorScheme.primary),
                ),
                pinAnimationType: duration == Duration.zero
                    ? PinAnimationType.none
                    : PinAnimationType.fade,
                animationDuration: duration,
                isCursorAnimationEnabled: duration != Duration.zero,
                closeKeyboardWhenCompleted: false,
                enableSuggestions: false,
                textInputAction: TextInputAction.done,
                onSubmitted: onSubmitted,
              ),
            );
          },
        ),
      ],
    );
  }
}
