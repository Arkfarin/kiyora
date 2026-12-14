import 'dart:math' as math;
import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:kiyora_ui/kiyora_ui.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../../core/bridge/generated/api.dart' as api;
import '../../core/bridge/generated/api/content.dart' as content;
import '../../core/routing/navigation.dart';
import '../../core/state/backend_controller.dart';
import '../../core/state/music_data_preferences.dart';
import '../../core/state/sync_capabilities.dart';
import '../../core/widgets/artwork.dart';
import '../../core/widgets/selected_builder.dart';
import '../../core/bridge/generated/api/auth.dart' as auth;
import '../settings/audio_controls_page.dart';
import '../library/track_actions.dart';
import '../library/track_details.dart';
import '../lyrics/lyrics_view.dart';
import '../metadata/metadata_editor_dialog.dart';
import 'external_track_art.dart';

String musicTime(int milliseconds) {
  final seconds = math.max(0, milliseconds ~/ 1000);
  return '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
}

class PlaybackProgress extends StatefulWidget {
  const PlaybackProgress({
    super.key,
    required this.backend,
    this.compact = false,
    this.showRemaining = false,
    this.waveform = const [],
  });
  final BackendController backend;
  final bool compact;
  final bool showRemaining;
  final List<double> waveform;
  @override
  State<PlaybackProgress> createState() => _PlaybackProgressState();
}

class _PlaybackProgressState extends State<PlaybackProgress>
    with SingleTickerProviderStateMixin {
  double? _drag;
  String? _dragTrack;
  bool _gestureInvalid = false;
  late final Ticker _ticker;
  Duration _clockElapsed = Duration.zero;
  double _clockBase = 0;
  api.Playback? _anchoredState;
  bool _watchingPlayback = false;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker((elapsed) {
      _clockElapsed = elapsed;
      if (_drag == null) {
        final (_, duration) = playbackTime(widget.backend.playback.value);
        if (_clockPosition(duration) >= duration) _ticker.stop();
        setState(() {});
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Root lifecycle and offstage routes share TickerMode. A hidden scrubber
    // should neither run a vsync ticker nor observe Rust's progress heartbeats.
    _setPlaybackVisible(TickerMode.valuesOf(context).enabled);
  }

  void _setPlaybackVisible(bool visible) {
    if (_watchingPlayback == visible) return;
    _watchingPlayback = visible;
    if (visible) {
      widget.backend.playback.addListener(_playbackChanged);
      _anchoredState = null;
      _syncClock();
    } else {
      widget.backend.playback.removeListener(_playbackChanged);
      _ticker.stop();
      _drag = null;
      _dragTrack = null;
      _gestureInvalid = false;
    }
  }

  void _playbackChanged() {
    _invalidateGesture();
    _syncClock();
    if (mounted) setState(() {});
  }

  double _clockPosition(int duration) {
    final advanced = _anchoredState is api.Playback_Playing
        ? _clockElapsed.inMicroseconds / 1000.0
        : 0.0;
    return (_clockBase + advanced).clamp(0.0, duration.toDouble());
  }

  /// Rust remains authoritative. Only the progress widget interpolates locally
  /// using the vsync clock, without sending an IPC event on every frame.
  void _syncClock() {
    final state = widget.backend.playback.value;
    final previous = _anchoredState;
    final (position, duration) = playbackTime(state);
    final exact = position.toDouble();
    if (state is api.Playback_Playing &&
        previous is api.Playback_Playing &&
        playbackTrackId(previous) == playbackTrackId(state)) {
      final estimated = _clockPosition(duration);
      final difference = exact - estimated;
      _clockBase = difference.abs() <= 250
          ? estimated + difference * 0.25
          : exact;
    } else {
      _clockBase = exact;
    }
    _anchoredState = state;
    _clockElapsed = Duration.zero;
    _ticker.stop();
    if (state is api.Playback_Playing && duration > position) {
      _ticker.start();
    }
  }

  void _invalidateGesture() {
    if (!_gestureInvalid &&
        _dragTrack != null &&
        (playbackTrackId(widget.backend.playback.value) != _dragTrack ||
            playbackTime(widget.backend.playback.value).$2 <= 0)) {
      _gestureInvalid = true;
      _drag = null;
    }
  }

  @override
  void didUpdateWidget(covariant PlaybackProgress oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.backend != widget.backend) {
      if (_watchingPlayback) {
        oldWidget.backend.playback.removeListener(_playbackChanged);
      }
      _ticker.stop();
      _drag = null;
      _dragTrack = null;
      _gestureInvalid = true;
      _anchoredState = null;
      if (_watchingPlayback) {
        widget.backend.playback.addListener(_playbackChanged);
        _syncClock();
      }
    }
  }

  @override
  void dispose() {
    if (_watchingPlayback) {
      widget.backend.playback.removeListener(_playbackChanged);
    }
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.backend.playback.value;
    final track = playbackTrackId(state);
    final (_, duration) = playbackTime(state);
    final enabled = track != null && duration > 0;
    final value = (_drag ?? _clockPosition(duration)).clamp(
      0.0,
      math.max(1, duration).toDouble(),
    );
    if (widget.compact)
      return LinearProgressIndicator(
        minHeight: 2,
        value: duration == 0 ? 0 : (value / duration).clamp(0, 1),
      );
    final slider = Slider(
      value: value,
      max: math.max(1, duration).toDouble(),
      semanticFormatterCallback: (v) => musicTime(v.toInt()),
      onChangeStart: !enabled
          ? null
          : (_) {
              _dragTrack = track;
              _gestureInvalid = false;
            },
      onChanged: !enabled
          ? null
          : (v) {
              if (!_gestureInvalid && _dragTrack == track) {
                setState(() => _drag = v);
              }
            },
      onChangeEnd: !enabled
          ? null
          : (v) {
              final current = widget.backend.playback.value;
              final valid =
                  !_gestureInvalid &&
                  _dragTrack != null &&
                  _dragTrack == playbackTrackId(current) &&
                  playbackTime(current).$2 > 0;
              setState(() {
                _drag = null;
                _dragTrack = null;
                _gestureInvalid = false;
              });
              if (valid) {
                widget.backend.transport(
                  api.Transport.seek(
                    milliseconds: BigInt.from(
                      v.round().clamp(0, playbackTime(current).$2),
                    ),
                  ),
                );
              }
            },
    );
    final elapsed = Text(
      musicTime(value.toInt()),
      key: const ValueKey('playback-elapsed'),
      textAlign: widget.showRemaining ? TextAlign.start : TextAlign.end,
      style: Theme.of(context).textTheme.labelSmall,
    );
    final total = Text(
      widget.showRemaining
          ? '-${musicTime(duration - value.toInt())}'
          : musicTime(duration),
      key: const ValueKey('playback-duration'),
      textAlign: widget.showRemaining ? TextAlign.end : TextAlign.start,
      style: Theme.of(context).textTheme.labelSmall,
      semanticsLabel: widget.showRemaining
          ? 'Осталось ${musicTime(duration - value.toInt())}'
          : null,
    );
    if (widget.showRemaining) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ObsidianWaveformTrack(
            samples: widget.waveform,
            progress: duration > 0 ? (value / duration).clamp(0.0, 1.0) : 0,
            slider: slider,
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                Expanded(child: elapsed),
                Expanded(child: total),
              ],
            ),
          ),
        ],
      );
    }
    return Row(
      children: [
        SizedBox(width: 45, child: elapsed),
        Expanded(child: slider),
        SizedBox(width: 45, child: total),
      ],
    );
  }
}

