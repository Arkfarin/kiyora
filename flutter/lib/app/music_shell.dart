import 'dart:async';
import 'dart:ui' show AppExitType;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../core/bridge/generated/api.dart' as api;
import '../core/bridge/generated/api/edits.dart' as edits;
import '../core/routing/navigation.dart';
import '../core/shortcuts/music_shortcuts.dart';
import '../core/notifications/notice_presenter.dart';
import '../core/state/backend_controller.dart';
import '../core/state/ui_preferences.dart';
import '../core/state/music_data_preferences.dart';
import '../core/theme/kiyora_theme.dart';
import '../core/theme/kiyora_motion.dart';
import '../core/widgets/kiyora_brand.dart';
import '../features/home/home_view.dart';
import '../features/imports/import_view.dart';
import '../features/imports/import_selection.dart';
import '../features/library/library_view.dart';
import '../features/library/track_actions.dart';
import '../features/library/track_details.dart';
import '../features/library/track_offline.dart';
import '../features/lyrics/lyrics_view.dart';
import '../features/onboarding/onboarding.dart';
import '../features/player/player.dart';
import '../features/queue/queue_view.dart';
import '../features/settings/settings_view.dart';
import '../features/settings/shortcut_settings.dart';
import '../features/settings/profile_menu.dart';
import '../features/stats/smart_playlists_page.dart';

enum ContextPanel { playing, queue, lyrics }

// A history entry has its own identity even when callers reuse const routes.
// The mobile tab history can then associate detail pages with their origin.
class _ShellNavigation extends MusicNavigation {
  @override
  void go(MusicLocation location) => super.go(
    MusicLocation(
      location.destination,
      id: location.id,
      title: location.title,
      artist: location.artist,
    ),
  );
}

class MusicShell extends StatefulWidget {
  const MusicShell({
    super.key,
    required this.backend,
    required this.themeMode,
    required this.onThemeChanged,
    this.motionIntensity = KiyoraMotionIntensity.standard,
    this.onMotionIntensityChanged,
    this.musicDataPreferences = const MusicDataPreferences(),
    this.onMusicDataPreferencesChanged,
    this.musicDataCacheDirectory,
    this.searchHistory = const [],
    this.onSearchHistoryChanged,
    this.lastAudibleVolume = 0.7,
    this.onLastAudibleVolumeChanged,
    this.desktopLayout = const DesktopLayout(),
    this.onDesktopLayoutChanged,
    this.shortcutOverrides = const {},
    this.onShortcutOverridesChanged,
  });
  final BackendController backend;
  final ThemeMode themeMode;
  final ValueChanged<ThemeMode> onThemeChanged;
  final KiyoraMotionIntensity motionIntensity;
  final ValueChanged<KiyoraMotionIntensity>? onMotionIntensityChanged;
  final MusicDataPreferences musicDataPreferences;
  final ValueChanged<MusicDataPreferences>? onMusicDataPreferencesChanged;
  final String? musicDataCacheDirectory;
  final List<String> searchHistory;
  final ValueChanged<List<String>>? onSearchHistoryChanged;
  final DesktopLayout desktopLayout;
  final ValueChanged<DesktopLayout>? onDesktopLayoutChanged;
  final Map<String, String> shortcutOverrides;
  final ValueChanged<Map<String, String>>? onShortcutOverridesChanged;
  final double lastAudibleVolume;
  final ValueChanged<double>? onLastAudibleVolumeChanged;
  @override
  State<MusicShell> createState() => _MusicShellState();
}

class _MusicShellState extends State<MusicShell> {
  final _navigation = _ShellNavigation();
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  final _notices = KiyoraNoticePresenter();
  final _storage = PageStorageBucket();
  double _leftWidth = 280;
  double _rightWidth = 320;
  bool _compactLibrary = false;
  ContextPanel? _panel;
  Timer? _searchDelay;
  String _query = '';
  final _tabHistory = Expando<int>();
  int _mobileTab = 0;
  LibraryFilter _mobileLibraryFilter = LibraryFilter.tracks;
  LibraryFilter _mobileSearchFilter = LibraryFilter.tracks;
  LibraryFilter _sidebarFilter = LibraryFilter.playlists;
  String _mobileLibraryQuery = '';
  late List<String> _searchHistory;
  late MusicShortcutRegistry _shortcuts;
  late double _lastAudibleVolume;
  BackendController get b => widget.backend;
  late final ImportSelection _imports;
  @override
  void initState() {
    super.initState();
    _searchHistory = List.of(widget.searchHistory);
    _shortcuts = MusicShortcutRegistry(widget.shortcutOverrides);
    _lastAudibleVolume = widget.lastAudibleVolume;
    _imports = ImportSelection(b);
    if (defaultTargetPlatform == TargetPlatform.linux) {
      final layout = widget.desktopLayout;
      _leftWidth = layout.leftWidth;
      _rightWidth = layout.rightWidth;
      _compactLibrary = layout.compact;
      _panel = layout.panel == null
          ? null
          : ContextPanel.values.byName(layout.panel!);
      _mobileLibraryFilter = LibraryFilter.values.byName(layout.libraryFilter);
      _mobileSearchFilter = LibraryFilter.values.byName(layout.searchFilter);
      _sidebarFilter = LibraryFilter.values.byName(layout.sidebarFilter);
      _navigation.go(
        MusicLocation(
          Destination.values.byName(layout.page),
          id: layout.id,
          title: layout.title,
          artist: layout.artist,
        ),
      );
    }
    _navigation.addListener(_rememberMobileTab);
    b.commandResults.addListener(_command);
    b.addListener(_error);
  }

