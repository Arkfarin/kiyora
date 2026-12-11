import 'package:material_ui/material_ui.dart';

import '../theme/kiyora_theme.dart';
import '../theme/obsidian_density.dart';
import '../controls/obsidian_controls.dart';
import '../controls/kiyora_controls.dart';

/// Equal-width actions in one row when space permits, otherwise a deliberate
/// vertical stack. No wrapping or orphaned last action.
class ActionGroup extends StatelessWidget {
  const ActionGroup({
    super.key,
    required this.children,
    this.minActionWidth = 132,
  });
  final List<Widget> children;
  final double minActionWidth;

  // Keep each label on one line in equal-width rows. If that is impossible,
  // stack the actions or let AdaptiveActionBar move secondaries into its menu.
  double _minimumWidth(BuildContext context, Widget child) {
    // Callers may add a tooltip around a button without changing how much
    // room its label needs in the equal-width row.
    if (child is Tooltip && child.child != null) {
      return _minimumWidth(context, child.child!);
    }
    if (child is ObsidianButton &&
        child.iconOnly &&
        (child.icon != null || child.loading)) {
      return KiyoraMetrics.interactiveTarget;
    }
    final (label, hasIcon) = switch (child) {
      ObsidianButton button => (
        button.label,
        button.icon != null || button.loading,
      ),
      KiyoraPrimaryButton button => (button.label, button.icon != null),
      KiyoraSecondaryButton button => (button.label, false),
      _ => ('', false),
    };
    final scaler = MediaQuery.textScalerOf(context);
    var width = minActionWidth * scaler.scale(1).clamp(1.0, 2.0);
    if (label.isEmpty) return width;
    final painter = TextPainter(
      textDirection: Directionality.of(context),
      textScaler: scaler,
      maxLines: 1,
    );
    painter.text = TextSpan(
      text: label,
      style: Theme.of(context).textTheme.titleMedium,
    );
    painter.layout();
    final required =
        painter.width +
        (child is ObsidianButton && child.compact
            ? KiyoraMetrics.space16
            : KiyoraMetrics.space32) +
        (hasIcon ? KiyoraMetrics.iconNormal + KiyoraMetrics.space8 : 0);
    if (required > width) width = required;
    painter.dispose();
    return width;
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, c) {
      if (children.isEmpty) return const SizedBox.shrink();
      final actionWidth = children
          .map((child) => _minimumWidth(context, child))
          .reduce((a, b) => a > b ? a : b);
      final requiredWidth =
          (actionWidth * children.length) +
          KiyoraMetrics.space8 * (children.length - 1);
      if (!c.hasBoundedWidth || c.maxWidth < requiredWidth) {
        return Column(
          crossAxisAlignment: c.hasBoundedWidth
              ? CrossAxisAlignment.stretch
              : CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          spacing: KiyoraMetrics.space8,
          children: children,
        );
      }
      // A single table row gives actions equal widths and top alignment while
      // measuring each child once. IntrinsicHeight would query intrinsic sizes
      // of LayoutBuilder-based controls, which Flutter does not support.
      return Table(
        defaultVerticalAlignment: TableCellVerticalAlignment.top,
        columnWidths: {
          for (var i = 0; i < children.length * 2 - 1; i++)
            i: i.isEven
                ? const FlexColumnWidth()
                : const FixedColumnWidth(KiyoraMetrics.space8),
        },
        children: [
          TableRow(
            children: [
              for (var i = 0; i < children.length; i++) ...[
                children[i],
                if (i != children.length - 1)
                  const SizedBox(width: KiyoraMetrics.space8),
              ],
            ],
          ),
        ],
      );
    },
  );
}