// Transport buttons depend on intent/status, not the advancing playhead.
Object _transportSelection(BackendController backend) => (
  backend.queue.value?.total != null &&
      backend.queue.value!.total > BigInt.zero,
  backend.queue.value?.shuffle,
  backend.queue.value?.repeat,
  playbackWantsAudio(backend.playback.value),
  backend.playback.value is api.Playback_Buffering,
);

class TransportControls extends StatelessWidget {
  const TransportControls({
    super.key,
    required this.backend,
    this.large = false,
  });
  final BackendController backend;
  final bool large;
  @override
  Widget build(BuildContext context) => SelectedBuilder(
    listenable: Listenable.merge([backend.playback, backend.queue, backend]),
    select: () => _transportSelection(backend),
    builder: (context, _) {
      final q = backend.queue.value;
      final state = backend.playback.value;
      final enabled = q != null && q.total > BigInt.zero;
      final accent = Theme.of(context).colorScheme.primary;
      if (large)
        return ObsidianTransport(
          playing: playbackWantsAudio(state),
          buffering: state is api.Playback_Buffering,
          shuffle: q?.shuffle == true,
          repeat: q?.repeat != null && q?.repeat != api.Repeat.off,
          repeatOne: q?.repeat == api.Repeat.one,
          shuffleTooltip: q?.shuffle == true
              ? 'Выключить перемешивание'
              : 'Перемешать',
          repeatTooltip: switch (q?.repeat) {
            api.Repeat.off => 'Включить повтор очереди',
            api.Repeat.all => 'Повторять композицию',
            _ => 'Выключить повтор',
          },
          onToggle: !enabled
              ? null
              : () {
                  HapticFeedback.selectionClick();
                  backend.togglePlayback();
                },
          onPrevious: !enabled
              ? null
              : () => backend.transport(const api.Transport.previous()),
          onNext: !enabled
              ? null
              : () => backend.transport(const api.Transport.next()),
          onShuffle: !enabled
              ? null
              : () => backend.editQueue(
                  api.QueueEdit.shuffle(enabled: !q.shuffle),
                ),
          onRepeat: !enabled
              ? null
              : () => backend.editQueue(
                  api.QueueEdit.repeat(
                    mode: switch (q.repeat) {
                      api.Repeat.off => api.Repeat.all,
                      api.Repeat.all => api.Repeat.one,
                      api.Repeat.one => api.Repeat.off,
                    },
                  ),
                ),
        );
      final controls = <Widget>[
        IconButton(
          tooltip: q?.shuffle == true
              ? 'Выключить перемешивание'
              : 'Перемешать',
          isSelected: q?.shuffle == true,
          color: q?.shuffle == true ? accent : null,
          onPressed: !enabled
              ? null
              : () => backend.editQueue(
                  api.QueueEdit.shuffle(enabled: !q.shuffle),
                ),
          icon: const Icon(Icons.shuffle),
        ),
        IconButton(
          tooltip: 'Предыдущая композиция',
          iconSize: large ? 36 : 24,
          onPressed: !enabled
              ? null
              : () => backend.transport(const api.Transport.previous()),
          icon: const Icon(Icons.skip_previous_rounded),
        ),
        SizedBox.square(
          dimension: large ? 64 : 40,
          child: IconButton.filled(
            tooltip: playbackWantsAudio(state) ? 'Пауза' : 'Воспроизвести',
            style: IconButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.primary,
              foregroundColor: Theme.of(context).colorScheme.onPrimary,
            ),
            onPressed: !enabled
                ? null
                : () {
                    HapticFeedback.selectionClick();
                    backend.togglePlayback();
                  },
            iconSize: large ? 38 : 24,
            icon: _PlaybackIcon(state: state, size: large ? 34 : 24),
          ),
        ),
        IconButton(
          tooltip: 'Следующая композиция',
          iconSize: large ? 36 : 24,
          onPressed: !enabled
              ? null
              : () => backend.transport(const api.Transport.next()),
          icon: const Icon(Icons.skip_next_rounded),
        ),
        IconButton(
          tooltip: switch (q?.repeat) {
            api.Repeat.off => 'Включить повтор очереди',
            api.Repeat.all => 'Повторять композицию',
            _ => 'Выключить повтор',
          },
          color: q?.repeat != null && q?.repeat != api.Repeat.off
              ? accent
              : null,
          onPressed: !enabled
              ? null
              : () => backend.editQueue(
                  api.QueueEdit.repeat(
                    mode: switch (q.repeat) {
                      api.Repeat.off => api.Repeat.all,
                      api.Repeat.all => api.Repeat.one,
                      api.Repeat.one => api.Repeat.off,
                    },
                  ),
                ),
          icon: Icon(
            q?.repeat == api.Repeat.one ? Icons.repeat_one : Icons.repeat,
          ),
        ),
      ];
      return LayoutBuilder(
        builder: (context, constraints) {
          // The desktop player is a fixed-height bar. When side controls
          // temporarily squeeze its center, scale this one transport row
          // rather than wrapping buttons into two vertically overflowing rows.
          if (!large && constraints.maxWidth < 240) {
            return FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.center,
              child: Row(mainAxisSize: MainAxisSize.min, children: controls),
            );
          }
          if (constraints.maxWidth < (large ? 264 : 240)) {
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: controls.sublist(1, 4),
                ),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [controls.first, controls.last],
                ),
              ],
            );
          }
          return Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: controls,
          );
        },
      );
    },
  );
}

