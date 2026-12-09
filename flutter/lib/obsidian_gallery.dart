import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:kiyora_ui/kiyora_ui.dart';
import 'package:material_ui/material_ui.dart';

/// Offline component preview. No Rust, profile, persistence, or network APIs.
void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(
    ObsidianGallery(
      initialLinuxDensity: Platform.isLinux || Platform.isWindows,
    ),
  );
  if (Platform.isLinux) {
    // The existing GTK runner waits for this signal before mapping its window.
    unawaited(_restoreGalleryWindow());
  }
}

Future<void> _restoreGalleryWindow() async {
  try {
    await const MethodChannel('io.github.arkfarin.kiyora/host')
        .invokeMethod<void>('restoreWindow', {
          'width': 1280,
          'height': 800,
          'maximized': false,
          'fullscreen': false,
          'minimized': false,
        });
  } on MissingPluginException {
    // Standalone Flutter shells need no host handshake.
  } on PlatformException catch (error) {
    debugPrint('Gallery window: ${error.code}');
  }
}

enum GalleryPage {
  library('Медиатека', Icons.library_music_outlined),
  player('Плеер', Icons.play_circle_outline_rounded),
  settings('Настройки', Icons.settings_outlined),
  details('О треке', Icons.info_outline_rounded),
  controls('Компоненты', Icons.widgets_outlined);

  const GalleryPage(this.label, this.icon);
  final String label;
  final IconData icon;
}

enum GalleryViewport {
  automatic('Размер окна', null),
  phone('Android · 393 × 852', Size(393, 852)),
  compact('Linux · 900 × 700', Size(900, 700)),
  desktop('Linux · 1280 × 800', Size(1280, 800));

  const GalleryViewport(this.label, this.size);
  final String label;
  final Size? size;
}

class ObsidianGallery extends StatefulWidget {
  const ObsidianGallery({
    super.key,
    this.initialPage = GalleryPage.library,
    this.initialBrightness = Brightness.dark,
    this.initialLinuxDensity = false,
    this.initialTextScale = 1,
    this.initialViewport = GalleryViewport.automatic,
    this.initialReducedMotion = false,
  });

  final GalleryPage initialPage;
  final Brightness initialBrightness;
  final bool initialLinuxDensity;
  final double initialTextScale;
  final GalleryViewport initialViewport;
  final bool initialReducedMotion;

  @override
  State<ObsidianGallery> createState() => _ObsidianGalleryState();
}

class _ObsidianGalleryState extends State<ObsidianGallery> {
  late GalleryPage _page = widget.initialPage;
  late Brightness _brightness = widget.initialBrightness;
  late bool _linux = widget.initialLinuxDensity;
  late double _scale = widget.initialTextScale;
  late GalleryViewport _viewport = widget.initialViewport;
  late bool _reduceMotion = widget.initialReducedMotion;
  KiyoraMotionIntensity _motion = KiyoraMotionIntensity.standard;

  bool _playing = false;
  bool _shuffle = false;
  bool _repeat = false;
  bool _repeatOne = false;
  bool _buffering = false;
  final _favorites = <int>{0};
  int _track = 0;
  double _progress = .36;
  double _volume = .72;
  bool _offline = true;
  bool _normalize = false;
  bool _crossfade = true;
  bool _waveform = true;
  bool _loading = false;
  bool _error = true;
  bool _selected = false;
  int _filter = 0;
  int _motionExample = 0;
  String _quality = 'lossless';
  String _notice = '';
  String _query = '';
  double _railWidth = 192;
  final _search = TextEditingController();
  final _field = TextEditingController(text: 'Ночной плейлист');

  static const _tracks = [
    ('После полуночи', 'Северный свет', 'Город без сна', 248),
    ('Медленная орбита', 'Lumen', 'Тихие сигналы', 213),
    ('Далеко отсюда', 'Северный свет', 'Город без сна', 292),
    ('Синий час', 'Mira', 'Ночной горизонт', 187),
  ];

  String get _title => _tracks[_track].$1;
  String get _artist => _tracks[_track].$2;
  String get _album => _tracks[_track].$3;
  int get _duration => _tracks[_track].$4;

  // Deterministic normalized amplitude fixture, for the visual demonstration
  // only; these values are not asserted to describe a real music file.
  static final _demoSamples = List<double>.unmodifiable(
    List.generate(
      144,
      (i) => (.15 + .8 * (math.sin(i * .37) * math.cos(i * .16)).abs()),
    ),
  );

  @override
  void dispose() {
    _search.dispose();
    _field.dispose();
    super.dispose();
  }

  void _go(GalleryPage page) {
    setState(() => _page = page);
  }

  void _say(String message) => setState(() => _notice = message);

  void _toggle() => setState(() => _playing = !_playing);

  void _changeTrack(int index) => setState(() {
    _track = index % _tracks.length;
    _progress = 0;
  });

  void _favorite() => setState(() {
    if (!_favorites.remove(_track)) _favorites.add(_track);
  });

