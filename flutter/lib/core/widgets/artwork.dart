import 'dart:async';
import 'dart:collection';

import 'package:material_ui/material_ui.dart';

import '../bridge/generated/api/auth.dart' as auth;
import '../bridge/generated/api/content.dart' as content;

// Preserve the byte identity across list recycling and player surfaces so
// Flutter's decoded image cache can reuse an image. Scope by session and
// digest; never reuse a response whose digest changed during the read.
class _ArtworkCache {
  static const _maxBytes = 16 * 1024 * 1024;
  static const _maxEntries = 64;
  static final _entries = LinkedHashMap<(String, String), content.Artwork>();
  static final _pending = <(String, String), _ArtworkRequest>{};
  static int _bytes = 0;

  static content.Artwork? get((String, String) key) {
    final value = _entries.remove(key);
    if (value != null) _entries[key] = value;
    return value;
  }

  static content.Artwork put((String, String) key, content.Artwork artwork) {
    final existing = get(key);
    if (existing != null) return existing;
    if (artwork.bytes.length > _maxBytes) return artwork;
    _entries[key] = artwork;
    _bytes += artwork.bytes.length;
    while (_bytes > _maxBytes || _entries.length > _maxEntries) {
      _bytes -= _entries.remove(_entries.keys.first)!.bytes.length;
    }
    return artwork;
  }

  static _ArtworkRequest acquire((String, String) key, String track) {
    final request = _pending.putIfAbsent(
      key,
      () => _ArtworkRequest(key, track),
    );
    request.users++;
    return request;
  }
}

/// Concurrent surfaces showing the same cover share one bridge read. Leaving
/// one surface must not cancel a read that another still needs.
class _ArtworkRequest {
  _ArtworkRequest(this.key, String track) {
    future = _read(track);
  }
  final (String, String) key;
  late final Future<content.Artwork?> future;
  auth.Operation? _operation;
  int users = 0;
  bool _abandoned = false;

  Future<content.Artwork?> _read(String track) async {
    try {
      final operation = await auth.Operation.newInstance();
      if (_abandoned) {
        await operation.cancel();
        return null;
      }
      _operation = operation;
      final artwork = await content.artwork(
        sessionId: key.$1,
        trackId: track,
        operation: operation,
      );
      if (_abandoned || artwork == null || artwork.digest != key.$2)
        return null;
      return _ArtworkCache.put(key, artwork);
    } finally {
      _operation = null;
      if (identical(_ArtworkCache._pending[key], this)) {
        _ArtworkCache._pending.remove(key);
      }
    }
  }

  void release() {
    if (--users != 0) return;
    _abandoned = true;
    if (identical(_ArtworkCache._pending[key], this)) {
      _ArtworkCache._pending.remove(key);
    }
    unawaited(_operation?.cancel().catchError((Object _) {}));
  }
}

class MusicArtwork extends StatefulWidget {
  const MusicArtwork({
    super.key,
    required this.sessionId,
    required this.trackId,
    this.digest,
    this.size = 48,
    this.round = false,
    this.paletteBrightness,
    this.onColorScheme,
  });
  final String sessionId;
  final String? trackId;
  final String? digest;
  final double size;
  final bool round;
  final Brightness? paletteBrightness;
  final ValueChanged<ColorScheme>? onColorScheme;
  @override
  State<MusicArtwork> createState() => _MusicArtworkState();
}

class _MusicArtworkState extends State<MusicArtwork> {
  _ArtworkRequest? _request;
  Future<content.Artwork?>? _image;
  int _generation = 0;
  int _paletteGeneration = 0;
  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(MusicArtwork old) {
    super.didUpdateWidget(old);
    if (old.sessionId != widget.sessionId ||
        old.trackId != widget.trackId ||
        old.digest != widget.digest)
      _load();
    else if (old.paletteBrightness != widget.paletteBrightness ||
        (old.onColorScheme == null && widget.onColorScheme != null)) {
      _extractPalette();
    }
  }

  void _load() {
    _generation++;
    _request?.release();
    _request = null;
    final session = widget.sessionId;
    final track = widget.trackId;
    final digest = widget.digest;
    if (track == null || digest == null) {
      _image = null;
    } else {
      final key = (session, digest);
      final cached = _ArtworkCache.get(key);
      if (cached != null) {
        _image = Future.value(cached);
      } else {
        _request = _ArtworkCache.acquire(key, track);
        _image = _request!.future;
      }
    }
    _extractPalette();
  }

  void _extractPalette() {
    final paletteGeneration = ++_paletteGeneration;
    final image = _image;
    final brightness = widget.paletteBrightness;
    if (image == null || brightness == null || widget.onColorScheme == null) {
      return;
    }
    unawaited(() async {
      try {
        final artwork = await image;
        if (artwork == null ||
            !mounted ||
            paletteGeneration != _paletteGeneration)
          return;
        final scheme = await ColorScheme.fromImageProvider(
          provider: ResizeImage(
            MemoryImage(artwork.bytes),
            width: 128,
            height: 128,
            policy: ResizeImagePolicy.fit,
          ),
          brightness: brightness,
        );
        if (mounted && paletteGeneration == _paletteGeneration) {
          widget.onColorScheme?.call(scheme);
        }
      } catch (_) {
        // An unavailable cover is already handled by the fallback widget.
      }
    }());
  }

  @override
  void dispose() {
    _generation++;
    _paletteGeneration++;
    _request?.release();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: widget.size,
    child: ClipRRect(
      borderRadius: BorderRadius.circular(widget.round ? widget.size : 4),
      child: FutureBuilder<content.Artwork?>(
        key: ValueKey(_generation),
        future: _image,
        builder: (context, snapshot) {
          final artwork = snapshot.data;
          if (artwork != null) {
            final pixels =
                (widget.size * MediaQuery.devicePixelRatioOf(context))
                    .ceil()
                    .clamp(64, 1200);
            return Image(
              image: ResizeImage(
                MemoryImage(artwork.bytes),
                width: pixels,
                height: pixels,
                policy: ResizeImagePolicy.fit,
              ),
              fit: BoxFit.cover,
              excludeFromSemantics: true,
              errorBuilder: (_, _, _) => _fallback(context),
            );
          }
          return _fallback(context);
        },
      ),
    ),
  );
  Widget _fallback(BuildContext context) => ColoredBox(
    color: Theme.of(context).colorScheme.surfaceContainerHighest,
    child: Icon(
      widget.round ? Icons.person_outline : Icons.music_note_rounded,
      size: widget.size * .38,
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    ),
  );
}