class _PlaybackIcon extends StatelessWidget {
  const _PlaybackIcon({required this.state, this.size = 24});
  final api.Playback state;
  final double size;

  @override
  Widget build(BuildContext context) {
    final icon = Icon(
      playbackWantsAudio(state)
          ? Icons.pause_rounded
          : Icons.play_arrow_rounded,
      size: size,
    );
    if (state is! api.Playback_Buffering) return icon;
    return SizedBox.square(
      dimension: size + 6,
      child: Stack(
        alignment: Alignment.center,
        children: [
          Positioned.fill(
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: IconTheme.of(context).color,
            ),
          ),
          Icon(Icons.pause_rounded, size: size * .72),
        ],
      ),
    );
  }
}

/// Desktop control is local to playback. Dragging changes only this slider's
/// visual value; the final volume is sent once through the playback lane.
class DesktopVolumeControl extends StatefulWidget {
  const DesktopVolumeControl({
    super.key,
    required this.backend,
    this.lastAudibleVolume = 0.7,
    this.onLastAudibleVolumeChanged,
  });
  final BackendController backend;
  final double lastAudibleVolume;
  final ValueChanged<double>? onLastAudibleVolumeChanged;

  @override
  State<DesktopVolumeControl> createState() => _DesktopVolumeControlState();
}