class SegmentedActionGroup<T> extends StatelessWidget {
  const SegmentedActionGroup({
    super.key,
    required this.options,
    required this.selected,
    required this.onChanged,
  });
  final Map<T, String> options;
  final T selected;
  final ValueChanged<T>? onChanged;
  @override
  Widget build(BuildContext context) {
    final colors = KiyoraColors.of(context);
    final theme = Theme.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.raised,
        borderRadius: BorderRadius.circular(KiyoraMetrics.controlRadius),
      ),
      child: Padding(
        padding: const EdgeInsets.all(KiyoraMetrics.space4),
        child: ActionGroup(
          minActionWidth: 84,
          children: [
            for (final e in options.entries)
              ObsidianPressable(
                onPressed: onChanged == null ? null : () => onChanged!(e.key),
                selected: e.key == selected,
                padding: const EdgeInsets.all(KiyoraMetrics.space8),
                child: Center(
                  child: Text(
                    e.value,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: e.key == selected
                          ? theme.colorScheme.primary
                          : colors.secondary,
                      fontWeight: e.key == selected
                          ? FontWeight.w700
                          : FontWeight.w500,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class ObsidianMenuAction {
  const ObsidianMenuAction({
    required this.label,
    required this.onPressed,
    this.icon,
  });
  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
}

/// Frequent actions stay visible, rare actions live under a single menu.
class AdaptiveActionBar extends StatelessWidget {
  const AdaptiveActionBar({
    super.key,
    required this.primary,
    this.secondary = const [],
    this.overflow = const [],
    this.keepSecondaryInlineWhenCompact = false,
  });
  final Widget primary;
  final List<Widget> secondary;
  final List<ObsidianMenuAction> overflow;

  /// Critical secondary controls may retain a short visible label on phones.
  final bool keepSecondaryInlineWhenCompact;

  ObsidianMenuAction? _toMenuAction(Widget child) => switch (child) {
    ObsidianButton button => ObsidianMenuAction(
      label: button.label,
      icon: button.icon,
      onPressed: button.loading ? null : button.onPressed,
    ),
    KiyoraPrimaryButton button => ObsidianMenuAction(
      label: button.label,
      icon: button.icon,
      onPressed: button.onPressed,
    ),
    KiyoraSecondaryButton button => ObsidianMenuAction(
      label: button.label,
      onPressed: button.onPressed,
    ),
    Tooltip tooltip when tooltip.child != null => _toMenuAction(tooltip.child!),
    _ => null,
  };

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final sizing = ActionGroup(children: const []);
      var visibleCount = secondary.length;

      // Prefer to keep early secondary actions visible. Move the remaining
      // button actions into the menu as soon as the whole row stops fitting.
      for (var count = secondary.length; count >= 0; count--) {
        final hidden = secondary.skip(count);
        if (hidden.any((child) => _toMenuAction(child) == null)) continue;
        final visible = [primary, ...secondary.take(count)];
        var actionWidth = 0.0;
        for (final child in visible) {
          final required = sizing._minimumWidth(context, child);
          if (required > actionWidth) actionWidth = required;
        }
        final hasMenu = overflow.isNotEmpty || count != secondary.length;
        final requiredWidth =
            actionWidth * visible.length +
            KiyoraMetrics.space8 * (visible.length - 1) +
            (hasMenu
                ? KiyoraMetrics.space8 + KiyoraMetrics.interactiveTarget
                : 0);
        if (!constraints.hasBoundedWidth ||
            constraints.maxWidth >= requiredWidth) {
          visibleCount = count;
          break;
        }
        if (count == 0) visibleCount = 0;
      }

      var visible = <Widget>[primary, ...secondary.take(visibleCount)];
      var actionMinWidth = 132.0;
      var useCompactRow = false;
      if (keepSecondaryInlineWhenCompact &&
          visibleCount < secondary.length &&
          primary is ObsidianButton &&
          (primary as ObsidianButton).icon != null &&
          secondary.every(
            (action) => action is ObsidianButton && action.compactLabel != null,
          )) {
        final main = primary as ObsidianButton;
        final compactActions = <Widget>[
          Tooltip(
            message: main.label,
            child: ObsidianButton(
              key: main.key,
              label: main.label,
              semanticsLabel: main.semanticsLabel,
              icon: main.icon,
              onPressed: main.onPressed,
              loading: main.loading,
              variant: main.variant,
              focusNode: main.focusNode,
              compact: true,
              iconOnly: true,
            ),
          ),
          for (final action in secondary.cast<ObsidianButton>())
            Tooltip(
              message: action.label,
              child: ObsidianButton(
                key: action.key,
                label: action.compactLabel!,
                semanticsLabel: action.semanticsLabel ?? action.label,
                onPressed: action.onPressed,
                loading: action.loading,
                variant: action.variant,
                focusNode: action.focusNode,
                compact: true,
              ),
            ),
        ];
        final compactSizing = ActionGroup(
          children: const [],
          minActionWidth: 96,
        );
        var compactSecondaryWidth = 0.0;
        for (final child in compactActions.skip(1)) {
          final required = compactSizing._minimumWidth(context, child);
          if (required > compactSecondaryWidth) {
            compactSecondaryWidth = required;
          }
        }
        final compactRequired =
            KiyoraMetrics.interactiveTarget +
            compactSecondaryWidth * (compactActions.length - 1) +
            KiyoraMetrics.space8 * (compactActions.length - 1) +
            (overflow.isNotEmpty
                ? KiyoraMetrics.space8 + KiyoraMetrics.interactiveTarget
                : 0);
        if (!constraints.hasBoundedWidth ||
            constraints.maxWidth >= compactRequired) {
          visible = compactActions;
          visibleCount = secondary.length;
          actionMinWidth = 96;
          useCompactRow = true;
        }
      }

      final actions = useCompactRow
          ? Row(
              spacing: KiyoraMetrics.space8,
              children: [
                SizedBox(
                  width: KiyoraMetrics.interactiveTarget,
                  child: visible.first,
                ),
                for (final child in visible.skip(1)) Expanded(child: child),
              ],
            )
          : ActionGroup(minActionWidth: actionMinWidth, children: visible);
      final menuActions = [
        ...secondary
            .skip(visibleCount)
            .map(_toMenuAction)
            .whereType<ObsidianMenuAction>(),
        ...overflow,
      ];
      if (menuActions.isEmpty) return actions;

      final menu = SizedBox(
        width: KiyoraMetrics.interactiveTarget,
        height: KiyoraMetrics.interactiveTarget,
        child: PopupMenuButton<int>(
          tooltip: 'Дополнительные действия',
          icon: const Icon(Icons.more_horiz_rounded),
          onSelected: (i) => menuActions[i].onPressed?.call(),
          itemBuilder: (_) => [
            for (var i = 0; i < menuActions.length; i++)
              PopupMenuItem<int>(
                value: i,
                enabled: menuActions[i].onPressed != null,
                child: Row(
                  spacing: KiyoraMetrics.space12,
                  children: [
                    if (menuActions[i].icon != null)
                      Icon(menuActions[i].icon, size: KiyoraMetrics.iconNormal),
                    Expanded(child: Text(menuActions[i].label)),
                  ],
                ),
              ),
          ],
        ),
      );
      final primaryWidth = ActionGroup(
        children: const [],
        minActionWidth: actionMinWidth,
      )._minimumWidth(context, visible.first);
      if (constraints.hasBoundedWidth &&
          constraints.maxWidth <
              primaryWidth +
                  KiyoraMetrics.space8 +
                  KiyoraMetrics.interactiveTarget) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          spacing: KiyoraMetrics.space8,
          children: [
            actions,
            Align(alignment: AlignmentDirectional.centerEnd, child: menu),
          ],
        );
      }
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: KiyoraMetrics.space8,
        children: [
          Expanded(child: actions),
          menu,
        ],
      );
    },
  );
}

class SettingsGroup extends StatelessWidget {
  const SettingsGroup({
    super.key,
    required this.title,
    required this.children,
    this.description,
  });
  final String title;
  final String? description;
  final List<Widget> children;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsetsDirectional.only(
            start: KiyoraMetrics.space12,
            end: KiyoraMetrics.space12,
            bottom: KiyoraMetrics.space8,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: theme.textTheme.titleMedium?.copyWith(
                  color: theme.colorScheme.primary,
                ),
              ),
              if (description != null)
                Text(description!, style: theme.textTheme.bodySmall),
            ],
          ),
        ),
        Material(
          color: KiyoraColors.of(context).panel,
          borderRadius: BorderRadius.circular(KiyoraMetrics.surfaceRadius),
          clipBehavior: Clip.antiAlias,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < children.length; i++) ...[
                if (i != 0)
                  const Divider(
                    height: 1,
                    indent: KiyoraMetrics.space16,
                    endIndent: KiyoraMetrics.space16,
                  ),
                children[i],
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class SettingsTile extends StatelessWidget {
  const SettingsTile({
    super.key,
    required this.title,
    required this.icon,
    this.description,
    this.value,
    this.onTap,
    this.trailing,
    this.selected = false,
  });
  final String title;
  final IconData icon;
  final String? description, value;
  final VoidCallback? onTap;
  final Widget? trailing;
  final bool selected;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = KiyoraColors.of(context);
    final density = ObsidianDensity.of(context);
    final body = ConstrainedBox(
      constraints: BoxConstraints(minHeight: density.rowHeight),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: KiyoraMetrics.space12,
          vertical: KiyoraMetrics.space8,
        ),
        child: Row(
          spacing: KiyoraMetrics.space12,
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: colors.raised,
                borderRadius: BorderRadius.circular(
                  KiyoraMetrics.controlRadius,
                ),
              ),
              child: Icon(
                icon,
                color: selected ? theme.colorScheme.primary : colors.secondary,
                size: KiyoraMetrics.iconLarge,
              ),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                spacing: KiyoraMetrics.space4,
                children: [
                  Text(title, style: theme.textTheme.titleMedium),
                  if (description != null)
                    Text(description!, style: theme.textTheme.bodySmall),
                  if (value != null)
                    Text(
                      value!,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.primary,
                      ),
                    ),
                ],
              ),
            ),
            if (trailing != null)
              trailing!
            else if (onTap != null)
              Icon(Icons.chevron_right_rounded, color: colors.muted),
          ],
        ),
      ),
    );
    if (onTap == null) return body;
    return ObsidianPressable(
      onPressed: onTap,
      selected: selected,
      radius: KiyoraMetrics.smallRadius,
      child: body,
    );
  }
}

