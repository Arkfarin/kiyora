import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:material_ui/material_ui.dart';
import 'package:kiyora_ui/kiyora_ui.dart' show registerObsidianFontLicense;
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';

import 'app/music_shell.dart';
import 'core/bridge/generated/frb_generated.dart';
import 'core/bridge/generated/api.dart' as api;
import 'core/bridge/generated/api/auth.dart' as auth;
import 'core/state/backend_controller.dart';
import 'core/state/ui_preferences.dart';
import 'core/state/library_bootstrap.dart';
import 'core/state/music_data_preferences.dart';
import 'core/state/music_network_policy.dart';
import 'core/state/music_data_scope.dart';
import 'core/bridge/generated/api/music_intelligence.dart' as mi;
import 'core/notifications/diagnostics.dart';
import 'core/notifications/user_error.dart';
import 'core/performance/frame_monitor.dart';
import 'core/theme/kiyora_theme.dart';
import 'core/theme/kiyora_motion.dart';
import 'core/widgets/selected_builder.dart';
import 'features/onboarding/onboarding.dart';
import 'features/onboarding/initial_library.dart';
import 'features/library/track_actions.dart' show setTrackFavorite;
import 'features/imports/import_draft_store.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  registerObsidianFontLicense();
  if (const bool.fromEnvironment('KIYORA_PROFILE')) {
    KiyoraFrameMonitor(
      budgetMicros: const int.fromEnvironment(
        'KIYORA_FRAME_BUDGET_US',
        defaultValue: 16667,
      ),
    ).install();
  }
  // The owner outlives routes and widget rebuilding. Android Activity teardown
  // must not call Backend::shutdown; native playback owns that lifetime.
  runApp(KiyoraApp(backend: BackendController()));
}

class KiyoraApp extends StatefulWidget {
  const KiyoraApp({super.key, required this.backend});
  final BackendController backend;
  @override
  State<KiyoraApp> createState() => _KiyoraAppState();
}

class _KiyoraAppState extends State<KiyoraApp> {
  static const _host = MethodChannel('io.github.arkfarin.kiyora/host');
  ThemeMode _theme = ThemeMode.system;
  KiyoraMotionIntensity _motion = KiyoraMotionIntensity.standard;
  UiPreferencesStore? _preferences;
  Future<void>? _loadingPreferences;
  bool _exiting = false;
  Timer? _windowSaveTimer;
  bool _windowSaveRunning = false;
  bool _windowSaveQueued = false;
  bool _windowSaveNeedsRetry = false;
  bool _widgetFavoriteBusy = false;
  bool _widgetFavoritePending = false;
  int _widgetFavoriteStateGeneration = 0;
  Timer? _widgetFavoriteSyncRetry;
  String? _musicDataSession;
  int _musicDataRevision = 0;