class _DesktopVolumeControlState extends State<DesktopVolumeControl> {
  late double _lastAudible;
  double? _drag;

  @override
  void initState() {
    super.initState();
    _lastAudible = widget.lastAudibleVolume.clamp(0.01, 1.0);
  }

  @override
  void didUpdateWidget(covariant DesktopVolumeControl oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.backend != widget.backend) {
      _lastAudible = widget.lastAudibleVolume.clamp(0.01, 1.0);
      _drag = null;
    }
  }

  void _toggleMute() {
    final current = widget.backend.playbackVolume.value;
    if (current > 0) {
      _lastAudible = current;
      widget.onLastAudibleVolumeChanged?.call(current);
      widget.backend.setVolume(0);
    } else {
      widget.backend.setVolume(_lastAudible.clamp(0.01, 1.0));
    }
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<double>(
    valueListenable: widget.backend.playbackVolume,
    builder: (context, volume, _) {
      if (volume > 0) _lastAudible = volume;
      final display = _drag ?? volume;
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: display == 0 ? 'Включить звук' : 'Выключить звук',
            onPressed: _toggleMute,
            icon: Icon(
              display == 0
                  ? Icons.volume_off_outlined
                  : display < 0.5
                  ? Icons.volume_down_outlined
                  : Icons.volume_up_outlined,
            ),
          ),
          SizedBox(
            width: 78,
            child: Slider(
              key: const ValueKey('desktop-volume-slider'),
              value: display.clamp(0.0, 1.0),
              max: 1,
              semanticFormatterCallback: (value) =>
                  'Громкость ' + (value * 100).round().toString() + '%',
              onChanged: (next) => setState(() => _drag = next),
              onChangeEnd: (next) {
                setState(() => _drag = null);
                if (next == 0 && volume > 0) {
                  _lastAudible = volume;
                  widget.onLastAudibleVolumeChanged?.call(volume);
                }
                widget.backend.setVolume(next);
              },
            ),
          ),
        ],
      );
    },
  );
}