  String _time(int seconds) =>
      '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';

  ThemeData _theme() {
    final base = kiyoraTheme(_brightness, motion: _motion);
    return base.copyWith(
      platform: _linux ? TargetPlatform.linux : TargetPlatform.android,
      extensions: [
        ...base.extensions.values,
        _linux ? ObsidianDensity.linux : ObsidianDensity.android,
      ],
    );
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    debugShowCheckedModeBanner: false,
    title: 'Obsidian · KIYORA UI',
    theme: _theme(),
    themeAnimationDuration: Duration.zero,
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        textScaler: TextScaler.linear(_scale),
        disableAnimations:
            _reduceMotion || MediaQuery.disableAnimationsOf(context),
      ),
      child: child!,
    ),
    home: RepaintBoundary(
      key: const ValueKey('gallery-surface'),
      child: Builder(builder: _shell),
    ),
  );

  Widget _shell(BuildContext context) {
    final theme = Theme.of(context);
    final colors = KiyoraColors.of(context);
    final size = _viewport.size;
    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: KiyoraMetrics.space16,
                vertical: KiyoraMetrics.space8,
              ),
              child: Row(
                spacing: KiyoraMetrics.space12,
                children: [
                  Icon(
                    Icons.layers_rounded,
                    color: theme.colorScheme.primary,
                    size: KiyoraMetrics.iconLarge,
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Obsidian', style: theme.textTheme.titleLarge),
                        Text(
                          _scale > 1.3
                              ? 'KIYORA UI'
                              : 'KIYORA UI · офлайн-галерея',
                          style: theme.textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                  KiyoraIconButton(
                    key: const ValueKey('gallery-preview-options'),
                    icon: Icons.tune_rounded,
                    tooltip: 'Параметры предпросмотра',
                    onPressed: () => _showPreviewOptions(context),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: ColoredBox(
                color: size == null ? colors.canvas : colors.background,
                child: size == null
                    ? _preview()
                    : FittedBox(
                        fit: BoxFit.contain,
                        alignment: Alignment.topCenter,
                        child: SizedBox(
                          width: size.width,
                          height: size.height,
                          child: MediaQuery(
                            data: MediaQuery.of(context).copyWith(
                              size: size,
                              padding: EdgeInsets.zero,
                              viewPadding: EdgeInsets.zero,
                              viewInsets: EdgeInsets.zero,
                            ),
                            child: _preview(),
                          ),
                        ),
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _preview() => Material(
    child: LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= KiyoraMetrics.mobileBreakpoint;
        final compact =
            constraints.maxWidth < KiyoraMetrics.compactDesktopBreakpoint;
        return ColoredBox(
          color: KiyoraColors.of(context).canvas,
          child: wide
              ? Row(
                  children: [
                    SizedBox(
                      width: compact
                          ? KiyoraMetrics.sidebarCompactWidth
                          : _railWidth.clamp(156, constraints.maxWidth * .3),
                      child: _sidebar(context, compact: compact),
                    ),
                    if (!compact)
                      KiyoraResizeHandle(
                        key: const ValueKey('gallery-resize'),
                        onDrag: (delta) => setState(
                          () =>
                              _railWidth = (_railWidth + delta).clamp(156, 260),
                        ),
                      ),
                    Expanded(child: _content(context)),
                  ],
                )
              : Column(
                  children: [
                    _mobileNav(context),
                    Expanded(child: _content(context)),
                  ],
                ),
        );
      },
    ),
  );

  Widget _navItem(
    BuildContext context,
    GalleryPage page, {
    bool compact = false,
  }) {
    final theme = Theme.of(context);
    final color = page == _page
        ? theme.colorScheme.primary
        : KiyoraColors.of(context).secondary;
    return Tooltip(
      message: page.label,
      excludeFromSemantics: true,
      child: ObsidianPressable(
        key: ValueKey('gallery-nav-${page.name}'),
        selected: page == _page,
        label: compact ? page.label : null,
        onPressed: () => _go(page),
        padding: EdgeInsets.all(
          compact ? KiyoraMetrics.space8 : KiyoraMetrics.space12,
        ),
        child: compact
            ? Center(child: Icon(page.icon, color: color))
            : Row(
                spacing: KiyoraMetrics.space8,
                children: [
                  Icon(page.icon, color: color, size: KiyoraMetrics.iconNormal),
                  Expanded(
                    child: Text(page.label, style: theme.textTheme.bodyMedium),
                  ),
                ],
              ),
      ),
    );
  }

  Widget _sidebar(BuildContext context, {required bool compact}) => Padding(
    padding: const EdgeInsets.only(
      left: KiyoraMetrics.space8,
      top: KiyoraMetrics.space8,
      bottom: KiyoraMetrics.space8,
    ),
    child: KiyoraSidebar(
      child: Padding(
        padding: const EdgeInsets.all(KiyoraMetrics.space8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: KiyoraMetrics.space4,
          children: [
            if (!compact)
              Padding(
                padding: const EdgeInsets.all(KiyoraMetrics.space12),
                child: Text(
                  'ПРИМЕРЫ',
                  style: Theme.of(context).textTheme.labelMedium,
                ),
              ),
            Expanded(
              child: ListView(
                children: [
                  for (final page in GalleryPage.values)
                    Padding(
                      padding: const EdgeInsets.only(
                        bottom: KiyoraMetrics.space4,
                      ),
                      child: _navItem(context, page, compact: compact),
                    ),
                ],
              ),
            ),
            if (!compact)
              Padding(
                padding: const EdgeInsets.all(KiyoraMetrics.space12),
                child: Text(
                  '${_linux ? 'Linux' : 'Android'} · ${_scale.toStringAsFixed(1)}×\n'
                  'Локальные тестовые данные',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
          ],
        ),
      ),
    ),
  );

  Widget _mobileNav(BuildContext context) => Padding(
    padding: const EdgeInsets.all(KiyoraMetrics.space8),
    child: Row(
      spacing: KiyoraMetrics.space4,
      children: [
        for (final page in GalleryPage.values)
          Expanded(child: _navItem(context, page, compact: true)),
      ],
    ),
  );

  Widget _content(BuildContext context) => Column(
    children: [
      Expanded(
        child: KiyoraFadeThrough(
          child: SingleChildScrollView(
            key: ValueKey('gallery-page-${_page.name}'),
            padding: EdgeInsets.all(ObsidianDensity.of(context).pageInset),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 1080),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: KiyoraMetrics.space24,
                  children: [
                    switch (_page) {
                      GalleryPage.library => _library(context),
                      GalleryPage.player => _player(context),
                      GalleryPage.settings => _settings(context),
                      GalleryPage.details => _details(context),
                      GalleryPage.controls => _controls(context),
                    },
                    if (_notice.isNotEmpty)
                      SettingsGroup(
                        title: 'Последнее действие',
                        children: [
                          SettingsTile(
                            icon: Icons.check_circle_outline,
                            title: _notice,
                            trailing: KiyoraIconButton(
                              icon: Icons.close,
                              tooltip: 'Скрыть действие',
                              onPressed: () => _say(''),
                            ),
                          ),
                        ],
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
      if (_page == GalleryPage.library)
        Padding(
          padding: EdgeInsets.fromLTRB(
            ObsidianDensity.of(context).pageInset,
            KiyoraMetrics.space8,
            ObsidianDensity.of(context).pageInset,
            KiyoraMetrics.space8,
          ),
          child: _miniPlayer(),
        ),
    ],
  );

  Future<void> _showPreviewOptions(
    BuildContext context,
  ) => showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (context) => StatefulBuilder(
      builder: (context, refresh) {
        void change(VoidCallback action) {
          setState(action);
          refresh(() {});
        }

        return SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: KiyoraMetrics.space16,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'Предпросмотр',
                  style: Theme.of(context).textTheme.headlineSmall,
                ),
                ObsidianSelect<GalleryViewport>(
                  key: const ValueKey('gallery-viewport'),
                  label: 'Размер области',
                  value: _viewport,
                  options: {for (final v in GalleryViewport.values) v: v.label},
                  onChanged: (v) {
                    if (v != null) change(() => _viewport = v);
                  },
                ),
                ObsidianSelect<bool>(
                  key: const ValueKey('gallery-density'),
                  label: 'Плотность',
                  value: _linux,
                  options: const {false: 'Android', true: 'Linux'},
                  onChanged: (v) {
                    if (v != null) change(() => _linux = v);
                  },
                ),
                ObsidianSelect<Brightness>(
                  key: const ValueKey('gallery-theme'),
                  label: 'Тема',
                  value: _brightness,
                  options: const {
                    Brightness.dark: 'Тёмная',
                    Brightness.light: 'Светлая',
                  },
                  onChanged: (v) {
                    if (v != null) change(() => _brightness = v);
                  },
                ),
                ObsidianSelect<double>(
                  key: const ValueKey('gallery-scale'),
                  label: 'Масштаб текста',
                  value: _scale,
                  options: {1: '100%', 1.3: '130%', 2: '200%'},
                  onChanged: (v) {
                    if (v != null) change(() => _scale = v);
                  },
                ),
                ObsidianSelect<KiyoraMotionIntensity>(
                  label: 'Интенсивность движения',
                  value: _motion,
                  options: {
                    for (final v in KiyoraMotionIntensity.values) v: v.label,
                  },
                  onChanged: (v) {
                    if (v != null) change(() => _motion = v);
                  },
                ),
                SettingsSwitchTile(
                  title: 'Уменьшить движение',
                  icon: Icons.motion_photos_off_outlined,
                  value: _reduceMotion,
                  onChanged: (v) => change(() => _reduceMotion = v),
                ),
                ObsidianButton(
                  label: 'Готово',
                  variant: ObsidianButtonVariant.primary,
                  onPressed: () => Navigator.pop(context),
                ),
              ],
            ),
          ),
        );
      },
    ),
  );

  Widget _art(int index) => _GalleryArtwork(index: index);

  Widget _library(BuildContext context) {
    final filtered = [
      for (var i = 0; i < _tracks.length; i++)
        if ((_filter == 0 || _favorites.contains(i)) &&
            '${_tracks[i].$1} ${_tracks[i].$2}'.toLowerCase().contains(
              _query.toLowerCase(),
            ))
          i,
    ];
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 840;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: KiyoraMetrics.space16,
          children: [
            AdaptiveToolbar(
              title: 'Ваша медиатека',
              subtitle: '4 композиции · 2 плейлиста · без подключения',
              actions: [
                ObsidianButton(
                  label: 'Слушать',
                  icon: Icons.play_arrow_rounded,
                  variant: ObsidianButtonVariant.primary,
                  onPressed: () => setState(() => _playing = true),
                ),
                ObsidianButton(
                  label: 'Перемешать',
                  icon: Icons.shuffle_rounded,
                  onPressed: () => setState(() => _shuffle = !_shuffle),
                ),
              ],
            ),
            if (wide)
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: KiyoraMetrics.space24,
                children: [
                  Expanded(flex: 2, child: _recent()),
                  Expanded(child: _playlists()),
                ],
              )
            else
              _recent(),
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: KiyoraMetrics.space8,
              children: [
                KiyoraSearchField(
                  key: const ValueKey('gallery-search'),
                  controller: _search,
                  hint: 'Поиск композиции',
                  onChanged: (value) => setState(() => _query = value),
                ),
                ActionGroup(
                  minActionWidth: 96,
                  children: [
                    for (final (index, label) in [
                      'Все треки',
                      'Любимые',
                    ].indexed)
                      KiyoraFilterChip(
                        label: label,
                        selected: _filter == index,
                        onTap: () => setState(() => _filter = index),
                      ),
                  ],
                ),
              ],
            ),
            MediaSection(
              title: 'Композиции',
              action: 'О треке',
              onAction: () => _go(GalleryPage.details),
              child: Column(
                spacing: KiyoraMetrics.space4,
                children: [
                  if (filtered.isEmpty)
                    KiyoraEmptyState(
                      title: 'Ничего не найдено',
                      message: 'Попробуйте другое название.',
                      action: ObsidianButton(
                        label: 'Очистить поиск',
                        onPressed: () => setState(() {
                          _search.clear();
                          _query = '';
                        }),
                      ),
                    ),
                  for (final i in filtered)
                    KiyoraTrackRow(
                      key: ValueKey('gallery-track-$i'),
                      title: _tracks[i].$1,
                      artist: _tracks[i].$2,
                      artwork: ObsidianArtwork(child: _art(i)),
                      selected: i == _track,
                      onTap: () {
                        _changeTrack(i);
                        setState(() => _playing = true);
                      },
                      trailing: KiyoraIconButton(
                        icon: _favorites.contains(i)
                            ? Icons.favorite_rounded
                            : Icons.favorite_border_rounded,
                        tooltip: 'Любимый трек',
                        selected: _favorites.contains(i),
                        onPressed: () => setState(() {
                          if (!_favorites.remove(i)) _favorites.add(i);
                        }),
                      ),
                    ),
                ],
              ),
            ),
            if (!wide) _playlists(),
          ],
        );
      },
    );
  }

  Widget _recent() => MediaSection(
    title: 'Недавно добавленные',
    child: LayoutBuilder(
      builder: (context, constraints) {
        final indices = constraints.maxWidth < 480 ? [0, 1] : [0, 1, 3];
        return Align(
          alignment: Alignment.centerLeft,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 576),
            child: ResponsiveGrid(
              minItemWidth: 124,
              maxColumns: indices.length,
              children: [
                for (final i in indices)
                  KiyoraMediaCard(
                    artwork: ObsidianArtwork(child: _art(i)),
                    title: _tracks[i].$3,
                    subtitle: _tracks[i].$2,
                    onTap: () {
                      _changeTrack(i);
                      _go(GalleryPage.player);
                    },
                  ),
              ],
            ),
          ),
        );
      },
    ),
  );

  Widget _playlists() => MediaSection(
    title: 'Плейлисты',
    child: Column(
      children: [
        KiyoraPlaylistRow(
          title: 'Ночной маршрут',
          subtitle: '24 композиции',
          artwork: ObsidianArtwork(child: _art(2)),
          onTap: () => _say('Открыт плейлист «Ночной маршрут»'),
        ),
        KiyoraPlaylistRow(
          title: 'Тихие утра',
          subtitle: '12 композиций',
          artwork: ObsidianArtwork(child: _art(3)),
          onTap: () => _say('Открыт плейлист «Тихие утра»'),
        ),
      ],
    ),
  );

  Widget _miniPlayer() => ObsidianMiniPlayer(
    key: const ValueKey('gallery-mini-player'),
    title: _title,
    artist: _artist,
    artwork: _art(_track),
    playing: _playing,
    progress: _progress,
    onToggle: _toggle,
    onOpen: () => _go(GalleryPage.player),
    onNext: () => _changeTrack(_track + 1),
  );

  Widget _player(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: KiyoraMetrics.space24,
    children: [
      const AdaptiveToolbar(
        title: 'Сейчас играет',
        subtitle: 'Демонстрация транспорта и обложек · без аудио',
      ),
      LayoutBuilder(
        builder: (context, surfaceConstraints) => ObsidianPlayerSurface(
          title: _title,
          artist: _artist,
          subtitle: '$_album · 2026',
          artwork: LayoutBuilder(
            builder: (context, constraints) => Center(
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: surfaceConstraints.maxWidth < 720 ? 272 : 400,
                ),
                child: ObsidianArtwork(child: _art(_track)),
              ),
            ),
          ),
          favorite: KiyoraIconButton(
            key: const ValueKey('gallery-player-favorite'),
            icon: _favorites.contains(_track)
                ? Icons.favorite_rounded
                : Icons.favorite_border_rounded,
            tooltip: 'Избранное',
            selected: _favorites.contains(_track),
            onPressed: _favorite,
          ),
          seekBar: ObsidianSeekBar(
            key: const ValueKey('gallery-seek'),
            progress: _progress,
            samples: _waveform ? _demoSamples : const [],
            onSeek: (value) => setState(() => _progress = value),
            elapsed: _time((_duration * _progress).round()),
            total: _time(_duration),
          ),
          transport: ObsidianTransport(
            key: const ValueKey('gallery-transport'),
            playing: _playing,
            onToggle: _toggle,
            onNext: () => _changeTrack(_track + 1),
            onPrevious: () => _changeTrack(_track - 1),
            shuffle: _shuffle,
            repeat: _repeat,
            repeatOne: _repeatOne,
            buffering: _buffering,
            repeatTooltip: _repeatOne
                ? 'Повтор одного'
                : _repeat
                ? 'Повтор всех'
                : 'Повтор выключен',
            onShuffle: () => setState(() => _shuffle = !_shuffle),
            onRepeat: () => setState(() {
              if (!_repeat) {
                _repeat = true;
              } else if (!_repeatOne) {
                _repeatOne = true;
              } else {
                _repeat = false;
                _repeatOne = false;
              }
            }),
          ),
          actions: AdaptiveActionBar(
            primary: ObsidianButton(
              label: 'Очередь',
              icon: Icons.queue_music_rounded,
              variant: ObsidianButtonVariant.primary,
              onPressed: () => _showQueue(context),
            ),
            secondary: [
              ObsidianButton(
                label: 'О треке',
                icon: Icons.info_outline,
                onPressed: () => _go(GalleryPage.details),
              ),
            ],
            overflow: [
              ObsidianMenuAction(
                label: 'Добавить в плейлист',
                icon: Icons.playlist_add,
                onPressed: () => _say('Добавлено в тестовый плейлист'),
              ),
              ObsidianMenuAction(
                label: 'Удалить',
                icon: Icons.delete_outline,
                onPressed: () => _confirmDelete(context),
              ),
              const ObsidianMenuAction(
                label: 'Недоступно офлайн',
                onPressed: null,
              ),
            ],
          ),
        ),
      ),
      SettingsGroup(
        title: 'Воспроизведение',
        children: [
          SettingsSwitchTile(
            title: 'Форма волны',
            description: 'Тестовые амплитуды; можно включить обычный ползунок.',
            icon: Icons.graphic_eq,
            value: _waveform,
            onChanged: (value) => setState(() => _waveform = value),
          ),
          SettingsSwitchTile(
            title: 'Буферизация',
            description: 'Демонстрация состояния ожидания воспроизведения.',
            icon: Icons.hourglass_top_rounded,
            value: _buffering,
            onChanged: (value) => setState(() => _buffering = value),
          ),
          SettingsTile(
            title: 'Громкость',
            icon: Icons.volume_up_outlined,
            value: '${(_volume * 100).round()}%',
          ),
          ObsidianSlider(
            key: const ValueKey('gallery-volume'),
            value: _volume,
            semanticLabel: 'Громкость',
            onChanged: (value) => setState(() => _volume = value),
          ),
        ],
      ),
      MediaSection(title: 'Мини-плеер', child: _miniPlayer()),
    ],
  );

  Future<void> _showQueue(BuildContext context) => showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    builder: (context) => SafeArea(
      child: ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.all(KiyoraMetrics.space16),
        children: [
          Text('Очередь', style: Theme.of(context).textTheme.headlineSmall),
          const SizedBox(height: KiyoraMetrics.space16),
          for (var i = 0; i < _tracks.length; i++)
            KiyoraTrackRow(
              title: _tracks[i].$1,
              artist: _tracks[i].$2,
              artwork: ObsidianArtwork(child: _art(i)),
              selected: i == _track,
              onTap: () {
                _changeTrack(i);
                Navigator.pop(context);
              },
            ),
        ],
      ),
    ),
  );

  Future<void> _confirmDelete(BuildContext context) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Удалить композицию?'),
        content: const Text('Это пример диалога. Ваши данные не изменятся.'),
        actions: [
          ObsidianButton(
            label: 'Отмена',
            onPressed: () => Navigator.pop(context, false),
          ),
          ObsidianButton(
            label: 'Удалить',
            variant: ObsidianButtonVariant.destructive,
            onPressed: () => Navigator.pop(context, true),
          ),
        ],
      ),
    );
    if (confirm == true && mounted) _say('Подтверждение удаления (пример)');
  }

  Widget _settings(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: KiyoraMetrics.space24,
    children: [
      const AdaptiveToolbar(
        title: 'Настройки',
        subtitle: 'Оформление, аудио и управление хранилищем',
      ),
      SettingsGroup(
        title: 'Интерфейс',
        description: 'Настройки применяются только к этой галерее.',
        children: [
          SettingsSelectTile<Brightness>(
            key: const ValueKey('gallery-settings-theme'),
            title: 'Цветовая тема',
            icon: Icons.palette_outlined,
            value: _brightness,
            options: const {
              Brightness.dark: 'Тёмная',
              Brightness.light: 'Светлая',
            },
            onChanged: (v) => setState(() => _brightness = v),
          ),
          SettingsSelectTile<KiyoraMotionIntensity>(
            title: 'Анимации',
            icon: Icons.motion_photos_on_outlined,
            value: _motion,
            options: {for (final v in KiyoraMotionIntensity.values) v: v.label},
            onChanged: (v) => setState(() => _motion = v),
          ),
          SettingsSwitchTile(
            title: 'Уменьшить движение',
            icon: Icons.accessibility_new,
            value: _reduceMotion,
            onChanged: (v) => setState(() => _reduceMotion = v),
          ),
        ],
      ),
      SettingsGroup(
        title: 'Воспроизведение',
        children: [
          SettingsSwitchTile(
            key: const ValueKey('gallery-normalization'),
            title: 'Нормализация громкости',
            description: 'Стабильная громкость между композициями.',
            icon: Icons.volume_up_outlined,
            value: _normalize,
            onChanged: (v) => setState(() => _normalize = v),
          ),
          SettingsSwitchTile(
            title: 'Плавный переход',
            description: 'Перекрытие на 3 секунды.',
            icon: Icons.multitrack_audio,
            value: _crossfade,
            onChanged: (v) => setState(() => _crossfade = v),
          ),
          SettingsSelectTile<String>(
            title: 'Качество звука',
            icon: Icons.high_quality_outlined,
            value: _quality,
            options: const {
              'lossless': 'Без потерь',
              'original': 'Оригинальное',
              'economy': 'Экономия',
            },
            onChanged: (v) => setState(() => _quality = v),
          ),
          const SettingsTile(
            title: 'Эквалайзер',
            icon: Icons.equalizer,
            value: 'Недоступен без аудиодвижка',
          ),
        ],
      ),
      SettingsGroup(
        title: 'Хранилище',
        children: [
          SettingsSwitchTile(
            title: 'Офлайн-режим',
            icon: Icons.cloud_off_outlined,
            value: _offline,
            onChanged: (v) => setState(() => _offline = v),
          ),
          SettingsTile(
            title: 'Кэш музыки',
            icon: Icons.storage_outlined,
            description: '2,4 ГБ из 10 ГБ (пример)',
            onTap: () => _say('Открыто тестовое хранилище'),
          ),
          Padding(
            padding: const EdgeInsets.all(KiyoraMetrics.space12),
            child: ObsidianButton(
              label: 'Очистить кэш',
              icon: Icons.delete_outline,
              variant: ObsidianButtonVariant.destructive,
              onPressed: () => _confirmDelete(context),
            ),
          ),
        ],
      ),
    ],
  );

  Widget _details(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: KiyoraMetrics.space24,
    children: [
      AdaptiveToolbar(
        title: 'Информация о треке',
        subtitle: 'Локальные демонстрационные данные',
        actions: [
          ObsidianButton(
            label: 'Плеер',
            icon: Icons.play_arrow,
            onPressed: () => _go(GalleryPage.player),
          ),
        ],
      ),
      Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        spacing: KiyoraMetrics.space16,
        children: [
          ObsidianArtwork(size: 96, child: _art(_track)),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: KiyoraMetrics.space4,
              children: [
                Text(_title, style: Theme.of(context).textTheme.headlineSmall),
                Text(_artist, style: Theme.of(context).textTheme.titleMedium),
                Text(_album, style: Theme.of(context).textTheme.bodySmall),
              ],
            ),
          ),
        ],
      ),
      ResponsiveGrid(
        minItemWidth: 140,
        maxColumns: 4,
        children: [
          const ObsidianStat(
            label: 'Прослушиваний',
            value: '128',
            icon: Icons.headphones,
          ),
          const ObsidianStat(
            label: 'Формат',
            value: 'FLAC',
            icon: Icons.audio_file_outlined,
          ),
          const ObsidianStat(
            label: 'Размер',
            value: '34 МБ',
            icon: Icons.sd_storage_outlined,
          ),
          ObsidianStat(
            label: 'Длительность',
            value: _time(_duration),
            icon: Icons.schedule,
          ),
        ],
      ),
      InfoTable(
        spacing: KiyoraMetrics.space24,
        sections: [
          InfoSection(
            title: 'Метаданные',
            children: [
              InfoRow(label: 'Название', value: _title),
              InfoRow(label: 'Исполнитель', value: _artist),
              InfoRow(label: 'Альбом', value: _album),
              const InfoRow(label: 'Жанр', value: 'Электронная музыка'),
              const InfoRow(label: 'Год выпуска', value: '2026'),
            ],
          ),
          TechnicalDetailsTable(
            fields: [
              ('Кодек', 'FLAC · 24 бит · 48 кГц'),
              ('Длительность', _time(_duration)),
              (
                'Источник',
                'Локальная демонстрация · реальный файл не загружен',
              ),
              ('Автор текста', 'Нет данных'),
            ],
          ),
          const InfoSection(
            title: 'Текст песни',
            children: [
              InfoRow(
                label: 'Внешние источники',
                value: 'Нет подключения. Сведения не запрашиваются.',
              ),
            ],
          ),
        ],
      ),
    ],
  );

  Widget _controls(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: KiyoraMetrics.space24,
    children: [
      const AdaptiveToolbar(
        title: 'Компоненты',
        subtitle: 'Состояния, действия, поля и адаптивные группы',
      ),
      ResponsiveGrid(
        minItemWidth: 360,
        maxColumns: 2,
        children: [
          MediaSection(
            title: 'Кнопки',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: KiyoraMetrics.space8,
              children: [
                ActionGroup(
                  children: [
                    ObsidianButton(
                      key: const ValueKey('gallery-primary'),
                      label: 'Основная',
                      variant: ObsidianButtonVariant.primary,
                      icon: Icons.play_arrow_rounded,
                      onPressed: () => _say('Основное действие'),
                    ),
                    ObsidianButton(
                      label: 'Вторичная',
                      onPressed: () => _say('Вторичное действие'),
                    ),
                  ],
                ),
                ActionGroup(
                  children: [
                    ObsidianButton(
                      label: 'Ненавязчивая',
                      variant: ObsidianButtonVariant.subtle,
                      onPressed: () => _say('Дополнительное действие'),
                    ),
                    ObsidianButton(
                      label: 'Удалить',
                      variant: ObsidianButtonVariant.destructive,
                      icon: Icons.delete_outline,
                      onPressed: () => _confirmDelete(context),
                    ),
                  ],
                ),
                ActionGroup(
                  children: [
                    const ObsidianButton(label: 'Недоступна'),
                    ObsidianButton(
                      key: const ValueKey('gallery-loading-button'),
                      label: _loading ? 'Загрузка…' : 'Начать загрузку',
                      loading: _loading,
                      onPressed: () => setState(() => _loading = true),
                    ),
                  ],
                ),
                if (_loading)
                  ObsidianButton(
                    label: 'Завершить загрузку',
                    onPressed: () => setState(() => _loading = false),
                  ),
                ActionGroup(
                  children: [
                    KiyoraPrimaryButton(
                      label: 'Совместимая',
                      onPressed: () => _say('Совместимая кнопка'),
                    ),
                    KiyoraSecondaryButton(
                      label: 'Сохранить',
                      onPressed: () => _say('Сохранено'),
                    ),
                  ],
                ),
                Row(
                  spacing: KiyoraMetrics.space8,
                  children: [
                    KiyoraIconButton(
                      icon: Icons.favorite_border_rounded,
                      tooltip: 'Выбрать',
                      selected: _selected,
                      onPressed: () => setState(() => _selected = !_selected),
                    ),
                    const KiyoraIconButton(
                      icon: Icons.download_outlined,
                      tooltip: 'Недоступно',
                      onPressed: null,
                    ),
                  ],
                ),
              ],
            ),
          ),
          MediaSection(
            title: 'Поля и выбор',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: KiyoraMetrics.space12,
              children: [
                ObsidianField(
                  key: const ValueKey('gallery-field'),
                  label: 'Название плейлиста',
                  controller: _field,
                  icon: Icons.playlist_add,
                ),
                ObsidianField(
                  label: 'Имя устройства',
                  error: _error ? 'Введите имя устройства' : null,
                  onChanged: (v) => setState(() => _error = v.isEmpty),
                ),
                const ObsidianField(label: 'Недоступное поле', enabled: false),
                ObsidianSelect<String>(
                  label: 'Формат',
                  value: _quality,
                  options: const {
                    'lossless': 'Без потерь',
                    'original': 'Оригинал',
                    'economy': 'Экономия',
                  },
                  onChanged: (v) {
                    if (v != null) setState(() => _quality = v);
                  },
                ),
                ObsidianSelect<String>(
                  label: 'Недоступный выбор',
                  value: _quality,
                  options: const {
                    'lossless': 'Без потерь',
                    'original': 'Оригинал',
                    'economy': 'Экономия',
                  },
                  onChanged: null,
                ),
                SegmentedActionGroup<bool>(
                  options: const {false: 'Обычный', true: 'Выбранный'},
                  selected: _selected,
                  onChanged: (v) => setState(() => _selected = v),
                ),
                Row(
                  spacing: KiyoraMetrics.space8,
                  children: [
                    ObsidianSwitch(
                      value: _selected,
                      onChanged: (v) => setState(() => _selected = v),
                    ),
                    const ObsidianSwitch(value: true, onChanged: null),
                    Expanded(
                      child: ObsidianSlider(
                        value: _volume,
                        semanticLabel: 'Тестовое значение',
                        onChanged: (v) => setState(() => _volume = v),
                      ),
                    ),
                  ],
                ),
                const ObsidianSlider(value: .5, onChanged: null),
              ],
            ),
          ),
        ],
      ),
      MediaSection(
        title: 'Пустое состояние и загрузка',
        child: Column(
          spacing: KiyoraMetrics.space12,
          children: [
            KiyoraEmptyState(
              title: 'Пока ничего нет',
              message: 'Добавьте композиции в свой плейлист.',
              action: ObsidianButton(
                label: 'Добавить',
                onPressed: () => _say('Добавление композиции (пример)'),
              ),
            ),
            const KiyoraSkeleton(height: 56),
            const Row(
              spacing: KiyoraMetrics.space8,
              children: [
                KiyoraSkeleton(width: 56, height: 56),
                Expanded(child: KiyoraSkeleton(height: 56)),
              ],
            ),
            const ObsidianArtwork(size: 96),
          ],
        ),
      ),
      MediaSection(
        title: 'Движение',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: KiyoraMetrics.space12,
          children: [
            KiyoraSharedAxis(
              child: InfoGroup(
                key: ValueKey(_motionExample),
                title: 'Переход между состояниями',
                children: [
                  InfoRow(
                    label: 'Состояние',
                    value: _motionExample.isEven ? 'Первое' : 'Второе',
                  ),
                ],
              ),
            ),
            ObsidianButton(
              label: 'Переключить состояние',
              onPressed: () => setState(() => _motionExample++),
            ),
          ],
        ),
      ),
    ],
  );
}

