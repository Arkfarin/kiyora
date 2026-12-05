import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../bridge/generated/api/auth.dart' as auth;
import '../bridge/generated/api/content.dart' as content;

// Keep only small metadata references. Pixels are decoded from immutable,
// profile-scoped, size-specific files; the original bytes never cross FRB.
class _ArtworkCache {
  static const _maxEntries = 256;
  static const _maxActive = 4;
  static final _entries =
      LinkedHashMap<(String, String, int), content.ArtworkPath>();
  static final _pending = <(String, String, int), _ArtworkRequest>{};
  static final _queued = Queue<_ArtworkRequest>();
  static int _active = 0;

  static content.ArtworkPath? get((String, String, int) key) {
    final value = _entries.remove(key);
    if (value != null) _entries[key] = value;
    return value;
  }

  static content.ArtworkPath put(
    (String, String, int) key,
    content.ArtworkPath artwork,
  ) {
    final existing = get(key);
    if (existing != null) return existing;
    _entries[key] = artwork;
    while (_entries.length > _maxEntries) {
      _entries.remove(_entries.keys.first);
    }
    return artwork;
  }

  static void invalidate((String, String, int) key) => _entries.remove(key);

  static _ArtworkRequest acquire(
    (String, String, int) key,
    String track, {
    bool priority = false,
  }) {
    final request = _pending.putIfAbsent(
      key,
      () => _ArtworkRequest(key, track),
    );
    request.users++;
    if (!request.started && !_queued.contains(request)) {
      if (priority) {
        _queued.addFirst(request);
      } else {
        _queued.addLast(request);
      }
      _pump();
    }
    return request;
  }

  static void _pump() {
    while (_active < _maxActive && _queued.isNotEmpty) {
      final request = _queued.removeFirst();
      if (request.abandoned) continue;
      _active++;
      unawaited(
        request.start().whenComplete(() {
          _active--;
          _pump();
        }),
      );
    }
  }
}

/// Concurrent surfaces showing the same cover share one bridge read. Leaving
/// one surface must not cancel a read that another still needs.
class _ArtworkRequest {
  _ArtworkRequest(this.key, this.track);
  final (String, String, int) key;
  final String track;
  final Completer<content.ArtworkPath?> _result = Completer();
  Future<content.ArtworkPath?> get future => _result.future;
  auth.Operation? _operation;
  int users = 0;
  bool _abandoned = false;
  bool _started = false;
  bool get abandoned => _abandoned;
  bool get started => _started;

  Future<void> start() async {
    if (_abandoned) return;
    _started = true;
    try {
      _result.complete(await _read(track));
    } catch (e, stack) {
      _result.completeError(e, stack);
    }
  }

  Future<content.ArtworkPath?> _read(String track) async {
    try {
      final operation = await auth.Operation.newInstance();
      if (_abandoned) {
        await operation.cancel();
        return null;
      }
      _operation = operation;
      final artwork = await content.artworkPath(
        sessionId: key.$1,
        trackId: track,
        side: key.$3,
        operation: operation,
      );
      if (_abandoned ||
          artwork == null ||
          artwork.digest != key.$2 ||
          artwork.side != key.$3)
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
    if (!_started) {
      _ArtworkCache._queued.remove(this);
      _result.complete(null);
      return;
    }
    unawaited(_operation?.cancel().catchError((Object _) {}));
  }
}

/// Palette extraction is comparatively expensive and should happen once per
/// digest and brightness, even when the player is repeatedly opened.
class _PaletteCache {
  static const _maxEntries = 64;
  static final _entries =
      LinkedHashMap<(String, String, Brightness), ColorScheme>();
  static final _pending = <(String, String, Brightness), Future<ColorScheme>>{};

