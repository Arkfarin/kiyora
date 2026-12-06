import 'package:material_ui/material_ui.dart';

import '../theme/kiyora_theme.dart';

/// Shared Spotify-density controls. Flutter Material provides semantics and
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
  Widget build(BuildContext context) => FilledButton(
    onPressed: onPressed,
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (icon != null) ...[
          Icon(icon, size: KiyoraMetrics.iconNormal),
          const SizedBox(width: KiyoraMetrics.space8),
        ],
        Text(label),
      ],
    ),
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
      OutlinedButton(onPressed: onPressed, child: Text(label));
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
    final foreground = selected
        ? colors.canvas
        : Theme.of(context).colorScheme.onSurface;
    return Semantics(
      button: true,
      selected: selected,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(KiyoraMetrics.controlRadius),
          child: SizedBox(
            height: KiyoraMetrics.interactiveTarget,
            child: Center(
              child: Container(
                height: KiyoraMetrics.compactControlHeight,
                padding: const EdgeInsets.symmetric(
                  horizontal: KiyoraMetrics.space12,
                ),
                decoration: BoxDecoration(
                  color: selected
                      ? Theme.of(context).colorScheme.onSurface
                      : colors.card,
                  borderRadius: BorderRadius.circular(
                    KiyoraMetrics.controlRadius,
                  ),
                ),
                alignment: Alignment.center,
                child: Text(
                  label,
                  style: TextStyle(
                    color: foreground,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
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
  Widget build(BuildContext context) => SizedBox(
    height: KiyoraMetrics.inputHeight,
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
  });

  final String title;
  final String artist;
  final Widget? artwork;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final colors = KiyoraColors.of(context);
    return Material(
      color: selected ? colors.card : Colors.transparent,
      borderRadius: BorderRadius.circular(KiyoraMetrics.surfaceRadius),
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          height: KiyoraMetrics.trackRowHeight,
          child: Row(
            children: [
              if (artwork != null) ...[
                SizedBox.square(
                  dimension: KiyoraMetrics.artworkRow,
                  child: artwork,
                ),
                const SizedBox(width: KiyoraMetrics.space12),
              ],
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
                    Text(
                      artist,
                      style: Theme.of(context).textTheme.bodySmall,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              if (trailing != null) trailing!,
            ],
          ),
        ),
      ),
    );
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
  Widget build(BuildContext context) => SizedBox(
    height: KiyoraMetrics.playlistRowHeight,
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
  Widget build(BuildContext context) => SizedBox(
    width: width,
    child: Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(KiyoraMetrics.surfaceRadius),
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(KiyoraMetrics.space8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              AspectRatio(aspectRatio: 1, child: artwork),
              const SizedBox(height: KiyoraMetrics.space8),
              Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
              Text(
                subtitle,
                style: Theme.of(context).textTheme.bodySmall,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
      ),
    ),
  );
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
  const KiyoraResizeHandle({super.key, required this.onDrag});

  final ValueChanged<double> onDrag;

  @override
  Widget build(BuildContext context) => MouseRegion(
    cursor: SystemMouseCursors.resizeColumn,
    child: GestureDetector(
      behavior: HitTestBehavior.translucent,
      onHorizontalDragUpdate: (event) => onDrag(event.delta.dx),
      child: const SizedBox(width: KiyoraMetrics.space8),
    ),
  );
}
