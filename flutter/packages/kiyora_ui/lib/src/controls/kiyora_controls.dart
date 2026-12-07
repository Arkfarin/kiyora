import 'package:material_ui/material_ui.dart';

import '../theme/kiyora_theme.dart';
import 'obsidian_controls.dart';

/// Shared Obsidian controls. Flutter Material provides semantics and
/// keyboard handling; colour, size and interaction belong to Kiyora.
class KiyoraIconButton extends StatelessWidget {
  const KiyoraIconButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.selected = false,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  final bool selected;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: tooltip,
    onPressed: onPressed,
    icon: Icon(icon, size: KiyoraMetrics.iconLarge),
    color: selected ? Theme.of(context).colorScheme.primary : null,
    constraints: const BoxConstraints(
      minWidth: KiyoraMetrics.interactiveTarget,
      minHeight: KiyoraMetrics.interactiveTarget,
    ),
  );
}

class KiyoraPrimaryButton extends StatelessWidget {
  const KiyoraPrimaryButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
  });

  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;

  @override
  Widget build(BuildContext context) => ObsidianButton(
    label: label,
    icon: icon,
    onPressed: onPressed,
    variant: ObsidianButtonVariant.primary,
  );
}

class KiyoraSecondaryButton extends StatelessWidget {
  const KiyoraSecondaryButton({
    super.key,
    required this.label,
    required this.onPressed,
  });

  final String label;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) =>
      ObsidianButton(label: label, onPressed: onPressed);
}

class KiyoraFilterChip extends StatelessWidget {
  const KiyoraFilterChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = KiyoraColors.of(context);
    final theme = Theme.of(context);
    return ObsidianPressable(
      onPressed: onTap,
      selected: selected,
      background: colors.raised,
      padding: const EdgeInsets.symmetric(
        horizontal: KiyoraMetrics.space12,
        vertical: KiyoraMetrics.space8,
      ),
      child: Center(
        widthFactor: 1,
        heightFactor: 1,
        child: Text(
          label,
          style: theme.textTheme.bodyMedium?.copyWith(
            fontWeight: FontWeight.w600,
            color: selected
                ? (theme.brightness == Brightness.dark
                      ? KiyoraColors.accentHover
                      : theme.colorScheme.primary)
                : theme.colorScheme.onSurface,
          ),
        ),
      ),
    );
  }
}

class KiyoraSearchField extends StatelessWidget {
  const KiyoraSearchField({
    super.key,
    required this.controller,
    required this.hint,
    required this.onChanged,
    this.focusNode,
    this.onSubmitted,
    this.suffixIcon,
  });

  final TextEditingController controller;
  final FocusNode? focusNode;
  final String hint;
  final ValueChanged<String> onChanged;
  final ValueChanged<String>? onSubmitted;
  final Widget? suffixIcon;

  @override
  Widget build(BuildContext context) => ConstrainedBox(
    constraints: const BoxConstraints(minHeight: KiyoraMetrics.inputHeight),
    child: TextField(
      controller: controller,
      focusNode: focusNode,
      autofocus: false,
      textInputAction: TextInputAction.search,
      onChanged: onChanged,
      onSubmitted: onSubmitted,
      decoration: InputDecoration(
        isDense: true,
        hintText: hint,
        prefixIcon: const Icon(Icons.search, size: KiyoraMetrics.iconNormal),
        suffixIcon: suffixIcon,
      ),
    ),
  );
}

class KiyoraSectionHeader extends StatelessWidget {
  const KiyoraSectionHeader({
    super.key,
    required this.title,
    this.action,
    this.onAction,
  });

  final String title;
  final String? action;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(
        child: Text(
          title,
          style: Theme.of(context).textTheme.titleLarge
              ?.copyWith(fontWeight: FontWeight.w800),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
      ),
      if (action != null && onAction != null)
        TextButton(onPressed: onAction, child: Text(action!)),
    ],
  );
}

class KiyoraTrackRow extends StatelessWidget {
  const KiyoraTrackRow({
    super.key,
    required this.title,
    required this.artist,
    this.artwork,
    this.trailing,
    this.onTap,
    this.selected = false,
    this.titleLines = 2,
    this.artistLines = 2,
  });

  final String title;
  final String artist;
  final Widget? artwork;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool selected;
  final int titleLines, artistLines;