/// Original geometric fixture covers, drawn locally without assets or network.
class _GalleryArtwork extends StatelessWidget {
  const _GalleryArtwork({required this.index});
  final int index;

  @override
  Widget build(BuildContext context) => CustomPaint(
    painter: _CoverPainter(index),
    child: const SizedBox.expand(),
  );
}

class _CoverPainter extends CustomPainter {
  const _CoverPainter(this.index);
  final int index;
  static const _palettes = [
    [Color(0xFF0D1839), Color(0xFF426B9D), Color(0xFFD9B6A2)],
    [Color(0xFF271A36), Color(0xFF8B4B81), Color(0xFFE6AD92)],
    [Color(0xFF102F35), Color(0xFF497F83), Color(0xFFDDCF8E)],
    [Color(0xFF2C2236), Color(0xFF56578C), Color(0xFFB7B9E5)],
  ];

  @override
  void paint(Canvas canvas, Size size) {
    final palette = _palettes[index % _palettes.length];
    final rect = Offset.zero & size;
    canvas.drawRect(
      rect,
      Paint()..color = Color.lerp(palette[0], palette[1], .55)!,
    );
    final w = size.width, h = size.height;
    final center = Offset(w * .64, h * .37);
    canvas.drawCircle(center, w * .20, Paint()..color = palette[2]);
    for (var i = 0; i < 5; i++) {
      canvas.drawCircle(
        center,
        w * (.24 + i * .065),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(.5, w * .0025)
          ..color = palette[2].withValues(alpha: .25),
      );
    }
    final ridge = Path()
      ..moveTo(0, h * .78)
      ..lineTo(w * .24, h * .48)
      ..lineTo(w * .51, h * .75)
      ..lineTo(w * .78, h * .57)
      ..lineTo(w, h * .74)
      ..lineTo(w, h)
      ..lineTo(0, h)
      ..close();
    canvas.drawPath(ridge, Paint()..color = palette[0].withValues(alpha: .93));
    final foreground = Path()
      ..moveTo(0, h * .88)
      ..lineTo(w * .4, h * .71)
      ..lineTo(w * .71, h * .86)
      ..lineTo(w, h * .67)
      ..lineTo(w, h)
      ..lineTo(0, h)
      ..close();
    canvas.drawPath(
      foreground,
      Paint()..color = palette[0].withValues(alpha: .82),
    );
  }

  @override
  bool shouldRepaint(covariant _CoverPainter oldDelegate) =>
      oldDelegate.index != index;
}