  void _command() {
    final command = b.commandResults.value;
    if (command == null || !mounted) return;
    if (commandNeedsAttention(command.state) &&
        !b.isCommandPresentedLocally(command.operationId)) {
      _notices.show(
        context,
        code: 'command.${command.operationId}.${command.state.name}',
        message: commandMessage(command),
        level: KiyoraNoticeLevel.recoverable,
      );
    }
    if (command.state == edits.CommandState.applied) b.libraryRevision.value++;
  }

  Object? _lastError;
  void _error() {
    if (b.error == null) {
      _lastError = null;
      return;
    }
    if (identical(b.error, _lastError) || !mounted) return;
    _lastError = b.error;
    if (b.errorPresentedLocally) return;
    _notices.showError(context, b.error!);
  }

  void _saveDesktopLayout() {
    if (defaultTargetPlatform != TargetPlatform.linux) return;
    final location = _navigation.current;
    widget.onDesktopLayoutChanged?.call(
      DesktopLayout(
        leftWidth: _leftWidth,
        rightWidth: _rightWidth,
        compact: _compactLibrary,
        panel: _panel?.name,
        page: location.destination.name,
        id: location.id,
        title: location.title,
        artist: location.artist,
        libraryFilter: _mobileLibraryFilter.name,
        searchFilter: _mobileSearchFilter.name,
        sidebarFilter: _sidebarFilter.name,
      ),
    );
  }

  bool _isMobileLayout(double width) =>
      defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS ||
      (defaultTargetPlatform != TargetPlatform.linux && width < 900);

  void _rememberMobileTab() {
    final location = _navigation.current;
    final wasSearching = _mobileTab == 1;
    _mobileTab = switch (location.destination) {
      Destination.home => 0,
      Destination.search => 1,
      Destination.library => 2,
      _ => _tabHistory[location] ?? _mobileTab,
    };
    _tabHistory[location] = _mobileTab;
    _saveDesktopLayout();
    if (_isMobileLayout(MediaQuery.sizeOf(context).width) &&
        location.destination != Destination.search) {
      if (wasSearching) _rememberSearch(_search.text);
      _searchDelay?.cancel();
      _query = _search.text;
      _searchFocus.unfocus();
    }
  }

