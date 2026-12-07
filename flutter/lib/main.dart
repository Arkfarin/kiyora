import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:material_ui/material_ui.dart';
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
import 'core/notifications/diagnostics.dart';
import 'core/notifications/user_error.dart';
import 'core/performance/frame_monitor.dart';
import 'core/theme/kiyora_theme.dart';
import 'core/theme/kiyora_motion.dart';
import 'core/widgets/selected_builder.dart';
import 'features/onboarding/onboarding.dart';
import 'features/onboarding/initial_library.dart';
import 'features/library/track_actions.dart' show setTrackFavorite;

void main() {
  WidgetsFlutterBinding.ensureInitialized();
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
  bool _windowSaveNeedsRetry = false;
  String? _pendingWidgetTrack;
  String? _pendingWidgetToken;
  String? _processedWidgetToken;
  bool _widgetFavoriteBusy = false;
  int _widgetFavoriteStateGeneration = 0;

  static final _uuidPattern = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  );

  Future<dynamic> _onHostCall(MethodCall call) async {
    if (call.method == 'widgetFavorite') {
      _receiveWidgetFavorite(call.arguments);
      return null;
    }
    throw MissingPluginException(
      'Unknown KIYORA host callback: ${call.method}',
    );
  }

  void _receiveWidgetFavorite(Object? raw) {
    if (raw is! Map) return;
    final id = raw['trackId'];
    final token = raw['token'];
    if (id is! String ||
        token is! String ||
        !_uuidPattern.hasMatch(id) ||
        !_uuidPattern.hasMatch(token) ||
        token == _processedWidgetToken ||
        token == _pendingWidgetToken) {
      return;
    }
    _pendingWidgetTrack = id;
    _pendingWidgetToken = token;
    unawaited(_applyWidgetFavorite());
  }

  Future<void> _consumeWidgetFavorite() async {
    if (!Platform.isAndroid) return;
    try {
      final request = await _host.invokeMapMethod<String, String>(
        'consumeWidgetFavorite',
      );
      _receiveWidgetFavorite(request);
    } catch (_) {
      // Widget state is optional; playback and profile restoration continue.
    }
  }

  void _widgetTrackChanged() {
    unawaited(_applyWidgetFavorite());
    unawaited(_syncWidgetFavoriteState());
  }

  Future<void> _applyWidgetFavorite() async {
    if (!Platform.isAndroid || _widgetFavoriteBusy) return;
    final trackId = _pendingWidgetTrack;
    final token = _pendingWidgetToken;
    final backend = widget.backend;
    final session = backend.session?.sessionId;
    if (trackId == null ||
        token == null ||
        session == null ||
        backend.switchingProfile ||
        !backend.hasLibrary) {
      return;
    }
    final current = backend.currentTrack.value;
    if (current == null) return; // May be restoring the last playback snapshot.
    if (current.id != trackId) {
      // A widget command from a previous profile or a replaced track cannot
      // mutate the newly selected profile's local library.
      _pendingWidgetTrack = null;
      _pendingWidgetToken = null;
      return;
    }
    _widgetFavoriteBusy = true;
    try {
      final liked = await backend.isFavorite(trackId);
      if (backend.session?.sessionId != session ||
          backend.currentTrack.value?.id != trackId ||
          _pendingWidgetToken != token) {
        return;
      }
      await setTrackFavorite(backend, trackId, !liked);
      _processedWidgetToken = token;
      await _syncWidgetFavoriteState();
    } catch (error) {
      if (backend.session?.sessionId == session) backend.reportError(error);
    } finally {
      if (_pendingWidgetToken == token) {
        _pendingWidgetTrack = null;
        _pendingWidgetToken = null;
      }
      _widgetFavoriteBusy = false;
    }
  }

  Future<void> _syncWidgetFavoriteState() async {
    if (!Platform.isAndroid) return;
    final generation = ++_widgetFavoriteStateGeneration;
    final backend = widget.backend;
    final session = backend.session?.sessionId;
    final track = backend.currentTrack.value;
    if (track == null || session == null || !backend.hasLibrary) return;
    try {
      final liked = await backend.isFavorite(track.id);
      if (!mounted ||
          generation != _widgetFavoriteStateGeneration ||
          backend.session?.sessionId != session ||
          backend.currentTrack.value?.id != track.id) {
        return;
      }
      await _host.invokeMethod<void>('widgetFavoriteState', {
        'trackId': track.id,
        'liked': liked,
      });
    } catch (_) {
      // Widgets may be unsupported on the current launcher/device.
    }
  }

  Future<void> _saveWindow() async {
    if (_windowSaveRunning || _preferences == null) return;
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
    }
  }

  final _messenger = GlobalKey<ScaffoldMessengerState>();
  bool _loading = true;
  bool _bridgeReady = false;
  Object? _startupError;
  late final AppLifecycleListener _lifecycle;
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
    if (Platform.isAndroid) unawaited(_applyWidgetFavorite());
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
    if (Platform.isAndroid) {
      _host.setMethodCallHandler(_onHostCall);
      widget.backend.currentTrack.addListener(_widgetTrackChanged);
      widget.backend.favoriteRevision.addListener(_widgetTrackChanged);
    }
    widget.backend.addListener(_showLocalProfile);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _startupStage('first_flutter_frame_scheduled');
    });
    _lifecycle = AppLifecycleListener(
      onExitRequested: () async {
        if (Platform.isAndroid) return AppExitResponse.exit;
        _exiting = true;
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
      await _preferences!.load();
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
        _windowSaveTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
          if (!_exiting) unawaited(_saveWindow());
        });
      } catch (_) {
        _reportPreferencesError('Не удалось восстановить размер окна.');
      }
    }
  }

  @override
  void dispose() {
    if (Platform.isAndroid) {
      _host.setMethodCallHandler(null);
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
    } catch (_) {
      _reportPreferencesError(
        'Не удалось сохранить настройки музыкальных данных.',
      );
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
        child: child ?? const SizedBox.shrink(),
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
                  ? InitialLibraryGate(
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
                        lastAudibleVolume:
                            _preferences?.value.lastAudibleVolume[profileId] ??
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
                            unawaited(_changeSearchHistory(profileId, queries));
                        },
                        shortcutOverrides:
                            _preferences?.value.shortcutOverrides ?? const {},
                        onShortcutOverridesChanged: (bindings) =>
                            unawaited(_changeShortcuts(bindings)),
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
