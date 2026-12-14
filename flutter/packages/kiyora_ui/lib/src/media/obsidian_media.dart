import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../theme/kiyora_theme.dart';
import '../theme/kiyora_motion.dart';
import '../controls/obsidian_controls.dart';
import '../controls/kiyora_controls.dart';

/// Presentation-only album art. The host provides decoded images and owns
/// caching; this component never performs I/O.
class ObsidianArtwork extends StatelessWidget {
  const ObsidianArtwork({
    super.key,
    this.child,
    this.size,
    this.radius = KiyoraMetrics.surfaceRadius,
  });
  final Widget? child;
  final double? size;
  final double radius;
  @override
  Widget build(BuildContext context) => ClipRRect(
    borderRadius: BorderRadius.circular(radius),
    child: SizedBox(
      width: size,
      height: size,
      child: AspectRatio(
        aspectRatio: 1,
        child: ColoredBox(
          color: KiyoraColors.of(context).card,
          child:
              child ??
              Center(
                child: Icon(
                  Icons.music_note_rounded,
                  size: KiyoraMetrics.iconLarge,
                  color: KiyoraColors.of(context).muted,
                ),
              ),
        ),
      ),
    ),
  );
}

/// Stable, entirely local cover artwork for music without an image.
/// Uses a 32-bit FNV-1a hash instead of Dart's randomized hashCode so the
/// same album keeps its composition across processes and on both platforms.
class ObsidianArtworkPlaceholder extends StatelessWidget {
  const ObsidianArtworkPlaceholder({
    super.key,
    required this.identity,
    this.label,
  });

  final String identity;
  final String? label;

  static int stableSeed(String identity) {
    var hash = 0x811c9dc5;
    for (final byte in identity.trim().toLowerCase().codeUnits) {
      hash = (hash ^ byte) * 0x01000193 & 0xffffffff;
    }
    return hash;
  }