  @override
  Widget build(BuildContext context) {
    final colors = KiyoraColors.of(context);
    final theme = Theme.of(context);
    final row = ConstrainedBox(
      constraints: const BoxConstraints(
        minHeight: KiyoraMetrics.trackRowHeight,
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          vertical: KiyoraMetrics.space4,
          horizontal: KiyoraMetrics.space8,
        ),
        child: Row(
          children: [
            if (artwork != null) ...[
              SizedBox.square(
                dimension: KiyoraMetrics.artworkRow,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(
                    KiyoraMetrics.smallRadius,
                  ),
                  child: artwork,
                ),
              ),
              const SizedBox(width: KiyoraMetrics.space12),
            ],
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: titleLines,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium,
                  ),
                  Text(
                    artist,
                    style: theme.textTheme.bodySmall,
                    maxLines: artistLines,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            if (trailing != null) trailing!,
          ],
        ),
      ),
    );
    if (onTap == null)
      return DecoratedBox(
        decoration: BoxDecoration(
          color: selected ? colors.card : Colors.transparent,
          borderRadius: BorderRadius.circular(KiyoraMetrics.controlRadius),
        ),
        child: row,
      );
    return ObsidianPressable(onPressed: onTap, selected: selected, child: row);
  }
}

class KiyoraPlaylistRow extends StatelessWidget {
  const KiyoraPlaylistRow({
    super.key,
    required this.title,
    this.subtitle,
    this.artwork,
    this.onTap,
  });

  final String title;
  final String? subtitle;
  final Widget? artwork;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => ConstrainedBox(
    constraints: const BoxConstraints(
      minHeight: KiyoraMetrics.playlistRowHeight,
    ),
    child: KiyoraTrackRow(
      title: title,
      artist: subtitle ?? 'Плейлист',
      artwork: artwork,
      onTap: onTap,
    ),
  );
}

class KiyoraMediaCard extends StatelessWidget {
  const KiyoraMediaCard({
    super.key,
    required this.artwork,
    required this.title,
    required this.subtitle,
    this.onTap,
    this.width = 160,
  });

  final Widget artwork;
  final String title;
  final String subtitle;
  final VoidCallback? onTap;
  final double width;

  @override
  Widget build(BuildContext context) {
    final content = Padding(
      padding: const EdgeInsets.all(KiyoraMetrics.space8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(KiyoraMetrics.controlRadius),
            child: AspectRatio(aspectRatio: 1, child: artwork),
          ),
          const SizedBox(height: KiyoraMetrics.space8),
          Text(
            title,
            style: Theme.of(context).textTheme.titleMedium,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          Text(
            subtitle,
            style: Theme.of(context).textTheme.bodySmall,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
    );
    return SizedBox(
      width: width,
      child: onTap == null
          ? content
          : ObsidianPressable(
              onPressed: onTap,
              radius: KiyoraMetrics.surfaceRadius,
              child: content,
            ),
    );
  }
}

class KiyoraEmptyState extends StatelessWidget {
  const KiyoraEmptyState({
    super.key,
    required this.title,
    required this.message,
    this.action,
  });

  final String title;
  final String message;
  final Widget? action;

  @override
  Widget build(BuildContext context) => Center(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 360),
      child: Padding(
        padding: const EdgeInsets.all(KiyoraMetrics.space24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              title,
              style: Theme.of(context).textTheme.titleLarge,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: KiyoraMetrics.space8),
            Text(message, textAlign: TextAlign.center),
            if (action != null) ...[
              const SizedBox(height: KiyoraMetrics.space20),
              action!,
            ],
          ],
        ),
      ),
    ),
  );
}

class KiyoraSkeleton extends StatelessWidget {
  const KiyoraSkeleton({super.key, this.height = 56, this.width});

  final double height;
  final double? width;

  @override
  Widget build(BuildContext context) => Container(
    height: height,
    width: width,
    decoration: BoxDecoration(
      color: KiyoraColors.of(context).card,
      borderRadius: BorderRadius.circular(KiyoraMetrics.surfaceRadius),
    ),
  );
}

class KiyoraSidebar extends StatelessWidget {
  const KiyoraSidebar({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Material(
    color: KiyoraColors.of(context).panel,
    borderRadius: BorderRadius.circular(KiyoraMetrics.surfaceRadius),
    clipBehavior: Clip.antiAlias,
    child: child,
  );
}

class KiyoraResizeHandle extends StatelessWidget {
  const KiyoraResizeHandle({
    super.key,
    required this.onDrag,
    this.onStart,
    this.onEnd,
  });

  final ValueChanged<double> onDrag;
  final VoidCallback? onStart;
  final VoidCallback? onEnd;

  @override
  Widget build(BuildContext context) => MouseRegion(
    cursor: SystemMouseCursors.resizeColumn,
    child: GestureDetector(
      behavior: HitTestBehavior.translucent,
      onHorizontalDragStart: (_) => onStart?.call(),
      onHorizontalDragUpdate: (event) => onDrag(event.delta.dx),
      onHorizontalDragEnd: (_) => onEnd?.call(),
      onHorizontalDragCancel: onEnd,
      child: const SizedBox(width: KiyoraMetrics.space8),
    ),
  );
}
