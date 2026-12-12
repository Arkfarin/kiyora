import 'package:material_ui/material_ui.dart';

import '../theme/kiyora_theme.dart';
import '../theme/kiyora_motion.dart';

/// One press/hover/focus treatment for branded surfaces. Material's keyboard
/// activation and semantic click behavior are retained through InkWell.
class ObsidianPressable extends StatefulWidget {
  const ObsidianPressable({
    super.key,
    required this.child,
    this.onPressed,
    this.selected = false,
    this.background,
    this.radius = KiyoraMetrics.controlRadius,
    this.label,
    this.padding = EdgeInsets.zero,
    this.focusNode,
  });
  final Widget child;
  final VoidCallback? onPressed;
  final bool selected;
  final Color? background;
  final double radius;
  final String? label;
  final EdgeInsetsGeometry padding;
  final FocusNode? focusNode;
  @override
  State<ObsidianPressable> createState() => _ObsidianPressableState();
}

class _ObsidianPressableState extends State<ObsidianPressable> {
  bool _hover = false, _pressed = false, _focused = false;
  @override
  Widget build(BuildContext context) {
    final c = KiyoraColors.of(context);
    final motion = KiyoraMotion.of(context);
    final enabled = widget.onPressed != null;
    final active = enabled && _pressed;
    final radius = BorderRadius.circular(widget.radius);
    final isPrimary =
        widget.background == Theme.of(context).colorScheme.primary;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final background = enabled && active
        ? (isPrimary
              ? (dark
                    ? KiyoraColors.accent
                    : Theme.of(context).colorScheme.primary)
              : c.pressed)
        : enabled && _hover
        ? (isPrimary
              ? (dark
                    ? KiyoraColors.accentHover
                    : Theme.of(context).colorScheme.primary)
              : c.hover)
        : widget.selected
        ? c.card
        : widget.background ?? Colors.transparent;
    return Semantics(
      button: true,
      enabled: enabled,
      selected: widget.selected,
      label: widget.label,
      child: AnimatedScale(
        scale: active && !MediaQuery.disableAnimationsOf(context) ? .98 : 1,
        duration: motion.duration(context, KiyoraMotionRole.press),
        curve: motion.curve(KiyoraMotionRole.spring),
        child: AnimatedContainer(
          duration: motion.duration(context, KiyoraMotionRole.press),
          decoration: BoxDecoration(color: background, borderRadius: radius),
          foregroundDecoration: BoxDecoration(
            borderRadius: radius,
            border: Border.all(
              color: enabled && _focused
                  ? Theme.of(context).colorScheme.primary
                  : Colors.transparent,
              width: 2,
            ),
          ),
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(
              focusNode: widget.focusNode,
              borderRadius: radius,
              splashFactory: NoSplash.splashFactory,
              overlayColor: const WidgetStatePropertyAll(Colors.transparent),
              onTap: widget.onPressed,
              onHover: (v) => setState(() => _hover = v),
              onHighlightChanged: (v) => setState(() => _pressed = v),
              onFocusChange: (v) => setState(() => _focused = v),
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  minHeight: KiyoraMetrics.interactiveTarget,
                  minWidth: KiyoraMetrics.interactiveTarget,
                ),
                child: Padding(padding: widget.padding, child: widget.child),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

enum ObsidianButtonVariant { primary, secondary, subtle, destructive }

class ObsidianButton extends StatelessWidget {
  const ObsidianButton({
    super.key,
    required this.label,
    this.onPressed,
    this.icon,
    this.loading = false,
    this.variant = ObsidianButtonVariant.secondary,
    this.focusNode,
    this.compactLabel,
    this.semanticsLabel,
    this.compact = false,
    this.iconOnly = false,
  });
  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final bool loading;
  final ObsidianButtonVariant variant;
  final FocusNode? focusNode;

  /// A shorter visible label that an adaptive action bar can choose.
  final String? compactLabel;
  final String? semanticsLabel;
  final bool compact;
  final bool iconOnly;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final c = KiyoraColors.of(context);
    final scheme = theme.colorScheme;
    final enabled = !loading && onPressed != null;
    final foreground = switch (variant) {
      ObsidianButtonVariant.primary => scheme.onPrimary,
      ObsidianButtonVariant.destructive => scheme.error,
      _ => scheme.onSurface,
    };
    final background = switch (variant) {
      ObsidianButtonVariant.primary => scheme.primary,
      ObsidianButtonVariant.secondary => c.card,
      _ => Colors.transparent,
    };
    // Keep primary button contrast when hovered; use the same base foreground.
    final text = Text(
      label,
      textAlign: TextAlign.center,
      softWrap: false,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: theme.textTheme.titleMedium?.copyWith(
        color: enabled || loading ? foreground : c.muted,
      ),
    );
    final leading = loading
        ? SizedBox.square(
            dimension: KiyoraMetrics.iconNormal,
            child: CircularProgressIndicator(strokeWidth: 2, color: foreground),
          )
        : Icon(
            icon,
            size: KiyoraMetrics.iconNormal,
            color: enabled ? foreground : c.muted,
          );
    final hasLeading = loading || icon != null;
    final content = iconOnly && hasLeading
        ? leading
        : Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (hasLeading) ...[
                leading,
                const SizedBox(width: KiyoraMetrics.space8),
              ],
              Flexible(child: text),
            ],
          );

    // An icon-only action shares the text action's height at enlarged text
    // scales. Measuring a TextPainter does not query a child's intrinsics.
    var minimumHeight = KiyoraMetrics.interactiveTarget;
    if (iconOnly && hasLeading) {
      final painter = TextPainter(
        text: TextSpan(text: label, style: theme.textTheme.titleMedium),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
        maxLines: 1,
      )..layout();
      final lineHeight = painter.height + KiyoraMetrics.space24;
      if (lineHeight > minimumHeight) minimumHeight = lineHeight;
      painter.dispose();
    }
    return ConstrainedBox(
      constraints: BoxConstraints(minHeight: minimumHeight),
      child: ObsidianPressable(
        onPressed: enabled ? onPressed : null,
        focusNode: focusNode,
        label: loading
            ? '${semanticsLabel ?? label}, загрузка'
            : semanticsLabel ?? label,
        background: enabled || loading ? background : c.raised,
        padding: EdgeInsets.symmetric(
          horizontal: compact || iconOnly
              ? KiyoraMetrics.space8
              : KiyoraMetrics.space16,
          vertical: KiyoraMetrics.space12,
        ),
        child: ExcludeSemantics(
          child: Center(widthFactor: 1, heightFactor: 1, child: content),
        ),
      ),
    );
  }
}

/// Controls retain native text editing, keyboard and form semantics.
class ObsidianField extends StatelessWidget {
  const ObsidianField({
    super.key,
    required this.label,
    this.controller,
    this.onChanged,
    this.error,
    this.icon,
    this.enabled = true,
    this.focusNode,
    this.keyboardType,
    this.minLines,
    this.maxLines = 1,
    this.hint,
  });
  final String label;
  final TextEditingController? controller;
  final ValueChanged<String>? onChanged;
  final String? error;
  final IconData? icon;
  final bool enabled;
  final FocusNode? focusNode;
  final TextInputType? keyboardType;
  final int? minLines;
  final int? maxLines;
  final String? hint;
  @override
  Widget build(BuildContext context) => TextField(
    controller: controller,
    focusNode: focusNode,
    enabled: enabled,
    keyboardType: keyboardType,
    minLines: minLines,
    maxLines: maxLines,
    onChanged: onChanged,
    autofocus: false,
    decoration: InputDecoration(
      labelText: label,
      errorText: error,
      hintText: hint,
      prefixIcon: icon == null ? null : Icon(icon),
    ),
  );
}

class ObsidianSelect<T> extends StatelessWidget {
  const ObsidianSelect({
    super.key,
    required this.label,
    required this.value,
    required this.options,
    required this.onChanged,
    this.error,
  });
  final String label;
  final T value;
  final Map<T, String> options;
  final ValueChanged<T?>? onChanged;
  final String? error;
  @override
  Widget build(BuildContext context) => InputDecorator(
    decoration: InputDecoration(
      labelText: label,
      errorText: error,
      enabled: onChanged != null,
    ),
    child: DropdownButtonHideUnderline(
      child: DropdownButton<T>(
        isExpanded: true,
        value: value,
        onChanged: onChanged,
        isDense: true,
        borderRadius: BorderRadius.circular(KiyoraMetrics.controlRadius),
        items: options.entries
            .map(
              (e) => DropdownMenuItem<T>(
                value: e.key,
                child: Text(e.value, overflow: TextOverflow.ellipsis),
              ),
            )
            .toList(),
      ),
    ),
  );
}

class ObsidianSwitch extends StatelessWidget {
  const ObsidianSwitch({
    super.key,
    required this.value,
    required this.onChanged,
  });
  final bool value;
  final ValueChanged<bool>? onChanged;
  @override
  Widget build(BuildContext context) =>
      Switch(value: value, onChanged: onChanged);
}

class ObsidianSlider extends StatelessWidget {
  const ObsidianSlider({
    super.key,
    required this.value,
    required this.onChanged,
    this.semanticLabel,
    this.min = 0,
    this.max = 1,
    this.divisions,
  });
  final double value, min, max;
  final int? divisions;
  final String? semanticLabel;
  final ValueChanged<double>? onChanged;
  @override
  Widget build(BuildContext context) => Semantics(
    label: semanticLabel,
    child: Slider(
      value: value,
      min: min,
      max: max,
      divisions: divisions,
      onChanged: onChanged,
    ),
  );
}