  static String initials(String value) {
    final words = value.trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty);
    if (words.isEmpty) return '♪';
    final parts = words.toList(growable: false);
    if (parts.length >= 2) {
      return '${String.fromCharCode(parts.first.runes.first)}${String.fromCharCode(parts.last.runes.first)}'
          .toUpperCase();
    }
    final runes = parts.first.runes.take(2).toList(growable: false);
    return String.fromCharCodes(runes).toUpperCase();
  }

  @override
  Widget build(BuildContext context) {
    final colors = KiyoraColors.of(context);
    final seed = stableSeed(identity);
    final palette = <Color>[
      KiyoraColors.accent,
      colors.secondary,
      colors.muted,
      colors.hover,
      colors.pressed,
    ];
    final accent = palette[seed % palette.length];
    return RepaintBoundary(
      child: Semantics(
        label: 'Обложка без изображения',
        image: true,
        child: CustomPaint(
          painter: _ObsidianPlaceholderPainter(
            seed: seed,
            base: colors.card,
            accent: accent,
          ),
          child: Center(
            child: FractionallySizedBox(
              widthFactor: 0.82,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  initials(label ?? identity),
                  maxLines: 1,
                  style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                    fontWeight: FontWeight.w800,
                    letterSpacing: -1,
                    color: Theme.of(context).colorScheme.onSurface,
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

class _ObsidianPlaceholderPainter extends CustomPainter {
  const _ObsidianPlaceholderPainter({
    required this.seed,
    required this.base,
    required this.accent,
  });

  final int seed;
  final Color base;
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final bounds = Offset.zero & size;
    final start = Color.lerp(base, accent, 0.28)!;
    final end = Color.lerp(base, accent, 0.07)!;
    canvas.drawRect(
      bounds,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [start, end],
        ).createShader(bounds),
    );
    final side = size.shortestSide;
    final shape = Paint()..color = accent.withValues(alpha: 0.18);
    final second = Paint()
      ..color = accent.withValues(alpha: 0.12)
      ..style = PaintingStyle.stroke
      ..strokeWidth = side * 0.035;
    final x = 0.16 + ((seed >> 5) % 65) / 100;
    final y = 0.15 + ((seed >> 13) % 65) / 100;
    switch (seed % 3) {
      case 0:
        canvas.drawCircle(
          Offset(size.width * x, size.height * y),
          side * 0.52,
          shape,
        );
        canvas.drawCircle(
          Offset(size.width * x, size.height * y),
          side * 0.36,
          second,
        );
      case 1:
        canvas.save();
        canvas.translate(size.width * x, size.height * y);
        canvas.rotate(((seed >> 7) % 45) * math.pi / 180);
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromCenter(
              center: Offset.zero,
              width: side,
              height: side * 0.42,
            ),
            Radius.circular(side * 0.09),
          ),
          shape,
        );
        canvas.restore();
      default:
        final path = Path()
          ..moveTo(0, size.height * y)
          ..quadraticBezierTo(
            size.width * 0.5,
            -side * 0.22,
            size.width,
            size.height * x,
          )
          ..lineTo(size.width, size.height)
          ..lineTo(0, size.height)
          ..close();
        canvas.drawPath(path, shape);
    }
  }

  @override
  bool shouldRepaint(covariant _ObsidianPlaceholderPainter oldDelegate) =>
      seed != oldDelegate.seed ||
      base != oldDelegate.base ||
      accent != oldDelegate.accent;
}

class ObsidianMiniPlayer extends StatelessWidget {
  const ObsidianMiniPlayer({
    super.key,
    required this.title,
    required this.artist,
    required this.playing,
    required this.onToggle,
    required this.onOpen,
    this.artwork,
    this.onNext,
    this.progress = 0,
  });
  final String title, artist;
  final bool playing;
  final Widget? artwork;
  final VoidCallback? onToggle, onNext, onOpen;
  final double progress;
  @override
  Widget build(BuildContext context) {
    final colors = KiyoraColors.of(context);
    return Material(
      color: colors.raised,
      borderRadius: BorderRadius.circular(KiyoraMetrics.surfaceRadius),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            spacing: KiyoraMetrics.space4,
            children: [
              Expanded(
                child: ObsidianPressable(
                  onPressed: onOpen,
                  padding: const EdgeInsets.all(KiyoraMetrics.space8),
                  child: Row(
                    spacing: KiyoraMetrics.space12,
                    children: [
                      ObsidianArtwork(
                        size: 48,
                        radius: KiyoraMetrics.smallRadius,
                        child: artwork,
                      ),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                            Text(
                              artist,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              KiyoraIconButton(
                icon: playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                tooltip: playing ? 'Пауза' : 'Воспроизвести',
                onPressed: onToggle,
              ),
              if (onNext != null)
                KiyoraIconButton(
                  icon: Icons.skip_next_rounded,
                  tooltip: 'Следующая композиция',
                  onPressed: onNext,
                ),
            ],
          ),
          LinearProgressIndicator(
            value: progress.clamp(0.0, 1.0),
            minHeight: 2,
          ),
        ],
      ),
    );
  }
}

/// Waveform samples must be actual normalized amplitude data provided by the
/// host. An empty waveform falls back to the native seek control.
class ObsidianSeekBar extends StatelessWidget {
  const ObsidianSeekBar({
    super.key,
    required this.progress,
    required this.onSeek,
    this.samples = const [],
    required this.elapsed,
    required this.total,
  });
  final double progress;
  final ValueChanged<double>? onSeek;
  final List<double> samples;
  final String elapsed, total;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final p = progress.clamp(0.0, 1.0);
    // Slider keeps keyboard, screen reader and drag behavior. Waveform is
    // decoration only, and is never synthesized when real samples are absent.
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ObsidianWaveformTrack(
          samples: samples,
          progress: p,
          slider: Slider(
            value: p,
            onChanged: onSeek,
            semanticFormatterCallback: (v) => '${(v * 100).round()} процентов',
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: KiyoraMetrics.space12,
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(elapsed, style: theme.textTheme.bodySmall),
              Text(total, style: theme.textTheme.bodySmall),
            ],
          ),
        ),
      ],
    );
  }
}

/// Wrap an existing slider without replacing the host's drag/seek contract.
class ObsidianWaveformTrack extends StatelessWidget {
  const ObsidianWaveformTrack({
    super.key,
    required this.samples,
    required this.progress,
    required this.slider,
  });
  final List<double> samples;
  final double progress;
  final Widget slider;