  static final _uuidPattern = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  );

  Future<dynamic> _onHostCall(MethodCall call) async {
    if (Platform.isLinux && call.method == 'windowStateChanged') {
      _scheduleWindowSave();
      return null;
    }
    if (call.method == 'widgetFavoriteAvailable') {
      unawaited(_consumeWidgetFavorite());
      return null;
    }
    throw MissingPluginException(
      'Unknown KIYORA host callback: ${call.method}',
    );
  }

  void _scheduleWindowSave() {
    if (!Platform.isLinux || _exiting || !mounted || _preferences == null) {
      return;
    }
    // GTK emits geometry/state changes. Coalesce resize drags and avoid any
    // periodic MethodChannel wakeups while the window is unchanged or hidden.
    _windowSaveTimer?.cancel();
    _windowSaveTimer = Timer(const Duration(milliseconds: 400), () {
      _windowSaveTimer = null;
      unawaited(_saveWindow());
    });
  }

  Future<void> _consumeWidgetFavorite() async {
    if (!Platform.isAndroid || !mounted) return;
    _widgetFavoritePending = true;
    if (_widgetFavoriteBusy ||
        widget.backend.session == null ||
        widget.backend.switchingProfile ||
        !widget.backend.hasLibrary ||
        widget.backend.currentTrack.value == null)
      return;
    _widgetFavoriteBusy = true;
    try {
      while (_widgetFavoritePending && mounted) {
        _widgetFavoritePending = false;
        final requests = await _host.invokeListMethod<dynamic>(
          'consumeWidgetFavorite',
        );
        for (final request in requests ?? const []) {
          if (!mounted) return;
          await _applyWidgetFavorite(request);
        }
      }
    } catch (_) {
      // Widget state is optional; playback and profile restoration continue.
    } finally {
      _widgetFavoriteBusy = false;
      if (_widgetFavoritePending && mounted) {
        unawaited(_consumeWidgetFavorite());
      }
    }
  }

  void _widgetTrackChanged() {
    if (_widgetFavoritePending) unawaited(_consumeWidgetFavorite());
    unawaited(_syncWidgetFavoriteState());
  }

  Future<void> _applyWidgetFavorite(Object? raw) async {
    if (raw is! Map) return;
    final trackId = raw['trackId'];
    final owner = raw['owner'];
    final profile = raw['profileId'];
    final session = raw['sessionId'];
    final token = raw['token'];
    if (trackId is! String ||
        owner is! String ||
        profile is! String ||
        session is! String ||
        token is! String ||
        ![trackId, owner, profile, session, token].every(_uuidPattern.hasMatch))
      return;
    final backend = widget.backend;
    bool current() =>
        mounted &&
        !backend.switchingProfile &&
        backend.hasLibrary &&
        backend.session?.sessionId == session &&
        backend.session?.profileId == profile &&
        backend.currentTrack.value?.id == trackId;
    if (!current()) return;
    try {
      final liked = await backend.isFavorite(trackId);
      if (!current()) return;
      final valid = await _host.invokeMethod<bool>('widgetFavoriteCurrent', {
        'owner': owner,
        'trackId': trackId,
        'profileId': profile,
        'sessionId': session,
      });
      if (valid != true || !current()) return;
      await setTrackFavorite(backend, trackId, !liked);
      await _syncWidgetFavoriteState();
    } catch (error) {
      if (current()) backend.reportError(error);
    }
  }

  Future<void> _syncWidgetFavoriteState({bool retry = true}) async {
    if (!Platform.isAndroid || !mounted) return;
    _widgetFavoriteSyncRetry?.cancel();
    final generation = ++_widgetFavoriteStateGeneration;
    final backend = widget.backend;
    final session = backend.session?.sessionId;
    final profile = backend.session?.profileId;
    final track = backend.currentTrack.value;
    if (track == null ||
        session == null ||
        profile == null ||
        !backend.hasLibrary ||
        backend.switchingProfile)
      return;
    try {
      final target = {
        'trackId': track.id,
        'profileId': profile,
        'sessionId': session,
      };
      final owner = await _host.invokeMethod<String>(
        'widgetFavoriteTarget',
        target,
      );
      if (owner == null) {
        if (retry && mounted && generation == _widgetFavoriteStateGeneration) {
          _widgetFavoriteSyncRetry = Timer(const Duration(seconds: 1), () {
            unawaited(_syncWidgetFavoriteState(retry: false));
          });
        }
        return;
      }
      final liked = await backend.isFavorite(track.id);
      if (!mounted ||
          generation != _widgetFavoriteStateGeneration ||
          backend.session?.sessionId != session ||
          backend.session?.profileId != profile ||
          backend.switchingProfile ||
          backend.currentTrack.value?.id != track.id) {
        return;
      }
      await _host.invokeMethod<void>('widgetFavoriteState', {
        ...target,
        'owner': owner,
        'liked': liked,
      });
    } catch (_) {
      // Widgets may be unsupported on the current launcher/device.
    }
  }

  Future<void> _saveWindow() async {
    if (_preferences == null || _exiting) return;
    if (_windowSaveRunning) {
      _windowSaveQueued = true;
      return;
    }
    _windowSaveRunning = true;
    try {
      final window = await _host.invokeMapMethod<String, dynamic>(
        'windowState',
      );
      if (window == null || _exiting || !mounted) return;
      final current = _preferences!.value;
      if (_windowSaveNeedsRetry ||
          window['width'] != current.width ||
          window['height'] != current.height ||
          window['maximized'] != current.maximized ||
          window['fullscreen'] != current.fullscreen ||
          window['minimized'] != current.minimized) {
        await _preferences!.setWindow(window);
        _windowSaveNeedsRetry = false;
      }
    } catch (_) {
      _windowSaveNeedsRetry = true;
      debugPrint('KIYORA: unable to save window preferences');
    } finally {
      _windowSaveRunning = false;
      if (_windowSaveQueued) {
        _windowSaveQueued = false;
        _scheduleWindowSave();
      }
    }
  }

  final _messenger = GlobalKey<ScaffoldMessengerState>();
  bool _loading = true;
  bool _bridgeReady = false;
  Object? _startupError;
  late final AppLifecycleListener _lifecycle;
  bool _uiVisible = true;
  auth.Operation? _raiseOperation;
  Future<void>? _raiseWatcher;
  final Stopwatch _startupTimer = Stopwatch()..start();

  void _startupStage(String stage) {
    if (!const bool.fromEnvironment('KIYORA_PROFILE')) return;
    stdout.writeln(
      jsonEncode({
        'kind': 'kiyora_startup',
        'stage': stage,
        'since_dart_app_init_ms': _startupTimer.elapsedMilliseconds,
      }),
    );
  }

  void _showLocalProfile() {
    _observeMusicDataSession();
    if (Platform.isAndroid && _widgetFavoritePending)
      unawaited(_consumeWidgetFavorite());
    if (!mounted || !_loading || widget.backend.session == null) return;
    // Local data is usable as soon as api.initialize returns. Remaining
    // snapshot, auth status and network work can continue without holding a
    // fullscreen spinner over the entire application.
    setState(() => _loading = false);
    _startupStage('local_profile_available');
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _startupStage('local_shell_frame_scheduled');
    });
  }

  @override
  void initState() {
    super.initState();
    _uiVisible = _isUiVisible(WidgetsBinding.instance.lifecycleState);
    if (Platform.isAndroid || Platform.isLinux) {
      _host.setMethodCallHandler(_onHostCall);
    }
    if (Platform.isAndroid) {
      widget.backend.currentTrack.addListener(_widgetTrackChanged);
      widget.backend.favoriteRevision.addListener(_widgetTrackChanged);
    }
    widget.backend.addListener(_showLocalProfile);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _startupStage('first_flutter_frame_scheduled');
    });
    _lifecycle = AppLifecycleListener(
      onStateChange: (state) {
        if (!mounted) return;
        final visible = _isUiVisible(state);
        if (_uiVisible != visible) setState(() => _uiVisible = visible);
      },
      onExitRequested: () async {
        if (Platform.isAndroid) return AppExitResponse.exit;
        _exiting = true;
        _windowSaveTimer?.cancel();
        if (Platform.isLinux) {
          try {
            await _loadingPreferences;
            final window = await _host.invokeMapMethod<String, dynamic>(
              'windowState',
            );
            if (window != null) await _preferences?.setWindow(window);
          } catch (_) {
            // Saving presentation settings must never strand a closing player.
            debugPrint('KIYORA: unable to save window preferences');
          }
          try {
            await _preferences?.flush();
          } catch (_) {
            debugPrint('KIYORA: unable to finish saving interface preferences');
          }
        }
        try {
          await widget.backend.close();
          return AppExitResponse.exit;
        } catch (e) {
          _exiting = false;
          if (mounted) setState(() => _startupError = e);
          return AppExitResponse.cancel;
        }
      },
    );
    unawaited(_initialize());
  }

  static bool _isUiVisible(AppLifecycleState? state) =>
      state == null ||
      state == AppLifecycleState.resumed ||
      state == AppLifecycleState.inactive;

  Future<void> _initialize() async {
    setState(() {
      _loading = true;
      _startupError = null;
    });
    try {
      if (Platform.isLinux || Platform.isAndroid) {
        await (_loadingPreferences ??= _loadPreferences());
      }
      _startupStage('preferences_ready');
      if (_exiting || !mounted) return;
      final root = File(Platform.resolvedExecutable).parent.path;
      if (!_bridgeReady) {
        final library =
            Platform.environment['KIYORA_NATIVE_LIBRARY'] ??
            (Platform.isWindows
                ? '$root/kiyora_flutter_bridge.dll'
                : Platform.isAndroid
                ? 'libkiyora_flutter_bridge.so'
                : '$root/lib/libkiyora_flutter_bridge.so');
        await RustLib.init(externalLibrary: ExternalLibrary.open(library));
        _bridgeReady = true;
      }
      _startupStage('rust_bridge_ready');
      if (_exiting || !mounted) return;
      final window = Platform.isWindows
          ? await _host.invokeMethod<int>('windowHandle')
          : null;
      await widget.backend.start(
        resources: root,
        windowHandle: window == null ? null : BigInt.from(window),
      );
      _startupStage('backend_ready');
      _observeMusicDataSession();
      if (Platform.isAndroid) {
        await _consumeWidgetFavorite();
        unawaited(_syncWidgetFavoriteState());
      }
      if (_exiting || !mounted) return;
      if (!Platform.isAndroid) _raiseWatcher ??= _watchWindowRaise();
    } catch (e) {
      if (mounted) setState(() => _startupError = e);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _watchWindowRaise() async {
    auth.Operation? operation;
    try {
      operation = await auth.Operation.newInstance();
      if (!mounted || _exiting) return;
      _raiseOperation = operation;
      while (mounted && !_exiting) {
        final requested = await api.waitWindowRaiseRequest(
          operation: operation,
        );
        if (!requested || !mounted || _exiting) return;
        await _host.invokeMethod<void>('raise');
      }
    } catch (e) {
      if (mounted && !_exiting) {
        _reportPreferencesError(
          'Не удалось поднять окно по системной команде: $e',
        );
      }
    } finally {
      if (identical(_raiseOperation, operation)) _raiseOperation = null;
      await operation?.cancel();
    }
  }

  Future<void> _loadPreferences() async {
    try {
      if (Platform.isAndroid) {
        final directory = await _host.invokeMethod<String>(
          'preferencesDirectory',
        );
        if (directory == null || directory.isEmpty) {
          throw const FileSystemException(
            'Configuration directory unavailable',
          );
        }
        _preferences = UiPreferencesStore(
          File('$directory/ui-preferences.json'),
        );
      } else {
        _preferences = UiPreferencesStore.linux();
      }
      ImportDraftStore.applicationDataDirectory =
          _preferences!.file.parent.path;
      await _preferences!.load();
      widget.backend.configureProfileLocalData(_preferences!);
      await KiyoraDiagnostics.instance.configure(
        File('${_preferences!.file.parent.path}/diagnostics.jsonl'),
      );
      _theme = ThemeMode.values.byName(_preferences!.value.theme);
      _motion = KiyoraMotionIntensity.values.byName(
        _preferences!.value.motionIntensity,
      );
    } catch (_) {
      _reportPreferencesError('Не удалось восстановить настройки интерфейса.');
    }
    // The Linux runner maps its first frame after receiving geometry, including
    // defaults when reading the settings failed. This avoids a Wayland resize
    // racing the initial surface configure.
    if (Platform.isLinux && !_exiting && mounted) {
      try {
        final window = _preferences?.value ?? const UiPreferences();
        await _host.invokeMethod<void>('restoreWindow', {
          'width': window.width,
          'height': window.height,
          'maximized': window.maximized,
          'fullscreen': window.fullscreen,
          'minimized': window.minimized,
        });
        // The Linux runner notifies us of actual GTK geometry/state changes.
        // Saving on close remains the final authority for the last window state.
      } catch (_) {
        _reportPreferencesError('Не удалось восстановить размер окна.');
      }
    }
  }

  @override
  void dispose() {
    _widgetFavoriteSyncRetry?.cancel();
    if (Platform.isAndroid || Platform.isLinux) {
      _host.setMethodCallHandler(null);
    }
    if (Platform.isAndroid) {
      widget.backend.currentTrack.removeListener(_widgetTrackChanged);
      widget.backend.favoriteRevision.removeListener(_widgetTrackChanged);
    }
    widget.backend.removeListener(_showLocalProfile);
    final raiseOperation = _raiseOperation;
    if (raiseOperation != null) unawaited(raiseOperation.cancel());
    _windowSaveTimer?.cancel();
    _lifecycle.dispose();
    super.dispose();
  }

  void _reportPreferencesError(String message) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _messenger.currentState?.showSnackBar(SnackBar(content: Text(message)));
    });
  }

  Future<void> _changeTheme(ThemeMode mode) async {
    setState(() => _theme = mode);
    if (!Platform.isLinux && !Platform.isAndroid) return;
    try {
      if (_preferences == null) {
        await _loadPreferences();
        // Restore may update _theme; the user's explicit choice wins.
        if (mounted) setState(() => _theme = mode);
      }
      if (_preferences == null) {
        throw const FileSystemException('Configuration directory unavailable');
      }
      await _preferences!.setTheme(mode.name);
    } catch (_) {
      _reportPreferencesError(
        'Не удалось сохранить тему. Проверьте доступ к папке настроек.',
      );
    }
  }

  Future<void> _changeMotion(KiyoraMotionIntensity intensity) async {
    setState(() => _motion = intensity);
    try {
      final store = _preferences;
      if (store == null)
        throw const FileSystemException('Preferences unavailable');
      await store.setMotionIntensity(intensity.name);
    } catch (_) {
      _reportPreferencesError('Не удалось сохранить интенсивность анимаций.');
    }
  }

  Future<void> _changeMusicData(MusicDataPreferences preferences) async {
    try {
      final store = _preferences;
      if (store == null)
        throw const FileSystemException('Preferences unavailable');
      await store.setMusicData(preferences);
      if (mounted) setState(() {});
      _musicDataSession = null;
      _observeMusicDataSession();
    } catch (_) {
      _reportPreferencesError(
        'Не удалось сохранить настройки музыкальных данных.',
      );
    }
  }

  void _observeMusicDataSession() {
    if (!mounted || !_bridgeReady) return;
    final session = widget.backend.session?.sessionId;
    if (session == _musicDataSession) return;
    _musicDataSession = session;
    final generation = ++_musicDataRevision;
    if (session != null && _preferences != null) {
      unawaited(_configureMusicData(session, generation));
    }
  }

  Future<void> _configureMusicData(String session, int generation) async {
    final preferences = _preferences?.value.musicData;
    if (preferences == null) return;
    final allowed = await MusicNetworkPolicy.allowsExternalLookup(preferences);
    if (!mounted ||
        generation != _musicDataRevision ||
        widget.backend.session?.sessionId != session)
      return;
    final artist =
        allowed && (preferences.artistPhotos || preferences.extraInfo);
    final release = allowed && (preferences.albumArt || artist);
    final musicBrainz =
        release && preferences.providerEnabled(MusicDataProvider.musicBrainz);
    final settings = mi.MusicIntelligenceSettings(
      lrclib: preferences.providerEnabled(MusicDataProvider.lrclib),
      musicBrainz: musicBrainz,
      coverArtArchive:
          allowed &&
          preferences.albumArt &&
          musicBrainz &&
          preferences.providerEnabled(MusicDataProvider.coverArtArchive),
      wikidata:
          artist &&
          musicBrainz &&
          preferences.providerEnabled(MusicDataProvider.wikidata),
      wikimedia:
          allowed &&
          preferences.artistPhotos &&
          musicBrainz &&
          preferences.providerEnabled(MusicDataProvider.commons),
    );
    try {
      await mi.configureMusicIntelligence(
        sessionId: session,
        settings: settings,
      );
    } catch (error) {
      // Enrichment is optional; failure does not stop the local library/audio.
      if (mounted &&
          generation == _musicDataRevision &&
          widget.backend.session?.sessionId == session &&
          preferences.enabled) {
        _reportPreferencesError(
          'Не удалось включить внешние музыкальные источники.',
        );
      }
    }
  }

  Future<void> _saveDesktopLayout(
    String profileId,
    DesktopLayout layout,
  ) async {
    try {
      await _preferences?.setDesktopLayout(profileId, layout);
    } catch (_) {
      _reportPreferencesError('Не удалось сохранить расположение панелей.');
    }
  }

  Future<void> _changeSearchHistory(
    String profileId,
    List<String> queries,
  ) async {
    try {
      await _preferences?.setSearchHistory(profileId, queries);
    } catch (_) {
      _reportPreferencesError('Не удалось сохранить историю поиска.');
    }
  }

  Future<void> _changePinnedPlaylists(
    String profileId,
    List<String> playlistIds,
  ) async {
    try {
      await _preferences?.setPinnedPlaylistIds(profileId, playlistIds);
    } catch (_) {
      _reportPreferencesError('Не удалось сохранить закреплённые плейлисты.');
    }
  }

  Future<void> _changeShortcuts(Map<String, String> bindings) async {
    try {
      final store = _preferences;
      if (store == null)
        throw const FileSystemException('Preferences unavailable');
      await store.setShortcutOverrides(bindings);
    } catch (_) {
      _reportPreferencesError('Не удалось сохранить горячие клавиши.');
    }
  }

  Future<void> _rememberLastAudibleVolume(String profileId, double gain) async {
    try {
      final store = _preferences;
      if (store == null)
        throw const FileSystemException('Preferences unavailable');
      await store.setLastAudibleVolume(profileId, gain);
    } catch (_) {
      _reportPreferencesError(
        'Не удалось сохранить громкость до выключения звука.',
      );
    }
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    scaffoldMessengerKey: _messenger,
    title: 'KIYORA',
    debugShowCheckedModeBanner: false,
    theme: kiyoraTheme(Brightness.light, motion: _motion),
    darkTheme: kiyoraTheme(Brightness.dark, motion: _motion),
    themeMode: _theme,
    builder: (context, child) {
      final theme = Theme.of(context);
      final dark = theme.brightness == Brightness.dark;
      return AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle(
          statusBarColor: theme.scaffoldBackgroundColor,
          statusBarIconBrightness: dark ? Brightness.light : Brightness.dark,
          statusBarBrightness: theme.brightness,
          systemNavigationBarColor: theme.scaffoldBackgroundColor,
          systemNavigationBarIconBrightness: dark
              ? Brightness.light
              : Brightness.dark,
        ),
        child: TickerMode(
          enabled: _uiVisible,
          child: child ?? const SizedBox.shrink(),
        ),
      );
    },
    home: _loading
        ? const InitialLibraryScreen(
            stage: LibraryBootstrapStage.openingLocalDatabase,
          )
        : _startupError != null
        ? Scaffold(
            body: SafeArea(
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 520),
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Text(
                          'Не удалось открыть KIYORA',
                          style: TextStyle(
                            fontSize: 24,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(height: 16),
                        Text(userErrorMessage(_startupError)),
                        const SizedBox(height: 24),
                        FilledButton(
                          onPressed: _initialize,
                          child: const Text('Повторить'),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          )
        : SelectedBuilder(
            listenable: widget.backend,
            select: () => (
              widget.backend.session?.sessionId,
              widget.backend.session?.profileId,
              widget.backend.hasLibrary,
            ),
            builder: (context, _) {
              final profileId = widget.backend.session?.profileId;
              return widget.backend.hasLibrary
                  ? MusicDataScope(
                      preferences:
                          _preferences?.value.musicData ??
                          const MusicDataPreferences(),
                      cacheDirectory: _preferences?.file.parent.path,
                      child: InitialLibraryGate(
                        key: ValueKey(
                          'bootstrap-${widget.backend.session?.sessionId}',
                        ),
                        backend: widget.backend,
                        child: MusicShell(
                          key: ValueKey(widget.backend.session?.sessionId),
                          backend: widget.backend,
                          themeMode: _theme,
                          onThemeChanged: _changeTheme,
                          motionIntensity: _motion,
                          onMotionIntensityChanged: _changeMotion,
                          musicDataPreferences:
                              _preferences?.value.musicData ??
                              const MusicDataPreferences(),
                          musicDataCacheDirectory:
                              _preferences?.file.parent.path,
                          onMusicDataPreferencesChanged: (preferences) =>
                              unawaited(_changeMusicData(preferences)),
                          desktopLayout:
                              _preferences?.value.desktopLayouts[profileId] ??
                              const DesktopLayout(),
                          onDesktopLayoutChanged: (layout) {
                            if (profileId != null && Platform.isLinux) {
                              unawaited(_saveDesktopLayout(profileId, layout));
                            }
                          },
                          searchHistory:
                              _preferences?.value.searchHistory[profileId] ??
                              const [],
                          pinnedPlaylistIds:
                              _preferences
                                  ?.value
                                  .pinnedPlaylistIds[profileId] ??
                              const [],
                          onPinnedPlaylistIdsChanged: (ids) {
                            if (profileId != null) {
                              unawaited(_changePinnedPlaylists(profileId, ids));
                            }
                          },
                          lastAudibleVolume:
                              _preferences
                                  ?.value
                                  .lastAudibleVolume[profileId] ??
                              0.7,
                          onLastAudibleVolumeChanged: (gain) {
                            if (profileId != null) {
                              unawaited(
                                _rememberLastAudibleVolume(profileId, gain),
                              );
                            }
                          },
                          onSearchHistoryChanged: (queries) {
                            if (profileId != null)
                              unawaited(
                                _changeSearchHistory(profileId, queries),
                              );
                          },
                          shortcutOverrides:
                              _preferences?.value.shortcutOverrides ?? const {},
                          onShortcutOverridesChanged: (bindings) =>
                              unawaited(_changeShortcuts(bindings)),
                        ),
                      ),
                    )
                  : Scaffold(
                      body: SafeArea(
                        child: Onboarding(backend: widget.backend),
                      ),
                    );
            },
          ),
  );
}