class SettingsSelectTile<T> extends StatelessWidget {
  const SettingsSelectTile({
    super.key,
    required this.title,
    required this.icon,
    required this.value,
    required this.options,
    required this.onChanged,
    this.description,
  });
  final String title;
  final IconData icon;
  final String? description;
  final T value;
  final Map<T, String> options;
  final ValueChanged<T>? onChanged;
  @override
  Widget build(BuildContext context) => SettingsTile(
    title: title,
    icon: icon,
    description: description,
    value: options[value],
    onTap: onChanged == null
        ? null
        : () async {
            final picked = await showModalBottomSheet<T>(
              context: context,
              showDragHandle: true,
              builder: (context) => SafeArea(
                child: ListView(
                  shrinkWrap: true,
                  padding: const EdgeInsets.all(KiyoraMetrics.space16),
                  children: [
                    Text(title, style: Theme.of(context).textTheme.titleLarge),
                    const SizedBox(height: KiyoraMetrics.space12),
                    for (final e in options.entries)
                      SettingsTile(
                        title: e.value,
                        icon: e.key == value
                            ? Icons.radio_button_checked
                            : Icons.radio_button_unchecked,
                        selected: e.key == value,
                        onTap: () => Navigator.pop(context, e.key),
                      ),
                  ],
                ),
              ),
            );
            if (picked != null && context.mounted) onChanged!(picked);
          },
  );
}