  @override
  Widget build(BuildContext context) {
    if (samples.isEmpty) return slider;
    final theme = Theme.of(context);
    return SizedBox(
      height: KiyoraMetrics.interactiveTarget,
      child: Stack(
        alignment: Alignment.center,
        children: [
          Positioned.fill(
            left: KiyoraMetrics.space24,
            right: KiyoraMetrics.space24,
            child: IgnorePointer(
              child: ExcludeSemantics(
                child: CustomPaint(
                  painter: _WaveformPainter(
                    samples,
                    progress,
                    theme.colorScheme.primary,
                    KiyoraColors.of(context).border,
                  ),
                ),
              ),
            ),
          ),
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              activeTrackColor: Colors.transparent,
              inactiveTrackColor: Colors.transparent,
              padding: const EdgeInsets.symmetric(
                horizontal: KiyoraMetrics.space24,
              ),
            ),
            child: SizedBox(
              height: KiyoraMetrics.interactiveTarget,
              child: slider,
            ),
          ),
        ],
      ),
    );
  }
}

class _WaveformPainter extends CustomPainter {
  const _WaveformPainter(
    this.samples,
    this.progress,
    this.active,
    this.inactive,
  );
  final List<double> samples;
  final double progress;
  final Color active, inactive;
  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || samples.isEmpty) return;
    final count = (size.width / 4).floor().clamp(1, samples.length);
    final w = size.width / count;
    final paint = Paint();
    for (var i = 0; i < count; i++) {
      final start = i * samples.length ~/ count;
      final end = (i + 1) * samples.length ~/ count;
      // Aggregate energy rather than maxima when the viewport is narrower
      // than the envelope: one transient must not fill the whole bar.
      var energy = 0.0;
      for (var j = start; j < end; j++) {
        final sample = samples[j];
        if (sample.isFinite) {
          final amplitude = sample.clamp(0.0, 1.0);
          energy += amplitude * amplitude;
        }
      }
      final rms = math.sqrt(energy / (end - start));
      final h = 2 + rms * (size.height - 8).clamp(0.0, 40.0);
      final rect = Rect.fromCenter(
        center: Offset((i + .5) * w, size.height / 2),
        width: (w - 1).clamp(1.0, 3.0),
        height: h,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, const Radius.circular(2)),
        paint..color = (i + .5) / count <= progress ? active : inactive,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _WaveformPainter old) =>
      old.samples != samples ||
      old.progress != progress ||
      old.active != active ||
      old.inactive != inactive;
}