class PlayerBar extends StatelessWidget {
  const PlayerBar({
    super.key,
    required this.backend,
    required this.mobile,
    required this.openPlayer,
    required this.openQueue,
    required this.openLyrics,
    this.lastAudibleVolume = 0.7,
    this.onLastAudibleVolumeChanged,
  });
  final BackendController backend;
  final bool mobile;
  final VoidCallback openPlayer, openQueue, openLyrics;
  final double lastAudibleVolume;
  final ValueChanged<double>? onLastAudibleVolumeChanged;
  @override
  Widget build(BuildContext context) => SelectedBuilder(
    listenable: mobile
        ? Listenable.merge([backend.currentTrack, backend.playback])
        : backend.currentTrack,
    select: () => (
      backend.currentTrack.value,
      mobile && playbackTrackId(backend.playback.value) != null,
    ),
    builder: (context, _) {
      final track = backend.currentTrack.value;
      if (mobile && playbackTrackId(backend.playback.value) == null)
        return const SizedBox.shrink();
      final identity = Row(
        children: [
          if (mobile && track != null)
            Hero(
              tag: 'kiyora-artwork:${backend.sessionId}:${track.id}',
              child: CurrentTrackArtwork(
                backend: backend,
                track: track,
                size: 40,
              ),
            )
          else
            track == null
                ? MusicArtwork(
                    sessionId: backend.sessionId,
                    trackId: null,
                    size: mobile ? 40 : 54,
                  )
                : CurrentTrackArtwork(
                    backend: backend,
                    track: track,
                    size: mobile ? 40 : 54,
                  ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  track?.metadata.title ??
                      (mobile ? 'Загрузка композиции…' : 'Выберите композицию'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                if (track != null)
                  Text(
                    track.metadata.artist,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
              ],
            ),
          ),
        ],
      );
      if (mobile)
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Material(
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(KiyoraMetrics.surfaceRadius),
            clipBehavior: Clip.antiAlias,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _MiniPlayerSwipe(
                  enabled: () =>
                      (backend.queue.value?.total ?? BigInt.zero) > BigInt.one,
                  onNext: () => backend.transport(const api.Transport.next()),
                  onPrevious: () =>
                      backend.transport(const api.Transport.previous()),
                  child: InkWell(
                    onTap: openPlayer,
                    child: Padding(
                      padding: const EdgeInsets.only(
                        left: 8,
                        top: 6,
                        bottom: 6,
                      ),
                      child: Row(
                        children: [
                          Expanded(child: identity),
                          SelectedBuilder(
                            listenable: Listenable.merge([
                              backend.playback,
                              backend.queue,
                              backend,
                            ]),
                            select: () => _transportSelection(backend),
                            builder: (context, _) => IconButton(
                              tooltip:
                                  playbackWantsAudio(backend.playback.value)
                                  ? 'Пауза'
                                  : 'Воспроизвести',
                              onPressed:
                                  (backend.queue.value?.total ?? BigInt.zero) ==
                                      BigInt.zero
                                  ? null
                                  : backend.togglePlayback,
                              icon: _PlaybackIcon(
                                state: backend.playback.value,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                PlaybackProgress(backend: backend, compact: true),
              ],
            ),
          ),
        );
      return SizedBox(
        height: 80,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
          child: Row(
            children: [
              SizedBox(
                width: 270,
                child: InkWell(onTap: openPlayer, child: identity),
              ),
              Expanded(
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 600),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        TransportControls(backend: backend),
                        SizedBox(
                          height: 24,
                          child: PlaybackProgress(backend: backend),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              SizedBox(
                width: 270,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    DesktopVolumeControl(
                      backend: backend,
                      lastAudibleVolume: lastAudibleVolume,
                      onLastAudibleVolumeChanged: onLastAudibleVolumeChanged,
                    ),
                    IconButton(
                      tooltip: 'Текст песни',
                      onPressed: openLyrics,
                      icon: const Icon(Icons.lyrics_outlined),
                    ),
                    IconButton(
                      tooltip: 'Очередь',
                      onPressed: openQueue,
                      icon: const Icon(Icons.queue_music),
                    ),
                    IconButton(
                      tooltip: 'Сейчас играет',
                      onPressed: openPlayer,
                      icon: const Icon(Icons.open_in_full, size: 20),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}

/// A deliberate horizontal swipe on the Android mini-player changes one
/// occurrence in the Rust queue. Small accidental drags never enqueue a skip.
/// The progress scrubber is a sibling and retains exclusive seek gestures.
class _MiniPlayerSwipe extends StatefulWidget {
  const _MiniPlayerSwipe({
    required this.enabled,
    required this.onNext,
    required this.onPrevious,
    required this.child,
  });

  final bool Function() enabled;
  final VoidCallback onNext;
  final VoidCallback onPrevious;
  final Widget child;

  @override
  State<_MiniPlayerSwipe> createState() => _MiniPlayerSwipeState();
}

class _MiniPlayerSwipeState extends State<_MiniPlayerSwipe> {
  double _distance = 0;

  @override
  Widget build(BuildContext context) => GestureDetector(
    key: const ValueKey('mini-player-swipe-target'),
    behavior: HitTestBehavior.opaque,
    onHorizontalDragStart: (_) => _distance = 0,
    onHorizontalDragUpdate: (details) => _distance += details.delta.dx,
    onHorizontalDragCancel: () => _distance = 0,
    onHorizontalDragEnd: (_) {
      final distance = _distance;
      _distance = 0;
      if (!widget.enabled()) return;
      if (distance <= -48) widget.onNext();
      if (distance >= 48) widget.onPrevious();
    },
    child: widget.child,
  );
}

/// One optional local waveform request for the active track. Track/profile
/// changes and route disposal cancel stale work; seek and playback remain live.
class _TrackWaveformProgress extends StatefulWidget {
  const _TrackWaveformProgress({required this.backend, required this.track});
  final BackendController backend;
  final content.TrackDetail? track;
  @override
  State<_TrackWaveformProgress> createState() => _TrackWaveformProgressState();
}

class _TrackWaveformProgressState extends State<_TrackWaveformProgress> {
  (String, String, String)? _key;
  auth.Operation? _operation;
  Timer? _retry;
  int _generation = 0;
  List<double> _samples = const [];
  bool _visible = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible =
        TickerMode.valuesOf(context).enabled &&
        (ModalRoute.isCurrentOf(context) ?? true);
    if (visible == _visible) return;
    _visible = visible;
    if (visible) {
      widget.backend.jobRevision.addListener(_jobChanged);
      // Native downloads continue while hidden. Recheck once on return;
      // only active-track waveform data is read, without replaying job events.
      _refresh(retry: true);
    } else {
      widget.backend.jobRevision.removeListener(_jobChanged);
      _retry?.cancel();
      _retry = null;
      ++_generation;
      final operation = _operation;
      _operation = null;
      if (operation != null) unawaited(operation.cancel());
    }
  }

  @override
  void didUpdateWidget(covariant _TrackWaveformProgress oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.backend != widget.backend) {
      if (_visible) {
        oldWidget.backend.jobRevision.removeListener(_jobChanged);
        widget.backend.jobRevision.addListener(_jobChanged);
      }
      _key = null;
    }
    if (_visible) _refresh();
  }

  void _jobChanged() {
    if (!_visible || _samples.isNotEmpty || _key == null) return;
    _retry?.cancel();
    _retry = Timer(const Duration(seconds: 1), () => _refresh(retry: true));
  }

  void _refresh({bool retry = false}) {
    if (!_visible) return;
    final track = widget.track;
    final session = widget.backend.session?.sessionId;
    final key = session == null || track == null || track.sources.isEmpty
        ? null
        : (session, track.id, track.revision);
    final changed = key != _key;
    if (!changed && !retry) return;
    if (!changed && retry && (_operation != null || _samples.isNotEmpty))
      return;
    _retry?.cancel();
    _key = key;
    _samples = const [];
    final generation = ++_generation;
    final old = _operation;
    _operation = null;
    if (old != null) unawaited(old.cancel());
    if (key != null) unawaited(_load(key, generation));
  }

  Future<void> _load((String, String, String) key, int generation) async {
    auth.Operation? operation;
    bool current() =>
        mounted &&
        _visible &&
        generation == _generation &&
        _key == key &&
        widget.backend.session?.sessionId == key.$1 &&
        widget.backend.currentTrack.value?.id == key.$2;
    try {
      operation = await auth.Operation.newInstance();
      if (!current()) return;
      _operation = operation;
      final samples = await content.cachedWaveform(
        sessionId: key.$1,
        trackId: key.$2,
        operation: operation,
      );
      if (current() && samples != null && samples.isNotEmpty) {
        setState(() => _samples = List<double>.unmodifiable(samples));
      }
    } catch (_) {
      // Optional local preview. A missing/corrupt/unsupported cache file
      // must not report an error, initiate a download, or block playback.
    } finally {
      if (identical(_operation, operation)) _operation = null;
      if (operation != null) await operation.cancel();
    }
  }

  @override
  void dispose() {
    ++_generation;
    _retry?.cancel();
    if (_visible) widget.backend.jobRevision.removeListener(_jobChanged);
    final operation = _operation;
    if (operation != null) unawaited(operation.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PlaybackProgress(
    backend: widget.backend,
    showRemaining: true,
    waveform: _samples,
  );
}

class FullscreenPlayer extends StatefulWidget {
  const FullscreenPlayer({
    super.key,
    required this.backend,
    required this.openQueue,
    required this.openLyrics,
    required this.navigation,
    this.musicData = const MusicDataPreferences(),
    this.cacheDirectory,
  });
  final BackendController backend;
  final VoidCallback openQueue, openLyrics;
  final MusicNavigation navigation;
  final MusicDataPreferences musicData;
  final String? cacheDirectory;
  @override
  State<FullscreenPlayer> createState() => _FullscreenPlayerState();
}

class _FullscreenPlayerState extends State<FullscreenPlayer> {
  double _drag = 0;
  bool _dragging = false;
  bool _showLyrics = false;
  bool _lyricsMounted = false;

  BackendController get b => widget.backend;

  api.Track _summary(content.TrackDetail detail) => api.Track(
    id: detail.id,
    revision: detail.revision,
    title: detail.metadata.title,
    artist: detail.metadata.artist,
    album: detail.metadata.album,
    durationMs: detail.metadata.durationMs,
    artworkDigest: detail.metadata.artworkDigest,
  );

  Future<void> _openTrackActions(content.TrackDetail detail) async {
    final before = widget.navigation.current;
    await showTrackActions(context, b, widget.navigation, _summary(detail));
    if (mounted &&
        widget.navigation.current != before &&
        ModalRoute.of(context)?.isCurrent == true) {
      Navigator.of(context).pop();
    }
  }

  Widget _header() => GestureDetector(
    behavior: HitTestBehavior.opaque,
    onVerticalDragUpdate: (details) => setState(() {
      _dragging = true;
      _drag = math.max(0, _drag + details.delta.dy);
    }),
    onVerticalDragEnd: (details) {
      if (_drag > 140 || (details.primaryVelocity ?? 0) > 700) {
        Navigator.of(context).pop();
      } else {
        setState(() {
          _dragging = false;
          _drag = 0;
        });
      }
    },
    onVerticalDragCancel: () => setState(() {
      _dragging = false;
      _drag = 0;
    }),
    child: SizedBox(
      height: 56,
      child: Row(
        children: [
          IconButton(
            tooltip: 'Свернуть плеер',
            onPressed: () => Navigator.of(context).pop(),
            icon: const Icon(Icons.keyboard_arrow_down_rounded, size: 30),
          ),
          const Expanded(
            child: Text('Сейчас играет', textAlign: TextAlign.center),
          ),
          ListenableBuilder(
            listenable: Listenable.merge([b, b.currentTrack]),
            builder: (context, _) {
              final track = b.currentTrack.value;
              return IconButton(
                tooltip: 'Действия с композицией',
                onPressed: track == null || b.busy
                    ? null
                    : () => _openTrackActions(track),
                icon: const Icon(Icons.more_horiz),
              );
            },
          ),
        ],
      ),
    ),
  );

  Widget _artwork(content.TrackDetail? track, double size) {
    final duration = KiyoraMotion.of(context)
        .duration(context, KiyoraMotionRole.artworkChange);
    return Center(
      child: SizedBox.square(
        dimension: size,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(KiyoraMetrics.surfaceRadius),
          child: Stack(
            fit: StackFit.expand,
            children: [
              // Both layers have a single persistent identity. Reversing the
              // toggle mid-transition updates the current opacity instead of
              // keeping several outgoing AnimatedSwitcher children alive.
              IgnorePointer(
                ignoring: _showLyrics,
                child: ExcludeSemantics(
                  excluding: _showLyrics,
                  child: AnimatedOpacity(
                    opacity: _showLyrics ? 0 : 1,
                    duration: duration,
                    child: GestureDetector(
                      onHorizontalDragEnd: (details) {
                        final velocity = details.primaryVelocity ?? 0;
                        if ((b.queue.value?.total ?? BigInt.zero) >
                                BigInt.zero &&
                            velocity.abs() > 250) {
                          b.transport(
                            velocity < 0
                                ? const api.Transport.next()
                                : const api.Transport.previous(),
                          );
                        }
                      },
                      child: track == null
                          ? MusicArtwork(
                              sessionId: b.sessionId,
                              trackId: null,
                              size: size,
                            )
                          : Hero(
                              tag: 'kiyora-artwork:${b.sessionId}:${track.id}',
                              child: CurrentTrackArtwork(
                                backend: b,
                                track: track,
                                size: size,
                              ),
                            ),
                    ),
                  ),
                ),
              ),
              if (_lyricsMounted)
                IgnorePointer(
                  ignoring: !_showLyrics,
                  child: ExcludeSemantics(
                    excluding: !_showLyrics,
                    child: AnimatedOpacity(
                      opacity: _showLyrics ? 1 : 0,
                      duration: duration,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: Theme.of(context).colorScheme.surface,
                        ),
                        child: LyricsView(
                          key: const ValueKey('player-inline-lyrics'),
                          backend: b,
                          embedded: true,
                          musicData: widget.musicData,
                          cacheDirectory: widget.cacheDirectory,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  void _toggleLyrics() {
    setState(() {
      _showLyrics = !_showLyrics;
      if (_showLyrics) _lyricsMounted = true;
    });
  }

  Widget _controls(BuildContext context, content.TrackDetail? track) {
    final theme = Theme.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  AnimatedSwitcher(
                    duration: KiyoraMotion.of(context)
                        .duration(context, KiyoraMotionRole.textChange),
                    // A rapid Next/Previous sequence must never leave a
                    // stack of old titles fading over the active title.
                    layoutBuilder: (current, _) =>
                        current ?? const SizedBox.shrink(),
                    transitionBuilder: (child, animation) => FadeTransition(
                      opacity: Tween<double>(
                        begin: .75,
                        end: 1,
                      ).animate(animation),
                      child: child,
                    ),
                    child: Text(
                      track?.metadata.title ?? 'Загрузка композиции…',
                      key: ValueKey('title-${track?.id}'),
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.headlineSmall?.copyWith(
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    track?.metadata.artist ?? '',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  if (track?.metadata.album.isNotEmpty == true)
                    Text(
                      track!.metadata.album,
                      style: theme.textTheme.bodySmall,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                ],
              ),
            ),
            ListenableBuilder(
              listenable: Listenable.merge([
                b,
                b.libraryRevision,
                b.favoriteRevision,
              ]),
              builder: (context, _) => FutureBuilder<bool>(
                future: track == null || !b.hasLibrary
                    ? null
                    : b.isFavorite(track.id),
                builder: (context, snapshot) {
                  final id = track?.id;
                  final ready =
                      snapshot.connectionState == ConnectionState.done &&
                      snapshot.hasData;
                  final liked = id != null && ready && snapshot.data == true;
                  return IconButton(
                    tooltip: liked ? 'Убрать из любимых' : 'Добавить в любимые',
                    onPressed: id == null || !ready || !canEditLocalFavorite(b)
                        ? null
                        : () => setTrackFavorite(b, id, !liked),
                    icon: Icon(
                      liked ? Icons.favorite : Icons.favorite_border,
                      size: 28,
                      color: liked ? theme.colorScheme.primary : null,
                    ),
                  );
                },
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        SelectedBuilder(
          listenable: b.playback,
          select: () => b.playback.value is api.Playback_Failed,
          builder: (context, failed) {
            return !failed
                ? const SizedBox.shrink()
                : const KiyoraEmptyState(
                    title: 'Не удалось воспроизвести композицию',
                    message: 'Попробуйте запустить воспроизведение снова.',
                  );
          },
        ),
        _TrackWaveformProgress(backend: b, track: track),
        const SizedBox(height: 12),
        TransportControls(backend: b, large: true),
        const SizedBox(height: 18),
        AdaptiveActionBar(
          keepSecondaryInlineWhenCompact: true,
          primary: ObsidianButton(
            label: 'Очередь',
            icon: Icons.queue_music_rounded,
            onPressed: widget.openQueue,
          ),
          secondary: [
            ObsidianButton(
              key: const ValueKey('player-lyrics-toggle'),
              label: _showLyrics ? 'Обложка' : 'Текст песни',
              compactLabel: _showLyrics ? 'Обложка' : 'Текст',
              icon: _showLyrics ? Icons.image_outlined : Icons.lyrics_outlined,
              onPressed: _toggleLyrics,
            ),
          ],
          overflow: [
            ObsidianMenuAction(
              label: 'Сведения',
              icon: Icons.info_outline_rounded,
              onPressed: track == null
                  ? null
                  : () => showTrackDetailsSheet(
                      context,
                      b,
                      track,
                      navigation: widget.navigation,
                      onFavorite: (liked) =>
                          setTrackFavorite(b, track.id, liked),
                      onLyrics: widget.openLyrics,
                      onEdit: () =>
                          showMetadataEditorForDetail(context, b, track),
                    ),
            ),
            ObsidianMenuAction(
              label: 'Эквалайзер и таймер сна',
              icon: Icons.equalizer_rounded,
              onPressed: !b.hasLibrary || b.switchingProfile
                  ? null
                  : () => Navigator.of(context).push<void>(
                      MaterialPageRoute<void>(
                        builder: (_) => AudioControlsPage(backend: b),
                      ),
                    ),
            ),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final reduced = MediaQuery.disableAnimationsOf(context);
    return AnimatedContainer(
      duration: _dragging || reduced
          ? Duration.zero
          : KiyoraMotion.of(context).duration(context, KiyoraMotionRole.panel),
      curve: Curves.easeOutCubic,
      transform: Matrix4.translationValues(0, _drag, 0),
      child: ValueListenableBuilder(
        valueListenable: b.currentTrack,
        builder: (context, track, _) {
          return Scaffold(
            body: SafeArea(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final width = constraints.maxWidth;
                  final height = constraints.maxHeight;
                  // On portrait tablets, preserve the phone reading order.
                  // Two columns only fit meaningfully in landscape or a
                  // short-window layout, even if the display width is 800dp.
                  final wide =
                      (width >= 720 && width >= height * .85) ||
                      (width >= 600 && height < 500);
                  final available = math.max(
                    80.0,
                    width - KiyoraMetrics.space32,
                  );
                  final size = wide
                      ? math.min(available * .44, math.max(160.0, height - 104))
                      : math.min(
                          math.min(available, 400.0),
                          math.max(160.0, height * .38),
                        );
                  return SingleChildScrollView(
                    child: Center(
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          maxWidth: wide ? 1040 : 520,
                          minHeight: height,
                        ),
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              _header(),
                              if (wide)
                                Row(
                                  crossAxisAlignment: CrossAxisAlignment.center,
                                  children: [
                                    _artwork(track, size),
                                    const SizedBox(width: 24),
                                    Expanded(child: _controls(context, track)),
                                  ],
                                )
                              else ...[
                                const SizedBox(height: 12),
                                _artwork(track, size),
                                const SizedBox(height: 24),
                                _controls(context, track),
                              ],
                              const SizedBox(height: 4),
                            ],
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          );
        },
      ),
    );
  }
}
