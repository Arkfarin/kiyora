import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_lyric/flutter_lyric.dart' as timeline;
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:file_selector/file_selector.dart';

import '../../core/theme/kiyora_theme.dart';
import '../../core/theme/kiyora_motion.dart';
import '../../core/bridge/generated/api/auth.dart' as auth;
import '../../core/bridge/generated/api/content.dart' as content;
import '../../core/bridge/generated/api.dart' as api;
import '../../core/bridge/generated/api/music_intelligence.dart'
    as intelligence;
import '../../core/state/backend_controller.dart';
import '../../core/state/music_data_preferences.dart';
import '../../core/state/music_network_policy.dart';
import '../../core/state/lyrics_cache.dart';
import '../player/player.dart';

class LyricsView extends StatefulWidget {
  const LyricsView({
    super.key,
    required this.backend,
    this.transport = false,
    this.embedded = false,
    this.musicData = const MusicDataPreferences(),
    this.cacheDirectory,
  });
  final BackendController backend;
  final bool transport;

  /// Fits inside the artwork slot of the player; uses the same source,
  /// synchronized seeking and follow-scroll behavior as the full panel.
  final bool embedded;
  final MusicDataPreferences musicData;
  final String? cacheDirectory;
  @override
  State<LyricsView> createState() => _LyricsViewState();
}

class _LyricsViewState extends State<LyricsView> {
  final _scroll = ItemScrollController();
  final _timeline = timeline.LyricController();
  final _rowIndices = Map<timeline.LyricLine, int>.identity();
  auth.Operation? _operation;
  content.Lyrics? _lyrics;
  Object? _error;
  String? _track;
  String? _session;
  int _active = -1;
  int _generation = 0;
  int _followRevision = 0;
  bool _loading = false;
  bool _readingEmbedded = false;
  bool _follow = true;
  bool _lookingExternal = false;
  List<intelligence.ExternalLyricsCandidate> _candidates = [];
  String? _externalError;
  String? _source;
  String? _rawText;
  String _rawFormat = 'lrc';
  CachedLyrics? _stored;
  int _offsetMs = 0;

  LyricsCacheStore? get _cacheStore {
    final root = widget.cacheDirectory;
    final profile = widget.backend.session?.profileId;
    final session = widget.backend.session?.sessionId;
    if (root == null || profile == null || session == null) return null;
    return LyricsCacheStore(
      directory: root,
      profileId: profile,
      sessionId: session,
    );
  }

  @override
  void initState() {
    super.initState();
    widget.backend.playback.addListener(_tick);
    widget.backend.addListener(_sessionChanged);
    widget.backend.libraryRevision.addListener(_reload);
    _session = widget.backend.session?.sessionId;
    _tick();
  }

  @override
  void didUpdateWidget(covariant LyricsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final backendChanged = oldWidget.backend != widget.backend;
    if (backendChanged) {
      oldWidget.backend.playback.removeListener(_tick);
      oldWidget.backend.removeListener(_sessionChanged);
      oldWidget.backend.libraryRevision.removeListener(_reload);
      widget.backend.playback.addListener(_tick);
      widget.backend.addListener(_sessionChanged);
      widget.backend.libraryRevision.addListener(_reload);
    }
    if (backendChanged ||
        oldWidget.musicData != widget.musicData ||
        oldWidget.cacheDirectory != widget.cacheDirectory) {
      // A privacy policy update invalidates an in-flight external lookup even
      // when the track and backend remain unchanged.
      _track = playbackTrackId(widget.backend.playback.value);
      _session = widget.backend.session?.sessionId;
      _load();
    }
  }

  void _reload() {
    _session = widget.backend.session?.sessionId;
    _track = playbackTrackId(widget.backend.playback.value);
    _load();
  }

  void _sessionChanged() {
    final session = widget.backend.session?.sessionId;
    if (session == _session) return;
    _session = session;
    _reload();
  }

  void _applyLyrics(
    content.Lyrics? lyrics, {
    String? source,
    CachedLyrics? stored,
    String? rawText,
    String rawFormat = 'lrc',
  }) {
    if (!mounted) return;
    ++_followRevision;
    final offset = stored?.offsetMs ?? 0;
    setState(() {
      _lyrics = lyrics;
      _source = source;
      _stored = stored;
      _rawText = rawText;
      _rawFormat = rawFormat;
      _offsetMs = offset;
      _active = -1;
    });
    _loadTimeline(lyrics?.lines ?? []);
    _tick();
  }