class ObsidianTransport extends StatelessWidget {
  const ObsidianTransport({
    super.key,
    required this.playing,
    required this.onToggle,
    this.onPrevious,
    this.onNext,
    this.onShuffle,
    this.onRepeat,
    this.shuffle = false,
    this.repeat = false,
    this.repeatOne = false,
    this.buffering = false,
    this.shuffleTooltip = 'Перемешать',
    this.repeatTooltip = 'Повтор',
  });
  final bool playing, shuffle, repeat, repeatOne, buffering;
  final String shuffleTooltip, repeatTooltip;
  final VoidCallback? onToggle, onPrevious, onNext, onShuffle, onRepeat;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final motion = KiyoraMotion.of(context);
    final play = Tooltip(
      message: playing ? 'Пауза' : 'Воспроизвести',
      excludeFromSemantics: true,
      child: ObsidianPressable(
        key: const ValueKey('transport-play-pause'),
        onPressed: onToggle,
        background: onToggle == null
            ? KiyoraColors.of(context).raised
            : theme.colorScheme.primary,
        radius: KiyoraMetrics.overlayRadius,
        label: buffering
            ? 'Буферизация. Пауза'
            : playing
            ? 'Пауза'
            : 'Воспроизвести',
        child: SizedBox.square(
          dimension: KiyoraMetrics.playlistRowHeight,
          child: Center(
            child: AnimatedSwitcher(
              duration: motion.duration(context, KiyoraMotionRole.iconMorph),
              child: buffering
                  ? SizedBox.square(
                      key: const ValueKey('buffering'),
                      dimension: KiyoraMetrics.space40,
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          Positioned.fill(
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: theme.colorScheme.onPrimary,
                            ),
                          ),
                          Icon(
                            Icons.pause_rounded,
                            color: theme.colorScheme.onPrimary,
                          ),
                        ],
                      ),
                    )
                  : Icon(
                      playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                      key: ValueKey(playing),
                      size: KiyoraMetrics.space32,
                      color: onToggle == null
                          ? KiyoraColors.of(context).muted
                          : theme.colorScheme.onPrimary,
                    ),
            ),
          ),
        ),
      ),
    );
    final shuffleButton = KiyoraIconButton(
      icon: Icons.shuffle_rounded,
      tooltip: shuffleTooltip,
      selected: shuffle,
      onPressed: onShuffle,
    );
    final previous = KiyoraIconButton(
      icon: Icons.skip_previous_rounded,
      tooltip: 'Предыдущая композиция',
      onPressed: onPrevious,
    );
    final next = KiyoraIconButton(
      icon: Icons.skip_next_rounded,
      tooltip: 'Следующая композиция',
      onPressed: onNext,
    );
    final repeatButton = KiyoraIconButton(
      icon: repeatOne ? Icons.repeat_one_rounded : Icons.repeat_rounded,
      tooltip: repeatTooltip,
      selected: repeat,
      onPressed: onRepeat,
    );
    return LayoutBuilder(
      builder: (context, c) {
        if (c.maxWidth <
            KiyoraMetrics.interactiveTarget * 4 +
                KiyoraMetrics.playlistRowHeight) {
          return Column(
            mainAxisSize: MainAxisSize.min,
            spacing: KiyoraMetrics.space8,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [previous, play, next],
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [shuffleButton, repeatButton],
              ),
            ],
          );
        }
        return Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: [shuffleButton, previous, play, next, repeatButton],
        );
      },
    );
  }
}

/// Reusable layout without a playback controller. The app supplies all live
/// state and commands. Compact and wide layouts share the same components.
class ObsidianPlayerSurface extends StatelessWidget {
  const ObsidianPlayerSurface({
    super.key,
    required this.title,
    required this.artist,
    required this.artwork,
    required this.seekBar,
    required this.transport,
    required this.actions,
    this.favorite,
    this.subtitle,
  });
  final String title, artist;
  final String? subtitle;
  final Widget artwork, seekBar, transport, actions;
  final Widget? favorite;
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, c) {
      final theme = Theme.of(context);
      final content = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        spacing: KiyoraMetrics.space20,
        children: [
          Row(
            spacing: KiyoraMetrics.space12,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, style: theme.textTheme.headlineSmall),
                    Text(
                      artist,
                      style: theme.textTheme.titleMedium?.copyWith(
                        color: KiyoraColors.of(context).secondary,
                      ),
                    ),
                    if (subtitle != null)
                      Text(subtitle!, style: theme.textTheme.bodySmall),
                  ],
                ),
              ),
              if (favorite != null) favorite!,
            ],
          ),
          seekBar,
          transport,
          actions,
        ],
      );
      if (c.maxWidth >= 720)
        return Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          spacing: KiyoraMetrics.space32,
          children: [
            Expanded(child: artwork),
            Expanded(child: content),
          ],
        );
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: KiyoraMetrics.space24,
        children: [artwork, content],
      );
    },
  );
}

class ObsidianStat extends StatelessWidget {
  const ObsidianStat({
    super.key,
    required this.label,
    required this.value,
    required this.icon,
  });
  final String label, value;
  final IconData icon;
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(KiyoraMetrics.space16),
    decoration: BoxDecoration(
      color: KiyoraColors.of(context).panel,
      borderRadius: BorderRadius.circular(KiyoraMetrics.surfaceRadius),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: KiyoraMetrics.space8,
      children: [
        Icon(icon, color: Theme.of(context).colorScheme.primary),
        Text(value, style: Theme.of(context).textTheme.headlineSmall),
        Text(label, style: Theme.of(context).textTheme.bodySmall),
      ],
    ),
  );
}
