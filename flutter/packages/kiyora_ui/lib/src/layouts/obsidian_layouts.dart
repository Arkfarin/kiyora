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

  // Keep long localized words intact. Multi-word labels may wrap at spaces,
  // but a narrow equal-width row must not split a word just to fit an icon.
  double _minimumWidth(BuildContext context, Widget child) {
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
    for (final word in label.split(RegExp(r'\s+'))) {
      painter.text = TextSpan(
        text: word,
        style: Theme.of(context).textTheme.titleMedium,
      );
      painter.layout();
      final required =
          painter.width +
          KiyoraMetrics.space32 +
          (hasIcon ? KiyoraMetrics.iconNormal + KiyoraMetrics.space8 : 0);
      if (required > width) width = required;
    }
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
      return IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: KiyoraMetrics.space8,
          children: [for (final child in children) Expanded(child: child)],
        ),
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
  });
  final Widget primary;
  final List<Widget> secondary;
  final List<ObsidianMenuAction> overflow;
  @override
  Widget build(BuildContext context) => Row(
    spacing: KiyoraMetrics.space8,
    children: [
      Expanded(child: ActionGroup(children: [primary, ...secondary])),
      if (overflow.isNotEmpty)
        PopupMenuButton<int>(
          tooltip: 'Дополнительные действия',
          icon: const Icon(Icons.more_horiz_rounded),
          onSelected: (i) => overflow[i].onPressed?.call(),
          itemBuilder: (_) => [
            for (var i = 0; i < overflow.length; i++)
              PopupMenuItem(
                value: i,
                enabled: overflow[i].onPressed != null,
                child: Row(
                  spacing: KiyoraMetrics.space12,
                  children: [
                    if (overflow[i].icon != null)
                      Icon(overflow[i].icon, size: KiyoraMetrics.iconNormal),
                    Expanded(child: Text(overflow[i].label)),
                  ],
                ),
              ),
          ],
        ),
    ],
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
      final small = Text(label, style: theme.textTheme.bodySmall);
      final content = SelectableText(value, style: theme.textTheme.bodyMedium);
      return Padding(
        padding: const EdgeInsets.symmetric(
          vertical: KiyoraMetrics.space8,
          horizontal: KiyoraMetrics.space12,
        ),
        child:
            c.maxWidth < 350 || MediaQuery.textScalerOf(context).scale(1) > 1.3
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: KiyoraMetrics.space4,
                children: [small, content],
              )
            : Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: KiyoraMetrics.space16,
                children: [
                  Expanded(child: small),
                  Expanded(flex: 2, child: content),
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