  static Future<ColorScheme> load(
    (String, String, Brightness) key,
    content.ArtworkPath artwork,
  ) {
    final cached = _entries.remove(key);
    if (cached != null) {
      _entries[key] = cached;
      return Future.value(cached);
    }
    return _pending.putIfAbsent(key, () async {
      try {
        final scheme = await ColorScheme.fromImageProvider(
          provider: ResizeImage(
            FileImage(File(artwork.path)),
            width: 128,
            height: 128,
            policy: ResizeImagePolicy.fit,
          ),
          brightness: key.$3,
        );
        _entries[key] = scheme;
        if (_entries.length > _maxEntries) _entries.remove(_entries.keys.first);
        return scheme;
      } finally {
        _pending.remove(key);
      }
    });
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
  Future<content.ArtworkPath?>? _image;
  content.ArtworkPath? _ready;
  double _devicePixelRatio = 1;
  bool _initialized = false;
  bool _retriedMissingFile = false;
  int _generation = 0;
  int _paletteGeneration = 0;
  @override
  void initState() {
    super.initState();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final ratio = MediaQuery.devicePixelRatioOf(context);
    if (!_initialized || ratio != _devicePixelRatio) {
      _initialized = true;
      _devicePixelRatio = ratio;
      _retriedMissingFile = false;
      _load();
    }
  }

  @override
  void didUpdateWidget(MusicArtwork old) {
    super.didUpdateWidget(old);
    if (old.sessionId != widget.sessionId ||
        old.trackId != widget.trackId ||
        old.digest != widget.digest ||
        old.size != widget.size) {
      _retriedMissingFile = false;
      _load();
    } else if (old.paletteBrightness != widget.paletteBrightness ||
        (old.onColorScheme == null && widget.onColorScheme != null)) {
      _extractPalette();
    }
  }

  int get _side {
    final pixels = (widget.size * _devicePixelRatio).ceil();
    for (final candidate in [64, 128, 256, 512, 1024]) {
      if (pixels <= candidate) return candidate;
    }
    return 1024;
  }

  void _load() {
    final generation = ++_generation;
    _request?.release();
    _request = null;
    final session = widget.sessionId;
    final track = widget.trackId;
    final digest = widget.digest;
    if (track == null || digest == null) {
      _image = null;
      _ready = null;
    } else {
      final key = (session, digest, _side);
      final cached = _ArtworkCache.get(key);
      if (cached != null) {
        _ready = cached;
        _image = Future.value(cached);
      } else {
        _ready = null;
        _request = _ArtworkCache.acquire(
          key,
          track,
          priority: widget.size >= 96,
        );
        _image = _request!.future;
        unawaited(
          _image!.then(
            (cover) {
              if (!mounted || generation != _generation) return;
              setState(() => _ready = cover);
            },
            onError: (Object _, StackTrace __) {
              if (!mounted || generation != _generation) return;
              setState(() => _ready = null);
            },
          ),
        );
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
        final scheme = await _PaletteCache.load((
          widget.sessionId,
          artwork.digest,
          brightness,
        ), artwork);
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
  Widget build(BuildContext context) {
    final artwork = _ready;
    return SizedBox.square(
      dimension: widget.size,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(widget.round ? widget.size : 4),
        child: artwork == null
            ? _fallback(context)
            : Image(
                image: ResizeImage(
                  FileImage(File(artwork.path)),
                  width: (widget.size * _devicePixelRatio).ceil(),
                  policy: ResizeImagePolicy.fit,
                ),
                fit: BoxFit.cover,
                excludeFromSemantics: true,
                errorBuilder: (_, _, _) {
                  if (!_retriedMissingFile) {
                    _retriedMissingFile = true;
                    final generation = _generation;
                    _ArtworkCache.invalidate((
                      widget.sessionId,
                      artwork.digest,
                      artwork.side,
                    ));
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (mounted && generation == _generation) {
                        _load();
                        setState(() {});
                      }
                    });
                  }
                  return _fallback(context);
                },
              ),
      ),
    );
  }

  Widget _fallback(BuildContext context) => ColoredBox(
    color: Theme.of(context).colorScheme.surfaceContainerHighest,
    child: Icon(
      widget.round ? Icons.person_outline : Icons.music_note_rounded,
      size: widget.size * .38,
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    ),
  );
}