class SettingsSwitchTile extends StatelessWidget {
  const SettingsSwitchTile({
    super.key,
    required this.title,
    required this.icon,
    required this.value,
    required this.onChanged,
    this.description,
  });
  final String title;
  final IconData icon;
  final bool value;
  final ValueChanged<bool>? onChanged;
  final String? description;
  @override
  Widget build(BuildContext context) {
    final toggle = onChanged == null ? null : () => onChanged!(!value);
    // One accessible switch and one focus/gesture target for the entire row.
    // The native switch is only the visual indicator; letting it handle taps
    // as well would give the row two independent activation targets.
    return Semantics(
      label: title,
      hint: description,
      toggled: value,
      enabled: toggle != null,
      onTap: toggle,
      excludeSemantics: true,
      child: SettingsTile(
        title: title,
        icon: icon,
        description: description,
        onTap: toggle,
        trailing: ExcludeFocus(
          child: IgnorePointer(
            child: ObsidianSwitch(value: value, onChanged: onChanged),
          ),
        ),
      ),
    );
  }
}

class MediaSection extends StatelessWidget {
  const MediaSection({
    super.key,
    required this.title,
    required this.child,
    this.action,
    this.onAction,
  });
  final String title;
  final Widget child;
  final String? action;
  final VoidCallback? onAction;
  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    spacing: KiyoraMetrics.space12,
    children: [
      KiyoraSectionHeader(title: title, action: action, onAction: onAction),
      child,
    ],
  );
}

/// Shared metadata layout for the gallery, the desktop details panel and the
/// Android details sheet. Sections share one spacing rhythm across surfaces.
class InfoTable extends StatelessWidget {
  const InfoTable({
    super.key,
    required this.sections,
    this.spacing = KiyoraMetrics.space20,
  });

  final List<Widget> sections;
  final double spacing;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    spacing: spacing,
    children: sections,
  );
}

class InfoSection extends StatelessWidget {
  const InfoSection({super.key, required this.title, required this.children});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) =>
      SettingsGroup(title: title, children: children);
}