  Duration _cueTime(BigInt time) =>
      Duration(milliseconds: (time.toInt() + _offsetMs).clamp(0, 0x7FFFFFFF));

  void _loadTimeline(List<content.LyricLine> rows) {
    // Only timed rows participate. Preserve plain rows in the accessible
    // Flutter list, and keep Rust's parsed LRC and persisted user offset.
    _rowIndices.clear();
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final start = row.startMs;
      if (start == null) continue;
      final cue = timeline.LyricLine(
        start: _cueTime(start),
        end: row.endMs == null ? null : _cueTime(row.endMs!),
        text: row.text,
      );
      _rowIndices[cue] = i;
    }
    if (_rowIndices.isEmpty) {
      _timeline.clear();
    } else {
      _timeline.loadDocument(
        timeline.LyricDocument(lines: _rowIndices.keys.toList()),
      );
    }
  }

  bool _needsSynchronizedLyrics(content.Lyrics? lyrics) =>
      lyrics == null ||
      (widget.musicData.syncedLyrics &&
          lyrics.lines.every((line) => line.startMs == null));

  bool _current(int generation, String track, String session) =>
      mounted &&
      _generation == generation &&
      _track == track &&
      widget.backend.session?.sessionId == session;

  Future<void> _loadExternalCache({required int generation}) async {
    final track = _track;
    final session = widget.backend.session?.sessionId;
    if (track == null || session == null) return;
    try {
      final cache = await _cacheStore?.read(track, includeExpired: true);
      if (cache == null || cache.userOverride || cache.text.isEmpty) return;
      final parsed = await content.parseLyrics(
        text: cache.text,
        format: cache.format,
      );
      if (_current(generation, track, session)) {
        _applyLyrics(
          parsed,
          source: cache.source,
          stored: cache,
          rawText: cache.text,
          rawFormat: cache.format,
        );
      }
    } catch (_) {
      // A corrupt or stale external cache does not invalidate the original.
    }
  }

  Future<void> _fetchExternal({
    required int generation,
    required bool manually,
  }) async {
    final track = _track;
    final session = widget.backend.session?.sessionId;
    if (track == null || session == null || _lookingExternal) return;
    if (!_current(generation, track, session)) return;
    if (_stored?.userOverride == true) {
      if (manually)
        setState(
          () => _externalError = 'Ваш текст защищён. Сначала верните оригинальный текст, чтобы выбрать другой вариант.',
        );
      return;
    }
    setState(() {
      _lookingExternal = true;
      _externalError = null;
      _candidates = [];
    });
    try {
      if (!manually) {
        try {
          final stored = await _cacheStore?.read(track, includeExpired: true);
          if (stored != null &&
              !stored.userOverride &&
              stored.text.isNotEmpty) {
            final parsed = await content.parseLyrics(
              text: stored.text,
              format: stored.format,
            );
            if (!_current(generation, track, session)) return;
            if ((stored.format == 'lrc' && widget.musicData.syncedLyrics) ||
                (_lyrics?.lines.isEmpty ?? true)) {
              _applyLyrics(
                parsed,
                source: stored.source,
                stored: stored,
                rawText: stored.text,
                rawFormat: stored.format,
              );
            }
            if (DateTime.now().difference(stored.fetchedAt) <=
                LyricsCacheStore.providerTtl) {
              return;
            }
          }
        } catch (_) {
          // The on-demand lookup can still repair unreadable cache entries.
        }
      }
      if (!widget.musicData.providerEnabled(MusicDataProvider.lrclib)) {
        if (manually && mounted) {
          setState(
            () => _externalError =
                'LRCLIB отключён в настройках музыкальных данных.',
          );
        }
        return;
      }
      final allowed = await MusicNetworkPolicy.allowsExternalLookup(
        widget.musicData,
        explicitRequest: manually,
      );
      if (!_current(generation, track, session)) return;
      if (!allowed) {
        if (manually) {
          setState(
            () => _externalError = 'Внешний поиск недоступен через эту сеть. Проверьте настройки мобильного интернета.',
          );
        }
        return;
      }
      // The provider is configured independently of automatic search. Manual
      // requests must never change the application's durable privacy policy.
      final status = await intelligence.musicIntelligenceStatus(
        sessionId: session,
      );
      if (!_current(generation, track, session)) return;
      if (!status.settings.lrclib) {
        if (manually) {
          setState(
            () => _externalError = 'LRCLIB ещё не подключён. Проверьте настройки музыкальных данных.',
          );
        }
        return;
      }
      if (!_current(generation, track, session)) return;
      if (manually) {
        final candidates = await intelligence.lookupExternalLyricsCandidates(
          sessionId: session,
          trackId: track,
          priority: intelligence.LookupPriority.current,
        );
        if (!_current(generation, track, session)) return;
        setState(() {
          _candidates = candidates.take(8).toList(growable: false);
          if (_candidates.isEmpty)
            _externalError =
                'Подходящие варианты не найдены. Существующий текст сохранён.';
        });
        return;
      }
      final external = await intelligence.lookupExternalLyrics(
        sessionId: session,
        trackId: track,
        priority: intelligence.LookupPriority.current,
      );
      if (!_current(generation, track, session)) return;
      await _acceptExternal(
        external,
        generation: generation,
        track: track,
        session: session,
        manually: false,
      );
    } catch (_) {
      if (_current(generation, track, session) && manually) {
        setState(
          () => _externalError =
              'Сервис текста временно недоступен. Попробуйте позже.',
        );
      }
    } finally {
      if (_current(generation, track, session))
        setState(() => _lookingExternal = false);
    }
  }

  Future<void> _acceptExternal(
    intelligence.ExternalLyrics? external, {
    required int generation,
    required String track,
    required String session,
    required bool manually,
  }) async {
    if (!_current(generation, track, session)) return;
    if (_stored?.userOverride == true) {
      if (manually)
        setState(
          () => _externalError = 'Ваш текст защищён. Сначала верните оригинальный текст, чтобы выбрать другой вариант.',
        );
      return;
    }
    try {
      final synced = external?.synced?.trim();
      final plain = external?.plain?.trim();
      final desired =
          ((widget.musicData.syncedLyrics || manually) &&
              synced?.isNotEmpty == true)
          ? synced
          : (manually || (_lyrics?.lines.isEmpty ?? true))
          ? (plain?.isNotEmpty == true
                ? plain
                : (widget.musicData.syncedLyrics ? synced : null))
          : null;
      if (desired == null || desired.isEmpty) {
        if (manually) {
          setState(
            () => _externalError =
                'Подходящий текст не найден. Существующий текст сохранён.',
          );
        }
        return;
      }
      final format = desired == synced ? 'lrc' : 'plain';
      final parsed = await content.parseLyrics(text: desired, format: format);
      if (!_current(generation, track, session)) return;
      if (parsed.lines.isEmpty ||
          (format == 'lrc' &&
              !parsed.lines.any((line) => line.startMs != null))) {
        if (manually)
          setState(
            () => _externalError =
                'Вариант не содержит пригодного текста или таймингов.',
          );
        return;
      }
      final cache = CachedLyrics(
        format: format,
        text: desired,
        source: external!.source.provider,
        fetchedAt: DateTime.now(),
        sourceUrl: external.source.url,
        attribution: external.source.attribution,
        license: external.source.license,
      );
      // A user edit can occur while the request or parser is running. The
      // cache write checks that priority again inside its serialized edit.
      final store = _cacheStore;
      try {
        if (store != null &&
            !await store.putExternalIfUnmodified(track, cache)) {
          if (_current(generation, track, session))
            await _load(skipExternal: true);
          return;
        }
      } catch (_) {
        // A read-only settings directory must not hide already fetched lyrics.
      }
      if (!_current(generation, track, session)) return;
      _applyLyrics(
        parsed,
        source: cache.source,
        stored: cache,
        rawText: desired,
        rawFormat: format,
      );
      if (manually) setState(() => _candidates = []);
    } catch (_) {
      if (_current(generation, track, session) && manually) {
        setState(
          () => _externalError =
              'Сервис текста временно недоступен. Попробуйте позже.',
        );
      }
    } finally {
      if (_current(generation, track, session)) {
        setState(() => _lookingExternal = false);
      }
    }
  }

  Future<void> _openExternalSearch() =>
      _fetchExternal(generation: _generation, manually: true);

  Future<void> _chooseCandidate(
    intelligence.ExternalLyricsCandidate candidate,
  ) async {
    final track = _track;
    final session = widget.backend.session?.sessionId;
    if (track == null ||
        session == null ||
        _lookingExternal ||
        !_candidates.contains(candidate))
      return;
    final generation = _generation;
    setState(() {
      _lookingExternal = true;
      _externalError = null;
    });
    try {
      await _acceptExternal(
        candidate.lyrics,
        generation: generation,
        track: track,
        session: session,
        manually: true,
      );
    } finally {
      if (_current(generation, track, session))
        setState(() => _lookingExternal = false);
    }
  }

  String _editableText() {
    if (_rawText != null) return _rawText!;
    final lines = _lyrics?.lines ?? [];
    if (lines.every((line) => line.startMs == null)) {
      return lines.map((line) => line.text).join('\n');
    }
    String timing(BigInt time) {
      final ms = time.toInt();
      final minutes = ms ~/ 60000;
      final seconds = ms ~/ 1000 % 60;
      final cents = ms ~/ 10 % 100;
      return '[${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}.${cents.toString().padLeft(2, '0')}]';
    }

    return lines
        .map(
          (line) =>
              '${line.startMs == null ? '' : timing(line.startMs!)}${line.text}',
        )
        .join('\n');
  }

  Future<void> _setCustom(String raw, String format, {int? offset}) async {
    final track = _track;
    final session = widget.backend.session?.sessionId;
    // Editing is an explicit new revision. Cancel any stale external result
    // before the parser or filesystem yields to the event loop.
    final generation = ++_generation;
    if (mounted) {
      setState(() {
        _lookingExternal = false;
        _candidates = [];
        _loading = false;
      });
    }
    if (track == null ||
        session == null ||
        utf8.encode(raw).length > 128 * 1024) {
      if (mounted)
        setState(
          () => _externalError = 'Текст превышает допустимый размер (128 КиБ).',
        );
      return;
    }
    try {
      final parsed = await content.parseLyrics(text: raw, format: format);
      if (!_current(generation, track, session)) return;
      final cached = CachedLyrics(
        format: format,
        text: raw,
        source: 'Ваш текст',
        fetchedAt: DateTime.now(),
        userOverride: true,
        offsetMs: offset ?? _offsetMs,
      );
      await _cacheStore?.put(track, cached);
      if (!_current(generation, track, session)) return;
      _applyLyrics(
        parsed,
        source: cached.source,
        stored: cached,
        rawText: raw,
        rawFormat: format,
      );
      setState(() => _externalError = null);
    } catch (_) {
      if (_current(generation, track, session)) {
        setState(
          () => _externalError =
              'Не удалось обработать текст или сохранить изменение.',
        );
      }
    }
  }

  Future<void> _importLrc() async {
    try {
      final selected = await openFile(
        acceptedTypeGroups: [
          const XTypeGroup(label: 'Текст песни', extensions: ['lrc', 'txt']),
        ],
      );
      if (selected == null) return;
      final file = File(selected.path);
      if (await file.length() > 128 * 1024) {
        if (mounted)
          setState(
            () => _externalError = 'Максимальный размер файла — 128 КиБ.',
          );
        return;
      }
      final text = await file.readAsString();
      await _setCustom(
        text,
        selected.name.toLowerCase().endsWith('.lrc') ? 'lrc' : 'plain',
      );
    } catch (_) {
      if (mounted)
        setState(() => _externalError = 'Не удалось прочитать выбранный файл.');
    }
  }

  Future<void> _editText() async {
    final source = _editableText();
    final controller = TextEditingController(text: source);
    try {
      final updated = await showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Редактировать текст'),
          content: SizedBox(
            width: 640,
            child: TextField(
              controller: controller,
              minLines: 9,
              maxLines: 18,
              decoration: const InputDecoration(
                hintText: 'Вставьте LRC с таймингами или обычный текст',
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Отмена'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, controller.text),
              child: const Text('Сохранить'),
            ),
          ],
        ),
      );
      if (updated == null || !mounted) return;
      final format =
          RegExp(
            r'^\[\d{2,}:\d\d[.:]\d{1,3}\]',
            multiLine: true,
          ).hasMatch(updated)
          ? 'lrc'
          : 'plain';
      await _setCustom(updated, format);
    } finally {
      controller.dispose();
    }
  }

  Future<void> _adjustOffset() async {
    if (_lyrics == null || !_lyrics!.lines.any((line) => line.startMs != null))
      return;
    var selected = _offsetMs.toDouble().clamp(-10000.0, 10000.0).toDouble();
    final result = await showDialog<int>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('Смещение таймингов'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('${selected.toInt() > 0 ? '+' : ''}${selected.toInt()} мс'),
              Slider(
                value: selected,
                min: -10000,
                max: 10000,
                divisions: 200,
                onChanged: (value) => setDialogState(() => selected = value),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Отмена'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, selected.toInt()),
              child: const Text('Применить'),
            ),
          ],
        ),
      ),
    );
    if (result != null && mounted) {
      await _setCustom(
        _editableText(),
        _rawText != null
            ? _rawFormat
            : (_lyrics!.lines.any((line) => line.startMs != null)
                  ? 'lrc'
                  : 'plain'),
        offset: result,
      );
    }
  }

  Future<void> _restoreOriginal() async {
    final track = _track;
    final session = widget.backend.session?.sessionId;
    final generation = ++_generation;
    if (track == null || session == null) return;
    try {
      await _cacheStore?.remove(track);
      if (_current(generation, track, session)) {
        await _load(skipExternal: true);
      }
    } catch (_) {
      if (_current(generation, track, session))
        setState(
          () => _externalError = 'Не удалось вернуть оригинальный текст.',
        );
    }
  }

  @override
  void dispose() {
    _generation++;
    widget.backend.playback.removeListener(_tick);
    widget.backend.removeListener(_sessionChanged);
    widget.backend.libraryRevision.removeListener(_reload);
    unawaited(_operation?.cancel());
    _timeline.dispose();
    super.dispose();
  }

  void _tick() {
    final id = playbackTrackId(widget.backend.playback.value);
    if (id != _track) {
      _track = id;
      _load();
      return;
    }
    if (_rowIndices.isEmpty) return;
    final position = Duration(
      milliseconds: playbackTime(widget.backend.playback.value).$1,
    );
    _timeline.setPosition(position);
    final cue = _timeline.activeLine;
    // The package selects the latest start. Honor explicit end times from
    // the Rust model too, so a silent gap doesn't keep a lyric highlighted.
    final end = cue?.end;
    final next = cue == null || (end != null && position >= end)
        ? -1
        : _rowIndices[cue]!;
    if (next == _active) return;
    setState(() => _active = next);
    _followActive();
  }

  Future<void> _load({
    bool readEmbedded = false,
    bool skipExternal = false,
  }) async {
    final generation = ++_generation;
    ++_followRevision;
    final previous = _operation;
    _operation = null;
    _loadTimeline(const []);
    // Clear stale lines immediately; a slow cancellation must not leave the
    // previous song's text visible or seekable on the new song.
    setState(() {
      _lyrics = null;
      _error = null;
      _active = -1;
      _loading = _track != null;
      _readingEmbedded = readEmbedded;
      _follow = true;
      _source = null;
      _stored = null;
      _rawText = null;
      _externalError = null;
      _lookingExternal = false;
      _candidates = [];
      _offsetMs = 0;
    });
    final track = _track;
    final sessionId = widget.backend.session?.sessionId;
    await previous?.cancel();
    if (!mounted || generation != _generation) return;
    if (track == null || sessionId == null) {
      setState(() => _loading = false);
      return;
    }
    try {
      if (!readEmbedded) {
        final custom = await _cacheStore?.read(track, includeExpired: true);
        if (custom?.userOverride == true &&
            generation == _generation &&
            mounted) {
          final parsed = await content.parseLyrics(
            text: custom!.text,
            format: custom.format,
          );
          if (!mounted || generation != _generation) return;
          _applyLyrics(
            parsed,
            source: custom.source,
            stored: custom,
            rawText: custom.text,
            rawFormat: custom.format,
          );
          return;
        }
      }
      final operation = await auth.Operation.newInstance();
      if (!mounted || generation != _generation) {
        await operation.cancel();
        return;
      }
      _operation = operation;
      final read = readEmbedded ? content.embeddedLyrics : content.lyrics;
      final lyrics = await read(
        sessionId: sessionId,
        trackId: track,
        operation: operation,
      );
      if (!mounted || generation != _generation) return;
      _applyLyrics(
        lyrics,
        source: readEmbedded ? 'Теги аудиофайла' : 'Медиатека KIYORA',
      );
      if (!readEmbedded &&
          !skipExternal &&
          _needsSynchronizedLyrics(lyrics) &&
          widget.musicData.autoLyrics) {
        unawaited(_fetchExternal(generation: generation, manually: false));
      } else if (!readEmbedded && lyrics == null) {
        unawaited(_loadExternalCache(generation: generation));
      }
    } catch (e) {
      if (mounted && generation == _generation) setState(() => _error = e);
    } finally {
      if (mounted && generation == _generation)
        setState(() => _loading = false);
    }
  }

  void _followActive() {
    if (!_follow || _active < 0) return;
    final revision = ++_followRevision;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          revision != _followRevision ||
          !_scroll.isAttached ||
          !_follow ||
          _active < 0)
        return;
      final motion = KiyoraMotion.of(context);
      final duration = motion.duration(context, KiyoraMotionRole.sharedAxis);
      if (duration == Duration.zero) {
        _scroll.jumpTo(index: _active, alignment: .3);
      } else {
        _scroll.scrollTo(
          index: _active,
          alignment: .3,
          duration: duration,
          curve: motion.curve(KiyoraMotionRole.sharedAxis),
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final lines = _lyrics?.lines ?? [];
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: KiyoraMetrics.space16,
            vertical: KiyoraMetrics.space4,
          ),
          child: Row(
            children: [
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text(
                    'Текст песни',
                    style: widget.embedded
                        ? Theme.of(context).textTheme.titleMedium
                        : Theme.of(context).textTheme.titleLarge,
                  ),
                ),
              ),
              if (!_follow && _active >= 0)
                IconButton(
                  tooltip: 'К текущей строке',
                  icon: const Icon(Icons.my_location),
                  onPressed: () {
                    setState(() => _follow = true);
                    _followActive();
                  },
                ),
              if (_track != null)
                PopupMenuButton<String>(
                  tooltip: 'Действия с текстом песни',
                  icon: const Icon(Icons.more_vert),
                  onSelected: (value) {
                    switch (value) {
                      case 'find':
                        unawaited(_openExternalSearch());
                      case 'import':
                        unawaited(_importLrc());
                      case 'edit':
                        unawaited(_editText());
                      case 'offset':
                        unawaited(_adjustOffset());
                      case 'restore':
                        unawaited(_restoreOriginal());
                    }
                  },
                  itemBuilder: (_) => [
                    const PopupMenuItem(
                      value: 'find',
                      child: Text('Найти синхронизированный текст'),
                    ),
                    const PopupMenuItem(
                      value: 'import',
                      child: Text('Импортировать LRC'),
                    ),
                    const PopupMenuItem(
                      value: 'edit',
                      child: Text('Редактировать текст'),
                    ),
                    if (_lyrics?.lines.any((line) => line.startMs != null) ==
                        true)
                      const PopupMenuItem(
                        value: 'offset',
                        child: Text('Смещение таймингов'),
                      ),
                    if (_stored != null)
                      const PopupMenuItem(
                        value: 'restore',
                        child: Text('Вернуть оригинальный текст'),
                      ),
                  ],
                ),
            ],
          ),
        ),
        if (_loading || _lookingExternal) const LinearProgressIndicator(),
        if (_candidates.isNotEmpty)
          Flexible(
            child: ListView(
              shrinkWrap: true,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              children: [
                Row(
                  children: [
                    const Expanded(child: Text('Выберите вариант LRCLIB')),
                    IconButton(
                      tooltip: 'Закрыть варианты',
                      onPressed: _lookingExternal
                          ? null
                          : () => setState(() => _candidates = []),
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
                for (final candidate in _candidates)
                  ListTile(
                    title: Text(candidate.title),
                    subtitle: Text(
                      [
                        candidate.artist,
                        if (candidate.album != null) candidate.album!,
                        '${candidate.durationMs.toInt() ~/ 60000}:${(candidate.durationMs.toInt() ~/ 1000 % 60).toString().padLeft(2, '0')}',
                        candidate.lyrics.synced?.trim().isNotEmpty == true
                            ? 'С таймингами'
                            : 'Без таймингов',
                        'LRCLIB #${candidate.id}',
                      ].join(' · '),
                    ),
                    trailing: const Icon(Icons.check_circle_outline),
                    onTap: _lookingExternal
                        ? null
                        : () => _chooseCandidate(candidate),
                  ),
              ],
            ),
          ),
        if (_source != null && (_lyrics?.lines.isNotEmpty ?? false))
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: KiyoraMetrics.space16,
            ),
            child: Text(
              'Источник текста: $_source${_stored?.license != null ? ' · ${_stored!.license}' : ''}',
              style: Theme.of(context).textTheme.bodySmall,
              maxLines: widget.embedded ? 2 : null,
              overflow: widget.embedded ? TextOverflow.ellipsis : null,
            ),
          ),
        if (_externalError != null)
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: KiyoraMetrics.space16,
              vertical: KiyoraMetrics.space8,
            ),
            child: Text(
              _externalError!,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: Theme.of(context).colorScheme.error),
            ),
          ),
        if (_readingEmbedded && lines.isNotEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 24),
            child: Text('Оригинальный текст из тегов аудиофайла'),
          ),
        Expanded(
          child: _error != null
              ? Center(
                  child: TextButton(
                    onPressed: () => _load(readEmbedded: _readingEmbedded),
                    child: const Text('Не удалось загрузить текст. Повторить'),
                  ),
                )
              : lines.isEmpty
              ? Center(
                  // Inline artwork slots can be short in landscape or with
                  // enlarged text. Keep recovery actions reachable by scroll.
                  child: SingleChildScrollView(
                    child: Padding(
                      padding: const EdgeInsets.all(KiyoraMetrics.space24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            _loading
                                ? 'Загружаем текст…'
                                : _track == null
                                ? 'Включите композицию, чтобы увидеть текст'
                                : _readingEmbedded
                                ? 'В аудиофайле тоже нет текста'
                                : 'Для этой композиции пока нет текста',
                            textAlign: TextAlign.center,
                          ),
                          if (!_loading &&
                              _track != null &&
                              !_readingEmbedded) ...[
                            const SizedBox(height: KiyoraMetrics.space16),
                            FilledButton.icon(
                              onPressed: _lookingExternal
                                  ? null
                                  : _openExternalSearch,
                              icon: const Icon(Icons.travel_explore_outlined),
                              label: const Text('Найти текст автоматически'),
                            ),
                            const SizedBox(height: KiyoraMetrics.space16),
                            OutlinedButton.icon(
                              onPressed: () => _load(readEmbedded: true),
                              icon: const Icon(Icons.audio_file_outlined),
                              label: const Text('Проверить текст в аудиофайле'),
                            ),
                            const SizedBox(height: KiyoraMetrics.space8),
                            Text(
                              'При необходимости загрузим аудиофайл из Telegram.',
                              textAlign: TextAlign.center,
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                )
              : NotificationListener<UserScrollNotification>(
                  onNotification: (notification) {
                    if (notification.direction != ScrollDirection.idle &&
                        _follow)
                      setState(() => _follow = false);
                    return false;
                  },
                  child: ScrollablePositionedList.builder(
                    itemScrollController: _scroll,
                    padding: const EdgeInsets.fromLTRB(
                      KiyoraMetrics.space16,
                      KiyoraMetrics.space12,
                      KiyoraMetrics.space16,
                      KiyoraMetrics.space48,
                    ),
                    itemCount: lines.length,
                    itemBuilder: (context, i) => Semantics(
                      selected: i == _active,
                      child: InkWell(
                        onTap: lines[i].startMs == null
                            ? null
                            : () {
                                setState(() => _follow = true);
                                widget.backend.transport(
                                  api.Transport.seek(
                                    milliseconds: BigInt.from(
                                      _cueTime(lines[i].startMs!)
                                          .inMilliseconds,
                                    ),
                                  ),
                                );
                              },
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(
                            minHeight: KiyoraMetrics.interactiveTarget,
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              vertical: KiyoraMetrics.space12,
                            ),
                            child: AnimatedDefaultTextStyle(
                              duration: KiyoraMotion.of(
                                context,
                              ).duration(context, KiyoraMotionRole.textChange),
                              style:
                                  (widget.embedded
                                          ? Theme.of(context)
                                                .textTheme
                                                .titleMedium!
                                          : Theme.of(context)
                                                .textTheme
                                                .titleLarge!)
                                      .copyWith(
                                        fontWeight: FontWeight.w700,
                                        height: 1.4,
                                        color:
                                            i == _active ||
                                                lines[i].startMs == null
                                            ? Theme.of(context)
                                                  .colorScheme
                                                  .onSurface
                                            : Theme.of(context)
                                                  .colorScheme
                                                  .onSurfaceVariant,
                                      ),
                              child: Text(lines[i].text),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
        ),
        if (widget.transport) ...[
          PlaybackProgress(backend: widget.backend),
          TransportControls(backend: widget.backend),
        ],
      ],
    );
  }
}