  @override
  void dispose() {
    _searchDelay?.cancel();
    _notices.dispose();
    b.commandResults.removeListener(_command);
    b.removeListener(_error);
    _navigation.removeListener(_rememberMobileTab);
    _navigation.dispose();
    _imports.dispose();
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _openPanel(ContextPanel panel) {
    final width = MediaQuery.sizeOf(context).width;
    if (width >= 1200 && !_isMobileLayout(width)) {
      setState(() => _panel = _panel == panel ? null : panel);
      _saveDesktopLayout();
    } else if (defaultTargetPlatform == TargetPlatform.linux) {
      showDialog<void>(
        context: context,
        builder: (context) => Dialog(
          child: SizedBox(
            width: 440,
            height: MediaQuery.sizeOf(context).height * .8,
            child: Column(
              children: [
                Align(
                  alignment: Alignment.centerRight,
                  child: IconButton(
                    tooltip: 'Закрыть панель',
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close),
                  ),
                ),
                Expanded(child: _panelContent(panel)),
                const Divider(height: 1),
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      PlaybackProgress(backend: b),
                      TransportControls(backend: b),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    } else {
      if (_panel != null) setState(() => _panel = null);
      showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        showDragHandle: true,
        builder: (context) => SizedBox(
          height: MediaQuery.sizeOf(context).height * .85,
          child: _panelContent(panel, mobile: true),
        ),
      );
    }
  }

  void _openPlayer() {
    final width = MediaQuery.sizeOf(context).width;
    if (defaultTargetPlatform == TargetPlatform.linux ||
        (width >= 1200 && !_isMobileLayout(width))) {
      _openPanel(ContextPanel.playing);
      return;
    }
    Navigator.of(context).push(
      PageRouteBuilder<void>(
        transitionDuration: KiyoraMotion.of(context)
            .duration(context, KiyoraMotionRole.containerTransform),
        reverseTransitionDuration: KiyoraMotion.of(context)
            .duration(context, KiyoraMotionRole.panel),
        pageBuilder: (_, _, _) => FullscreenPlayer(
          backend: b,
          navigation: _navigation,
          openQueue: () => _openPanel(ContextPanel.queue),
          openLyrics: () => _openPanel(ContextPanel.lyrics),
        ),
        transitionsBuilder: (_, animation, _, child) => FadeTransition(
          opacity: animation,
          child: SlideTransition(
            position: Tween(begin: const Offset(0, 0.08), end: Offset.zero)
                .animate(
                  CurvedAnimation(
                    parent: animation,
                    curve: Curves.easeOutCubic,
                  ),
                ),
            child: child,
          ),
        ),
      ),
    );
  }

  void _openLogin() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (routeContext) => Scaffold(
          appBar: AppBar(title: const Text('Войти в Telegram')),
          body: SafeArea(
            child: Onboarding(
              backend: b,
              onConnected: () => Navigator.of(routeContext).pop(),
            ),
          ),
        ),
      ),
    );
  }

  Widget _panelContent(ContextPanel panel, {bool mobile = false}) =>
      switch (panel) {
        ContextPanel.queue => QueueView(backend: b),
        ContextPanel.lyrics => LyricsView(
          backend: b,
          transport: mobile,
          musicData: widget.musicDataPreferences,
          cacheDirectory: widget.musicDataCacheDirectory,
        ),
        ContextPanel.playing => ValueListenableBuilder(
          valueListenable: b.currentTrack,
          builder: (context, track, _) => ListView(
            padding: const EdgeInsets.all(KiyoraMetrics.space20),
            children: [
              Text(
                'Сейчас играет · Сведения',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const SizedBox(height: KiyoraMetrics.space20),
              TrackDetails(
                backend: b,
                track: track,
                navigation: _navigation,
                onFavorite: track == null
                    ? null
                    : (liked) => setTrackFavorite(b, track.id, liked),
                onLyrics: track == null
                    ? null
                    : () => _openPanel(ContextPanel.lyrics),
                onEdit: track == null
                    ? null
                    : () => showTrackActions(
                        context,
                        b,
                        _navigation,
                        api.Track(
                          id: track.id,
                          revision: track.revision,
                          title: track.metadata.title,
                          artist: track.metadata.artist,
                          album: track.metadata.album,
                          durationMs: track.metadata.durationMs,
                          artworkDigest: track.metadata.artworkDigest,
                        ),
                      ),
                onOffline: track == null
                    ? null
                    : () => showTrackOffline(
                        context,
                        b,
                        api.Track(
                          id: track.id,
                          revision: track.revision,
                          title: track.metadata.title,
                          artist: track.metadata.artist,
                          album: track.metadata.album,
                          durationMs: track.metadata.durationMs,
                          artworkDigest: track.metadata.artworkDigest,
                        ),
                      ),
              ),
            ],
          ),
        ),
      };
  Widget _content(MusicLocation location, {required bool mobile}) {
    final key = ValueKey(
      '${location.destination}:${location.id}:${location.title}:${location.artist}',
    );
    if (mobile &&
        location.destination == Destination.search &&
        _query.trim().isEmpty &&
        _searchHistory.isNotEmpty) {
      return _recentSearches();
    }
    return switch (location.destination) {
      Destination.home => HomeView(
        key: key,
        backend: b,
        navigation: _navigation,
        mobile: mobile,
        onOpenLibraryTracks: mobile
            ? () {
                _mobileLibraryFilter = LibraryFilter.tracks;
                _mobileLibraryQuery = '';
                _selectMobileTab(2);
              }
            : null,
      ),
      Destination.imports => ImportView(
        key: key,
        backend: b,
        selection: _imports,
      ),
      Destination.settings => SettingsView(
        key: key,
        mobile: mobile,
        backend: b,
        themeMode: widget.themeMode,
        onThemeChanged: widget.onThemeChanged,
        motionIntensity: widget.motionIntensity,
        onMotionIntensityChanged: widget.onMotionIntensityChanged,
        musicDataPreferences: widget.musicDataPreferences,
        onMusicDataPreferencesChanged: widget.onMusicDataPreferencesChanged,
        onLogin: _openLogin,
        shortcutRegistry: _shortcuts,
        onShortcutOverridesChanged: _setShortcutOverrides,
      ),
      _ => LibraryView(
        key: key,
        backend: b,
        navigation: _navigation,
        location: location,
        mobile: mobile,
        externalSearch: mobile && location.destination == Destination.search,
        initialFilter: location.destination == Destination.search
            ? _mobileSearchFilter
            : location.destination == Destination.library
            ? _mobileLibraryFilter
            : LibraryFilter.tracks,
        search: location.destination == Destination.search
            ? _query
            : mobile && location.destination == Destination.library
            ? _mobileLibraryQuery
            : '',
        onFilterChanged:
            (mobile || defaultTargetPlatform == TargetPlatform.linux)
            ? (filter) {
                if (location.destination == Destination.search) {
                  _mobileSearchFilter = filter;
                } else if (location.destination == Destination.library) {
                  _mobileLibraryFilter = filter;
                }
                _saveDesktopLayout();
              }
            : null,
        onLocalSearchChanged:
            mobile && location.destination == Destination.library
            ? (query) => _mobileLibraryQuery = query
            : null,
      ),
    };
  }

  void _go(Destination destination) =>
      _navigation.go(MusicLocation(destination));

  void _setShortcutOverrides(Map<String, String> bindings) {
    setState(() => _shortcuts = MusicShortcutRegistry(bindings));
    widget.onShortcutOverridesChanged?.call(_shortcuts.overrides);
  }

  void _openShortcuts() => showDialog<void>(
    context: context,
    builder: (_) => ShortcutSettingsDialog(
      registry: _shortcuts,
      onChanged: _setShortcutOverrides,
    ),
  );

  KeyEventResult _handleShortcut(KeyEvent event, {required bool mobile}) {
    final chord = MusicShortcutRegistry.chordFromEvent(event);
    if (chord == null) return KeyEventResult.ignored;
    final command = _shortcuts.commandFor(chord);
    if (command == null) return KeyEventResult.ignored;
    if (mobile && command != MusicShortcutCommand.search) {
      return KeyEventResult.ignored;
    }
    final editing =
        FocusManager.instance.primaryFocus?.context
            ?.findAncestorStateOfType<EditableTextState>() !=
        null;
    // Editing takes precedence over desktop commands, especially Ctrl+arrows,
    // Space, backspace and custom combinations. Search remains explicit.
    if (editing &&
        command != MusicShortcutCommand.search &&
        command != MusicShortcutCommand.back &&
        command != MusicShortcutCommand.forward &&
        command != MusicShortcutCommand.escape) {
      return KeyEventResult.ignored;
    }
    _runShortcut(command, mobile: mobile);
    return KeyEventResult.handled;
  }

  void _runShortcut(MusicShortcutCommand command, {required bool mobile}) {
    final queue = b.queue.value;
    final ready = !b.switchingProfile && b.session != null;
    final hasQueue = ready && queue != null && queue.total > BigInt.zero;
    switch (command) {
      case MusicShortcutCommand.playPause:
        if (hasQueue) unawaited(b.togglePlayback());
      case MusicShortcutCommand.next:
        if (hasQueue) unawaited(b.transport(const api.Transport.next()));
      case MusicShortcutCommand.previous:
        if (hasQueue) unawaited(b.transport(const api.Transport.previous()));
      case MusicShortcutCommand.volumeUp:
        if (ready)
          unawaited(b.setVolume((b.playbackVolume.value + 0.05).clamp(0, 1)));
      case MusicShortcutCommand.volumeDown:
        if (ready)
          unawaited(b.setVolume((b.playbackVolume.value - 0.05).clamp(0, 1)));
      case MusicShortcutCommand.mute:
        if (!ready) return;
        final volume = b.playbackVolume.value;
        if (volume > 0.001) {
          _lastAudibleVolume = volume;
          widget.onLastAudibleVolumeChanged?.call(volume);
          unawaited(b.setVolume(0));
        } else {
          unawaited(b.setVolume(_lastAudibleVolume.clamp(0.01, 1)));
        }
      case MusicShortcutCommand.search:
        if (mobile) {
          _selectMobileTab(1, focusSearch: true);
        } else {
          _go(Destination.search);
          _searchFocus.requestFocus();
        }
      case MusicShortcutCommand.library:
        _go(Destination.library);
      case MusicShortcutCommand.home:
        _go(Destination.home);
      case MusicShortcutCommand.favorite:
        final track = b.currentTrack.value;
        final session = b.session?.sessionId;
        if (track == null || session == null || !b.hasLibrary) return;
        unawaited(() async {
          try {
            final current = await b.isFavorite(track.id);
            if (b.session?.sessionId == session && !b.switchingProfile) {
              await setTrackFavorite(b, track.id, !current);
            }
          } catch (error) {
            if (b.session?.sessionId == session) b.reportError(error);
          }
        }());
      case MusicShortcutCommand.shuffle:
        if (hasQueue)
          unawaited(
            b.editQueue(api.QueueEdit.shuffle(enabled: !queue.shuffle)),
          );
      case MusicShortcutCommand.repeat:
        if (hasQueue) {
          unawaited(
            b.editQueue(
              api.QueueEdit.repeat(
                mode: switch (queue.repeat) {
                  api.Repeat.off => api.Repeat.all,
                  api.Repeat.all => api.Repeat.one,
                  api.Repeat.one => api.Repeat.off,
                },
              ),
            ),
          );
        }
      case MusicShortcutCommand.quit:
        unawaited(
          ServicesBinding.instance.exitApplication(AppExitType.required),
        );
      case MusicShortcutCommand.settings:
        _go(Destination.settings);
      case MusicShortcutCommand.shortcuts:
        _openShortcuts();
      case MusicShortcutCommand.back:
        _navigation.back();
      case MusicShortcutCommand.forward:
        _navigation.forward();
      case MusicShortcutCommand.escape:
        if (Navigator.of(context).canPop()) {
          unawaited(Navigator.of(context).maybePop());
        } else if (_panel != null) {
          setState(() => _panel = null);
          _saveDesktopLayout();
        }
    }
  }

  void _selectMobileTab(int index, {bool focusSearch = false}) {
    final destination = [
      Destination.home,
      Destination.search,
      Destination.library,
    ][index];
    if (_navigation.current.destination == destination) {
      if (destination == Destination.search && focusSearch) {
        _searchFocus.requestFocus();
      }
      return;
    }
    _searchFocus.unfocus();
    // Root tabs replace the previous tab's history. Android Back then returns
    // to Home, while detail pages keep their normal local history.
    _navigation.reset();
    if (destination != Destination.home) _go(destination);
    if (destination == Destination.search && focusSearch) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _navigation.current.destination == Destination.search) {
          _searchFocus.requestFocus();
        }
      });
    }
  }

  void _changeSearch(String value, {required bool mobile}) {
    _searchDelay?.cancel();
    _searchDelay = Timer(const Duration(milliseconds: 220), () {
      if (!mounted) return;
      setState(() => _query = value);
      if (!mobile && _navigation.current.destination != Destination.search) {
        _go(Destination.search);
      }
    });
  }

  void _rememberSearch(String value) {
    final query = value.trim();
    if (query.isEmpty ||
        query.length > 128 ||
        _searchHistory.firstOrNull == query)
      return;
    _setSearchHistory(
      [
        query,
        ..._searchHistory.where(
          (previous) => previous.toLowerCase() != query.toLowerCase(),
        ),
      ].take(10).toList(),
    );
  }

  void _setSearchHistory(List<String> queries) {
    setState(() => _searchHistory = queries);
    widget.onSearchHistoryChanged?.call(List.unmodifiable(queries));
  }

  Widget _recentSearches() => ListView(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
    children: [
      Row(
        children: [
          Expanded(
            child: Text(
              'Недавние запросы',
              style: Theme.of(context).textTheme.titleLarge,
            ),
          ),
          TextButton(
            onPressed: () => _setSearchHistory([]),
            child: const Text('Очистить'),
          ),
        ],
      ),
      for (final query in _searchHistory)
        ListTile(
          leading: const Icon(Icons.history),
          title: Text(query, maxLines: 2, overflow: TextOverflow.ellipsis),
          trailing: IconButton(
            tooltip: 'Удалить запрос',
            onPressed: () => _setSearchHistory(
              _searchHistory.where((item) => item != query).toList(),
            ),
            icon: const Icon(Icons.close),
          ),
          onTap: () {
            _searchDelay?.cancel();
            _search.text = query;
            _searchFocus.unfocus();
            setState(() => _query = query);
            _rememberSearch(query);
          },
        ),
    ],
  );

  Widget _mobileSearchField() => Padding(
    padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
    child: ValueListenableBuilder(
      valueListenable: _search,
      builder: (context, value, _) => TextField(
        key: const ValueKey('mobile-global-search'),
        controller: _search,
        focusNode: _searchFocus,
        textInputAction: TextInputAction.search,
        decoration: InputDecoration(
          prefixIcon: const Icon(Icons.search),
          hintText: 'Что хотите послушать?',
          isDense: true,
          suffixIcon: value.text.isEmpty
              ? null
              : IconButton(
                  tooltip: 'Очистить поиск',
                  icon: const Icon(Icons.close),
                  onPressed: () {
                    _searchDelay?.cancel();
                    _search.clear();
                    setState(() => _query = '');
                  },
                ),
        ),
        onChanged: (value) => _changeSearch(value, mobile: true),
        onSubmitted: (value) {
          _searchDelay?.cancel();
          setState(() => _query = value);
          _rememberSearch(value);
          _searchFocus.unfocus();
        },
      ),
    ),
  );

  String _mobileTitle(MusicLocation location) => switch (location.destination) {
    Destination.home => 'KIYORA',
    Destination.search => 'Поиск',
    Destination.settings => 'Настройки',
    Destination.imports => 'Импорт',
    _ => 'Медиатека',
  };

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _navigation,
    builder: (context, _) {
      final location = _navigation.current;
      final width = MediaQuery.sizeOf(context).width;
      final mobile = _isMobileLayout(width);
      final rail = mobile && width >= 700;
      final short = MediaQuery.sizeOf(context).height < 480;
      final keyboard = mobile && MediaQuery.viewInsetsOf(context).bottom > 0;
      final mobileRoot = [
        Destination.home,
        Destination.search,
        Destination.library,
      ].contains(location.destination);
      final compactLibrary = _compactLibrary || (!mobile && width < 1040);
      final forcedCompact = !mobile && width < 1040;
      final tokens = Theme.of(context).extension<KiyoraColors>()!;
      final player = PlayerBar(
        backend: b,
        mobile: mobile,
        lastAudibleVolume: widget.lastAudibleVolume,
        onLastAudibleVolumeChanged: widget.onLastAudibleVolumeChanged,
        openPlayer: _openPlayer,
        openQueue: () => _openPanel(ContextPanel.queue),
        openLyrics: () => _openPanel(ContextPanel.lyrics),
      );
      final content = PageStorage(
        bucket: _storage,
        child: KiyoraFadeThrough(child: _content(location, mobile: mobile)),
      );
      return PopScope(
        canPop: !_navigation.canBack && !keyboard,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) return;
          if (keyboard) {
            _searchFocus.unfocus();
          } else {
            _navigation.back();
          }
        },
        child: Focus(
          autofocus: !mobile,
          onKeyEvent: (_, event) => _handleShortcut(event, mobile: mobile),
          child: Scaffold(
            appBar: mobile
                ? AppBar(
                    automaticallyImplyLeading: false,
                    leading: !mobileRoot && _navigation.canBack
                        ? BackButton(onPressed: _navigation.back)
                        : null,
                    title: location.destination == Destination.home
                        ? const KiyoraBrand(size: 30)
                        : Text(
                            _mobileTitle(location),
                            style: const TextStyle(fontWeight: FontWeight.w800),
                          ),
                    bottom: !rail && location.destination == Destination.search
                        ? PreferredSize(
                            preferredSize: const Size.fromHeight(68),
                            child: _mobileSearchField(),
                          )
                        : null,
                    actions: [
                      ProfileMenuButton(
                        backend: b,
                        showName: width >= 430,
                        onSettings: () => _go(Destination.settings),
                        onLogin: _openLogin,
                      ),
                    ],
                  )
                : null,
            body: SafeArea(
              top: !mobile,
              bottom: !mobile || rail,
              child: mobile
                  ? Column(
                      children: [
                        Expanded(
                          child: Row(
                            children: [
                              if (rail && !keyboard)
                                NavigationRail(
                                  selectedIndex: _mobileTab,
                                  onDestinationSelected: _selectMobileTab,
                                  labelType: short
                                      ? NavigationRailLabelType.none
                                      : NavigationRailLabelType.all,
                                  backgroundColor: tokens.canvas,
                                  destinations: const [
                                    NavigationRailDestination(
                                      icon: Icon(Icons.home_outlined),
                                      selectedIcon: Icon(Icons.home),
                                      label: Text('Главная'),
                                    ),
                                    NavigationRailDestination(
                                      icon: Icon(Icons.search),
                                      label: Text('Поиск'),
                                    ),
                                    NavigationRailDestination(
                                      icon: Icon(Icons.library_music_outlined),
                                      selectedIcon: Icon(Icons.library_music),
                                      label: Text('Медиатека'),
                                    ),
                                  ],
                                ),
                              Expanded(
                                child:
                                    rail &&
                                        location.destination ==
                                            Destination.search
                                    ? Column(
                                        children: [
                                          _mobileSearchField(),
                                          Expanded(child: content),
                                        ],
                                      )
                                    : content,
                              ),
                            ],
                          ),
                        ),
                        if (!keyboard) player,
                      ],
                    )
                  : Column(
                      children: [
                        SizedBox(
                          height: 64,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 16),
                            child: Row(
                              children: [
                                if (width >= 900)
                                  const SizedBox(
                                    width: 140,
                                    child: KiyoraBrand(size: 34),
                                  ),
                                IconButton(
                                  tooltip: 'Назад',
                                  onPressed: _navigation.canBack
                                      ? _navigation.back
                                      : null,
                                  icon: const Icon(Icons.chevron_left),
                                ),
                                IconButton(
                                  tooltip: 'Вперёд',
                                  onPressed: _navigation.canForward
                                      ? _navigation.forward
                                      : null,
                                  icon: const Icon(Icons.chevron_right),
                                ),
                                IconButton(
                                  tooltip: 'Главная',
                                  onPressed: () => _go(Destination.home),
                                  icon: const Icon(Icons.home_rounded),
                                ),
                                const SizedBox(width: 16),
                                Expanded(
                                  child: Center(
                                    child: ConstrainedBox(
                                      constraints: const BoxConstraints(
                                        maxWidth: 520,
                                      ),
                                      child: TextField(
                                        controller: _search,
                                        focusNode: _searchFocus,
                                        decoration: const InputDecoration(
                                          prefixIcon: Icon(Icons.search),
                                          hintText: 'Что хотите послушать?',
                                          isDense: true,
                                        ),
                                        onChanged: (value) =>
                                            _changeSearch(value, mobile: false),
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 16),
                                ProfileMenuButton(
                                  backend: b,
                                  showName: width >= 900,
                                  onSettings: () => _go(Destination.settings),
                                  onLogin: _openLogin,
                                ),
                              ],
                            ),
                          ),
                        ),
                        Expanded(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            child: LayoutBuilder(
                              builder: (context, c) {
                                final right =
                                    _panel != null && c.maxWidth >= 1184;
                                // Constrain the displayed width without changing the
                                // preferred width when the window temporarily shrinks.
                                final leftMax =
                                    (c.maxWidth -
                                            (right ? _rightWidth : 0) -
                                            480)
                                        .clamp(220.0, 420.0);
                                final leftWidth = compactLibrary
                                    ? 72.0
                                    : _leftWidth.clamp(220.0, leftMax);
                                return Row(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    SizedBox(
                                      width: leftWidth,
                                      child: Material(
                                        color: tokens.panel,
                                        borderRadius: BorderRadius.circular(8),
                                        clipBehavior: Clip.antiAlias,
                                        child: Column(
                                          children: [
                                            Row(
                                              children: [
                                                IconButton(
                                                  tooltip: forcedCompact
                                                      ? 'Открыть медиатеку'
                                                      : compactLibrary
                                                      ? 'Раскрыть медиатеку'
                                                      : 'Свернуть медиатеку',
                                                  onPressed: forcedCompact
                                                      ? () => _go(
                                                          Destination.library,
                                                        )
                                                      : () {
                                                          setState(
                                                            () => _compactLibrary =
                                                                !_compactLibrary,
                                                          );
                                                          _saveDesktopLayout();
                                                        },
                                                  icon: const Icon(
                                                    Icons.library_music,
                                                  ),
                                                ),
                                                if (!compactLibrary) ...[
                                                  const Expanded(
                                                    child: Text(
                                                      'Моя медиатека',
                                                      style: TextStyle(
                                                        fontWeight:
                                                            FontWeight.bold,
                                                      ),
                                                    ),
                                                  ),
                                                  IconButton(
                                                    tooltip: 'Создать плейлист',
                                                    onPressed: () =>
                                                        createPlaylist(
                                                          context,
                                                          b,
                                                          _navigation,
                                                        ),
                                                    icon: const Icon(Icons.add),
                                                  ),
                                                ],
                                              ],
                                            ),
                                            if (compactLibrary) ...[
                                              IconButton(
                                                tooltip: 'Медиатека',
                                                onPressed: () =>
                                                    _go(Destination.library),
                                                icon: const Icon(
                                                  Icons.music_note,
                                                ),
                                              ),
                                              IconButton(
                                                tooltip: 'Любимые композиции',
                                                onPressed: () =>
                                                    _go(Destination.favorites),
                                                icon: const Icon(
                                                  Icons.favorite,
                                                ),
                                              ),
                                              IconButton(
                                                tooltip: 'Умные плейлисты',
                                                onPressed:
                                                    b.hasLibrary &&
                                                        !b.switchingProfile
                                                    ? () =>
                                                          Navigator.of(
                                                            context,
                                                          ).push<void>(
                                                            MaterialPageRoute<
                                                              void
                                                            >(
                                                              builder: (_) =>
                                                                  SmartPlaylistsPage(
                                                                    backend: b,
                                                                    storageDirectory:
                                                                        widget
                                                                            .musicDataCacheDirectory,
                                                                  ),
                                                            ),
                                                          )
                                                    : null,
                                                icon: const Icon(
                                                  Icons.auto_awesome_outlined,
                                                ),
                                              ),
                                            ] else
                                              Expanded(
                                                child: LibraryView(
                                                  backend: b,
                                                  navigation: _navigation,
                                                  location: const MusicLocation(
                                                    Destination.library,
                                                  ),
                                                  initialFilter: _sidebarFilter,
                                                  compactSidebar: true,
                                                  onFilterChanged: (filter) {
                                                    _sidebarFilter = filter;
                                                    _saveDesktopLayout();
                                                  },
                                                ),
                                              ),
                                          ],
                                        ),
                                      ),
                                    ),
                                    if (compactLibrary)
                                      const SizedBox(width: 8)
                                    else
                                      _resize(
                                        const ValueKey(
                                          'desktop-left-panel-resize',
                                        ),
                                        (dx) => setState(
                                          () => _leftWidth = (_leftWidth + dx)
                                              .clamp(220.0, leftMax),
                                        ),
                                        onStart: () => _leftWidth = leftWidth,
                                      ),
                                    Expanded(
                                      child: Material(
                                        color: tokens.panel,
                                        borderRadius: BorderRadius.circular(8),
                                        clipBehavior: Clip.antiAlias,
                                        child: content,
                                      ),
                                    ),
                                    if (right) ...[
                                      _resize(
                                        const ValueKey(
                                          'desktop-right-panel-resize',
                                        ),
                                        (dx) => setState(
                                          () => _rightWidth = (_rightWidth - dx)
                                              .clamp(280, 400),
                                        ),
                                      ),
                                      SizedBox(
                                        width: _rightWidth,
                                        child: Material(
                                          color: tokens.panel,
                                          borderRadius: BorderRadius.circular(
                                            8,
                                          ),
                                          clipBehavior: Clip.antiAlias,
                                          child: Column(
                                            children: [
                                              Align(
                                                alignment:
                                                    Alignment.centerRight,
                                                child: IconButton(
                                                  tooltip: 'Закрыть панель',
                                                  onPressed: () {
                                                    setState(
                                                      () => _panel = null,
                                                    );
                                                    _saveDesktopLayout();
                                                  },
                                                  icon: const Icon(Icons.close),
                                                ),
                                              ),
                                              Expanded(
                                                child: _panelContent(_panel!),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ],
                                  ],
                                );
                              },
                            ),
                          ),
                        ),
                        player,
                      ],
                    ),
            ),
            bottomNavigationBar: !mobile || rail || keyboard
                ? null
                : NavigationBar(
                    selectedIndex: _mobileTab,
                    onDestinationSelected: _selectMobileTab,
                    destinations: const [
                      NavigationDestination(
                        icon: Icon(Icons.home_outlined),
                        selectedIcon: Icon(Icons.home),
                        label: 'Главная',
                      ),
                      NavigationDestination(
                        icon: Icon(Icons.search),
                        label: 'Поиск',
                      ),
                      NavigationDestination(
                        icon: Icon(Icons.library_music_outlined),
                        selectedIcon: Icon(Icons.library_music),
                        label: 'Медиатека',
                      ),
                    ],
                  ),
          ),
        ),
      );
    },
  );
  Widget _resize(
    Key key,
    ValueChanged<double> change, {
    VoidCallback? onStart,
  }) => MouseRegion(
    cursor: SystemMouseCursors.resizeColumn,
    child: GestureDetector(
      key: key,
      behavior: HitTestBehavior.opaque,
      onHorizontalDragStart: (_) => onStart?.call(),
      onHorizontalDragUpdate: (d) => change(d.delta.dx),
      onHorizontalDragEnd: (_) => _saveDesktopLayout(),

      child: const SizedBox(width: 8),
    ),
  );
}