class InfoRow extends StatelessWidget {
  const InfoRow({super.key, required this.label, required this.value});
  final String label, value;
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, c) {
      final theme = Theme.of(context);
      final small = Text(
        label,
        style: theme.textTheme.bodySmall,
        textAlign: TextAlign.start,
      );
      final content = SelectableText(
        value,
        style: theme.textTheme.bodyMedium,
        textAlign: TextAlign.start,
      );
      final scaler = MediaQuery.textScalerOf(context);
      final labelSize = theme.textTheme.bodySmall?.fontSize ?? 12;
      final valueSize = theme.textTheme.bodyMedium?.fontSize ?? 14;
      // Preserve the same columns on phones and desktop panels. Reflow only
      // when the actual scaled text would have too little room to wrap.
      final available = c.maxWidth - 3 * KiyoraMetrics.space12;
      final stack =
          !c.hasBoundedWidth ||
          available * .44 < 85 * scaler.scale(labelSize) / labelSize ||
          available * .56 < 110 * scaler.scale(valueSize) / valueSize;
      return Padding(
        padding: const EdgeInsets.symmetric(
          vertical: KiyoraMetrics.space8,
          horizontal: KiyoraMetrics.space12,
        ),
        child: stack
            ? Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: c.hasBoundedWidth
                    ? CrossAxisAlignment.stretch
                    : CrossAxisAlignment.start,
                spacing: KiyoraMetrics.space4,
                children: [small, content],
              )
            : Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: KiyoraMetrics.space12,
                children: [
                  Expanded(flex: 44, child: small),
                  Expanded(flex: 56, child: content),
                ],
              ),
      );
    },
  );
}

class InfoGroup extends StatelessWidget {
  /// Compatibility wrapper for older details screens.
  const InfoGroup({super.key, required this.title, required this.children});
  final String title;
  final List<Widget> children;
  @override
  Widget build(BuildContext context) =>
      InfoSection(title: title, children: children);
}

/// Technical metadata is supplied by the host's real local projection. The
/// component intentionally does not guess bitrate, sample rate or file size.
class TechnicalDetailsTable extends StatelessWidget {
  const TechnicalDetailsTable({
    super.key,
    required this.fields,
    this.title = 'Аудиофайл',
  });

  final String title;
  final List<(String, String)> fields;

  @override
  Widget build(BuildContext context) => InfoSection(
    title: title,
    children: [
      for (final (label, value) in fields)
        if (value.trim().isNotEmpty) InfoRow(label: label, value: value),
    ],
  );
}

/// Intrinsic-height grid with consistent column widths; intended for bounded
/// dashboard collections. Large libraries should use a sliver grid instead.
class ResponsiveGrid extends StatelessWidget {
  const ResponsiveGrid({
    super.key,
    required this.children,
    this.minItemWidth = 148,
    this.maxColumns = 6,
  });
  final List<Widget> children;
  final double minItemWidth;
  final int maxColumns;
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, c) {
      final columns =
          ((c.maxWidth + KiyoraMetrics.space12) /
                  (minItemWidth + KiyoraMetrics.space12))
              .floor()
              .clamp(1, maxColumns);
      return Column(
        spacing: KiyoraMetrics.space12,
        children: [
          for (var i = 0; i < children.length; i += columns)
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: KiyoraMetrics.space12,
              children: [
                for (var j = 0; j < columns; j++)
                  Expanded(
                    child: i + j < children.length
                        ? children[i + j]
                        : const SizedBox.shrink(),
                  ),
              ],
            ),
        ],
      );
    },
  );
}

class AdaptiveToolbar extends StatelessWidget {
  const AdaptiveToolbar({
    super.key,
    required this.title,
    this.subtitle,
    this.actions = const [],
  });
  final String title;
  final String? subtitle;
  final List<Widget> actions;
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, c) {
      final heading = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        spacing: KiyoraMetrics.space4,
        children: [
          Text(title, style: Theme.of(context).textTheme.headlineMedium),
          if (subtitle != null)
            Text(subtitle!, style: Theme.of(context).textTheme.bodySmall),
        ],
      );
      if (actions.isEmpty) return heading;
      if (c.maxWidth < 600)
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: KiyoraMetrics.space12,
          children: [
            heading,
            ActionGroup(children: actions),
          ],
        );
      return Row(
        spacing: KiyoraMetrics.space16,
        children: [
          Expanded(child: heading),
          Flexible(child: ActionGroup(children: actions)),
        ],
      );
    },
  );
}
