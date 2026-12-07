import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/bridge/generated/api.dart' as api;
import '../../core/bridge/generated/api/auth.dart' as auth;
import '../../core/bridge/generated/api/offline.dart' as offline;
import '../../core/bridge/generated/api/vault.dart' as vault;
import '../../core/state/backend_controller.dart';
import '../../core/state/music_data_preferences.dart';
import '../../core/state/music_data_scope.dart';
import '../../core/state/lyrics_cache.dart';
import '../../core/state/enrichment_cache.dart';
import '../../core/shortcuts/music_shortcuts.dart';
import 'shortcut_settings.dart';
import 'audio_controls_page.dart';
import 'music_data_settings.dart';
import 'discord_presence_settings.dart';
import 'profile_menu.dart';
import 'diagnostics_view.dart';
import 'downloads_view.dart';
import 'release_updates.dart';
import '../stats/kiyora_wrapped_page.dart';
import '../stats/smart_playlists_page.dart';
import '../library/track_details.dart';
import '../../core/notifications/user_error.dart';
import '../../core/theme/kiyora_theme.dart';
import '../../core/theme/kiyora_motion.dart';

class SettingsView extends StatefulWidget {
  const SettingsView({
    super.key,
    required this.backend,
    required this.themeMode,
    required this.onThemeChanged,
    this.motionIntensity = KiyoraMotionIntensity.standard,
    this.onMotionIntensityChanged,
    this.musicDataPreferences = const MusicDataPreferences(),
    this.onMusicDataPreferencesChanged,
    this.onLogin,
    this.mobile = false,
    this.shortcutRegistry,
    this.onShortcutOverridesChanged,
  });
  final BackendController backend;
  final ThemeMode themeMode;
  final ValueChanged<ThemeMode> onThemeChanged;
  final KiyoraMotionIntensity motionIntensity;
  final ValueChanged<KiyoraMotionIntensity>? onMotionIntensityChanged;
  final MusicDataPreferences musicDataPreferences;
  final ValueChanged<MusicDataPreferences>? onMusicDataPreferencesChanged;
  final VoidCallback? onLogin;
  final bool mobile;
  final MusicShortcutRegistry? shortcutRegistry;
  final ValueChanged<Map<String, String>>? onShortcutOverridesChanged;
  @override
  State<SettingsView> createState() => _SettingsViewState();
}

class _SettingsViewState extends State<SettingsView> {
  offline.Cache? _cache;
  api.AudioEffects? _audioEffects;
  String? _audioSession;
  int _audioRequest = 0;
  bool _audioLoading = false;
  bool _audioSaving = false;
  String? _cacheSession;
  (String?, bool)? _observedCacheContext;
  bool _cacheLoading = false;
  int _cacheRequest = 0;
  BackendController get b => widget.backend;

  @override
  void initState() {
    super.initState();
    b.addListener(_observeCacheContext);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _observeCacheContext();
    });
  }

  @override
  void didUpdateWidget(covariant SettingsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.backend != widget.backend) {
      oldWidget.backend.removeListener(_observeCacheContext);
      widget.backend.addListener(_observeCacheContext);
      _observedCacheContext = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _observeCacheContext();
      });
    }
  }

  @override
  void dispose() {
    _cacheRequest++;
    _audioRequest++;
    b.removeListener(_observeCacheContext);
    super.dispose();
  }

  void _observeCacheContext() {
    final contextKey = (b.session?.sessionId, b.hasLibrary);
    if (_observedCacheContext == contextKey) return;
    _observedCacheContext = contextKey;
    _cacheRequest++;
    _audioRequest++;
    setState(() {
      _cache = null;
      _cacheSession = null;
      _cacheLoading = false;
      _audioEffects = null;
      _audioSession = null;
      _audioLoading = false;
      _audioSaving = false;
    });
    if (contextKey.$1 != null && contextKey.$2) {
      unawaited(_loadCache());
      unawaited(_loadAudioEffects());
    }
  }

  Future<void> _loadAudioEffects() async {
    final session = b.session?.sessionId;
    if (session == null || !b.hasLibrary) return;
    final version = ++_audioRequest;
    setState(() => _audioLoading = true);
    try {
      final effects = await api.audioEffects(sessionId: session);
      if (mounted &&
          b.session?.sessionId == session &&
          version == _audioRequest) {
        setState(() {
          _audioEffects = effects;
          _audioSession = session;
        });
      }
    } catch (_) {
      // Audio settings remain optional when a platform's native runtime is
      // unavailable. Do not block playback or other settings on this read.
    } finally {
      if (mounted &&
          b.session?.sessionId == session &&
          version == _audioRequest) {
        setState(() => _audioLoading = false);
      }
    }
  }

  Future<void> _setAudioEffects({int? crossfadeMs, bool? normalization}) async {
    final session = b.session?.sessionId;
    final current = _audioEffects;
    if (!mounted ||
        session == null ||
        _audioSession != session ||
        current == null ||
        _audioSaving ||
        b.switchingProfile)
      return;
    final targetFade = crossfadeMs ?? current.crossfadeMs;
    final targetNormalization = normalization ?? current.normalization;
    if (targetFade == current.crossfadeMs &&
        targetNormalization == current.normalization)
      return;
    final version = ++_audioRequest;
    setState(() => _audioSaving = true);
    try {
      final updated = await api.setAudioEffects(
        sessionId: session,
        crossfadeMs: targetFade,
        normalization: targetNormalization,
      );
      if (mounted &&
          b.session?.sessionId == session &&
          version == _audioRequest) {
        setState(() => _audioEffects = updated);
      }
    } catch (error) {
      if (mounted &&
          b.session?.sessionId == session &&
          version == _audioRequest) {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(SnackBar(content: Text(userErrorMessage(error))));
      }
    } finally {
      if (mounted &&
          b.session?.sessionId == session &&
          version == _audioRequest) {
        setState(() => _audioSaving = false);
      }
    }
  }

  /// Cache stats are local and should populate automatically on profile open.
  /// A cache read or quota change must not block unrelated player controls.
  Future<void> _loadCache({BigInt? quota}) async {
    final session = b.session?.sessionId;
    if (session == null || !b.hasLibrary) return;
    final version = ++_cacheRequest;
    if (mounted) setState(() => _cacheLoading = true);
    try {
      final operation = await auth.Operation.newInstance();
      try {
        if (!mounted ||
            b.session?.sessionId != session ||
            version != _cacheRequest)
          return;
        final cache = await offline.cache(
          sessionId: session,
          quotaBytes: quota,
          operation: operation,
        );
        if (mounted &&
            b.session?.sessionId == session &&
            version == _cacheRequest) {
          setState(() {
            _cache = cache;
            _cacheSession = session;
          });
        }
      } finally {
        await operation.cancel();
      }
    } catch (error) {
      if (mounted &&
          b.session?.sessionId == session &&
          version == _cacheRequest &&
          quota != null) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(userErrorMessage(error))));
      }
    } finally {
      if (mounted &&
          b.session?.sessionId == session &&
          version == _cacheRequest) {
        setState(() => _cacheLoading = false);
      }
    }
  }

  Future<void> _chooseQuota() async {
    final session = b.sessionId;
    final selected = await showDialog<int>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('Размер кэша'),
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(24, 0, 24, 12),
            child: Text(
              'Уменьшение лимита может удалить незакреплённые файлы. Закреплённая музыка сохранится.',
            ),
          ),
          for (final gib in [1, 2, 5, 10, 20, 50])
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, gib),
              child: Text('$gib ГиБ'),
            ),
        ],
      ),
    );
    if (selected != null &&
        mounted &&
        !b.busy &&
        !_cacheLoading &&
        b.session?.sessionId == session) {
      await _loadCache(quota: BigInt.from(selected * 1024 * 1024 * 1024));
    }
  }

  Future<void> _openProject() async {
    const url = 'https://github.com/Arkfarin/kiyora';
    try {
      if (Platform.isAndroid) {
        await const MethodChannel('io.github.arkfarin.kiyora/host')
            .invokeMethod<void>('openProjectPage');
        return;
      }
      if (Platform.isLinux) {
        final result = await Process.run('xdg-open', [url]);
        if (result.exitCode == 0) return;
      }
    } catch (_) {
      // The repository is still accessible when a browser is unavailable.
    }
    await Clipboard.setData(const ClipboardData(text: url));
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Ссылка скопирована')));
    }
  }

  /// Remove provider-fetched public information for this profile. Lyrics the
  /// listener edited manually are preserved by the separate lyrics store.
  Future<void> _clearExternalDataCache() async {
    final session = b.session?.sessionId;
    final profile = b.session?.profileId;
    final root = MusicDataScope.maybeOf(context)?.cacheDirectory;
    if (session == null ||
        profile == null ||
        root == null ||
        b.switchingProfile) {
      return;
    }
    try {
      await Future.wait<void>([
        LyricsCacheStore(directory: root, profileId: profile)
            .clearExternalOnly(),
        EnrichmentCacheStore(directory: root, profileId: profile).clear(),
      ]);
      if (mounted && b.session?.sessionId == session) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(
            content: Text(
              'Кеш внешних музыкальных данных очищен. Ваши тексты и правки сохранены.',
            ),
          ),
        );
      }
    } catch (error) {
      if (mounted && b.session?.sessionId == session) {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(SnackBar(content: Text(userErrorMessage(error))));
      }
    }
  }

  /// A manual refresh is scoped to the current track. The details panel uses
  /// the existing provider policy and bounded Rust scheduler on demand.
  Future<void> _refreshCurrentTrackInfo() async {
    final session = b.session?.sessionId;
    final track = b.currentTrack.value;
    if (session == null || track == null || b.switchingProfile) return;
    await showTrackDetailsSheet(context, b, track);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: b,
    builder: (context, _) => Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760),
        child: ListTileTheme(
          data: ListTileTheme.of(context).copyWith(
            dense: true,
            minVerticalPadding: KiyoraMetrics.space8,
            minLeadingWidth: KiyoraMetrics.iconLarge,
            horizontalTitleGap: KiyoraMetrics.space12,
            iconColor: KiyoraColors.of(context).secondary,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: KiyoraMetrics.space8,
            ),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(KiyoraMetrics.surfaceRadius),
            ),
          ),
          child: ListView(
            padding: EdgeInsets.all(
              widget.mobile ||
                      MediaQuery.sizeOf(context).width <
                          KiyoraMetrics.mobileBreakpoint
                  ? KiyoraMetrics.space16
                  : KiyoraMetrics.space24,
            ),
            children: [
              if (!widget.mobile) ...[
                Text(
                  'Настройки',
                  style: Theme.of(context).textTheme.headlineSmall,
                ),
                const SizedBox(height: KiyoraMetrics.space24),
              ],
              _title('Аккаунт'),
              Text(
                'Выберите профиль или создайте новый. Медиатеки каждого профиля сохраняются отдельно.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: KiyoraMetrics.space12),
              RadioGroup<String>(
                groupValue: b.session?.profileId,
                onChanged: (id) {
                  if (!b.busy && id != null) b.chooseProfile(id);
                },
                child: Column(
                  children: [
                    for (final profile in b.profiles)
                      RadioListTile<String>(
                        value: profile.id,
                        title: Text(profile.label),
                        dense: true,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: KiyoraMetrics.space8,
                        ),
                        enabled: !b.busy,
                        secondary: PopupMenuButton<String>(
                          enabled: !b.busy,
                          onSelected: (value) async {
                            if (value == 'rename') {
                              await showRenameProfileDialog(
                                context,
                                b,
                                profile.id,
                                profile.label,
                              );
                            } else {
                              await confirmDeleteProfile(
                                context,
                                b,
                                profile.id,
                                profile.label,
                              );
                            }
                          },
                          itemBuilder: (_) => const [
                            PopupMenuItem(
                              value: 'rename',
                              child: Text('Переименовать'),
                            ),
                            PopupMenuItem(
                              value: 'delete',
                              child: Text('Удалить'),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
              ListTile(
                leading: const Icon(Icons.person_add_alt_1_outlined),
                title: const Text('Добавить профиль'),
                onTap: b.busy
                    ? null
                    : () => showCreateProfileDialog(context, b),
              ),
              ListTile(
                title: const Text('Подключиться снова'),
                subtitle: Text(_connectionLabel(b.details?.connection)),
                trailing: const Icon(Icons.refresh),
                onTap: b.busy ? null : b.reconnect,
              ),
              ListTile(
                leading: const Icon(Icons.logout),
                title: const Text('Выйти из Telegram'),
                subtitle: const Text(
                  'Локальная медиатека останется на устройстве',
                ),
                onTap: b.busy ? null : () => confirmTelegramLogout(context, b),
              ),
              if (widget.onLogin != null &&
                  b.hasLibrary &&
                  b.authorization is! auth.Authorization_Ready)
                ListTile(
                  leading: const Icon(Icons.login),
                  title: const Text('Войти в Telegram'),
                  subtitle: const Text('Для синхронизации музыки'),
                  onTap: b.busy ? null : widget.onLogin,
                ),
              const Divider(height: KiyoraMetrics.space32),
              _title('Оформление'),
              DropdownButtonFormField<ThemeMode>(
                initialValue: widget.themeMode,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Тема'),
                items: const [
                  DropdownMenuItem(
                    value: ThemeMode.system,
                    child: Text('Как в системе'),
                  ),
                  DropdownMenuItem(
                    value: ThemeMode.dark,
                    child: Text('Тёмная'),
                  ),
                  DropdownMenuItem(
                    value: ThemeMode.light,
                    child: Text('Светлая'),
                  ),
                ],
                onChanged: (value) {
                  if (value != null) widget.onThemeChanged(value);
                },
              ),
              DropdownButtonFormField<KiyoraMotionIntensity>(
                key: ValueKey(widget.motionIntensity),
                initialValue: widget.motionIntensity,
                isExpanded: true,
                decoration: const InputDecoration(
                  labelText: 'Интенсивность анимаций',
                ),
                items: [
                  for (final intensity in KiyoraMotionIntensity.values)
                    DropdownMenuItem(
                      value: intensity,
                      child: Text(intensity.label),
                    ),
                ],
                onChanged: (value) {
                  if (value != null)
                    widget.onMotionIntensityChanged?.call(value);
                },
              ),
              if (!widget.mobile) ...[
                ListTile(
                  leading: const Icon(Icons.keyboard_outlined),
                  title: const Text('Горячие клавиши'),
                  subtitle: const Text(
                    'Настроить сочетания и открыть шпаргалку (Ctrl+/)',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => showDialog<void>(
                    context: context,
                    builder: (_) => ShortcutSettingsDialog(
                      registry:
                          widget.shortcutRegistry ?? MusicShortcutRegistry(),
                      onChanged: widget.onShortcutOverridesChanged ?? (_) {},
                    ),
                  ),
                ),
              ],
              const Divider(height: KiyoraMetrics.space32),
              _title('Воспроизведение'),
              DropdownButtonFormField<int>(
                key: ValueKey((
                  b.session?.sessionId,
                  _audioEffects?.crossfadeMs,
                )),
                isExpanded: true,
                initialValue: _audioSession == b.session?.sessionId
                    ? _audioEffects?.crossfadeMs
                    : null,
                decoration: const InputDecoration(
                  labelText: 'Crossfade между треками',
                ),
                items: const [
                  DropdownMenuItem(value: 0, child: Text('Выключен (Gapless)')),
                  DropdownMenuItem(value: 500, child: Text('0,5 секунды')),
                  DropdownMenuItem(value: 1000, child: Text('1 секунда')),
                  DropdownMenuItem(value: 2000, child: Text('2 секунды')),
                  DropdownMenuItem(value: 3000, child: Text('3 секунды')),
                  DropdownMenuItem(value: 5000, child: Text('5 секунд')),
                ],
                onChanged:
                    _audioSaving ||
                        _audioLoading ||
                        _audioEffects == null ||
                        b.switchingProfile
                    ? null
                    : (value) {
                        if (value != null)
                          unawaited(_setAudioEffects(crossfadeMs: value));
                      },
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Нормализация громкости'),
                subtitle: const Text(
                  'Мягкое выравнивание уровня между композициями',
                ),
                value: _audioEffects?.normalization ?? false,
                onChanged:
                    _audioSaving ||
                        _audioLoading ||
                        _audioEffects == null ||
                        b.switchingProfile
                    ? null
                    : (value) =>
                          unawaited(_setAudioEffects(normalization: value)),
              ),
              Text(
                _audioLoading
                    ? 'Загрузка аудионастроек…'
                    : 'Crossfade работает, когда следующий трек подготовлен. '
                          'Иначе сохраняется обычный Gapless. Настройки локальны для профиля.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.equalizer_rounded),
                title: const Text('Эквалайзер и таймер сна'),
                subtitle: const Text(
                  '10-полосная настройка звука, пресеты, автоматическая пауза',
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: !b.hasLibrary || b.switchingProfile
                    ? null
                    : () => Navigator.of(context).push<void>(
                        MaterialPageRoute<void>(
                          builder: (_) => AudioControlsPage(backend: b),
                        ),
                      ),
              ),
              const Divider(height: KiyoraMetrics.space32),
              _title('Хранилище и загрузки'),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.download_outlined),
                title: const Text('Загрузки'),
                subtitle: const Text('Очередь, прогресс и история загрузок'),
                trailing: const Icon(Icons.chevron_right),
                onTap: !b.hasLibrary || b.switchingProfile
                    ? null
                    : () => Navigator.of(context).push<void>(
                        MaterialPageRoute<void>(
                          builder: (_) => DownloadsView(backend: b),
                        ),
                      ),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Локальный кэш'),
                subtitle: Text(
                  _cacheLoading && _cache == null
                      ? 'Загрузка размера кэша…'
                      : _cache == null || _cacheSession != b.session?.sessionId
                      ? 'Доступность музыки офлайн зависит от скачанных файлов.'
                      : '${_fileSize(_cache!.usedBytes)} из ${_fileSize(_cache!.quotaBytes)}',
                ),
                trailing: _cacheLoading
                    ? const SizedBox(
                        width: 24,
                        height: 24,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : IconButton(
                        tooltip: 'Обновить размер кэша',
                        onPressed: b.busy || !b.hasLibrary ? null : _loadCache,
                        icon: const Icon(Icons.refresh),
                      ),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.storage_outlined),
                title: const Text('Изменить лимит кэша'),
                onTap: b.busy || _cacheLoading || !b.hasLibrary
                    ? null
                    : _chooseQuota,
              ),
              TextButton(
                style: TextButton.styleFrom(
                  foregroundColor: Theme.of(context).colorScheme.error,
                ),
                onPressed: b.busy || _cacheLoading || !b.hasLibrary
                    ? null
                    : () async {
                        final session = b.sessionId;
                        final confirmed = await showDialog<bool>(
                          context: context,
                          builder: (context) => AlertDialog(
                            title: const Text('Очистить незакреплённый кэш?'),
                            content: const Text(
                              'Эти файлы понадобится скачать снова. Закреплённая музыка и файлы в Telegram сохранятся.',
                            ),
                            actions: [
                              TextButton(
                                onPressed: () => Navigator.pop(context, false),
                                child: const Text('Отмена'),
                              ),
                              FilledButton(
                                onPressed: () => Navigator.pop(context, true),
                                child: const Text('Очистить'),
                              ),
                            ],
                          ),
                        );
                        if (confirmed == true &&
                            mounted &&
                            b.session?.sessionId == session) {
                          await b.operate((op) async {
                            await offline.clearUnpinned(
                              sessionId: b.sessionId,
                              operation: op,
                            );
                          });
                          if (mounted && b.session?.sessionId == session)
                            await _loadCache();
                        }
                      },
                child: const Text('Очистить незакреплённые файлы'),
              ),
              const Divider(height: KiyoraMetrics.space32),
              _title('Музыкальная статистика'),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.insights_outlined),
                title: const Text('KIYORA Wrapped'),
                subtitle: const Text(
                  'Треки, исполнители, альбомы и активность по реальным прослушиваниям',
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: !b.hasLibrary || b.switchingProfile
                    ? null
                    : () => Navigator.of(context).push<void>(
                        MaterialPageRoute<void>(
                          builder: (_) => KiyoraWrappedPage(backend: b),
                        ),
                      ),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.auto_awesome_outlined),
                title: const Text('Умные плейлисты'),
                subtitle: const Text(
                  'Подбор музыки по жанру, исполнителю, истории и доступности офлайн',
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: !b.hasLibrary || b.switchingProfile
                    ? null
                    : () => Navigator.of(context).push<void>(
                        MaterialPageRoute<void>(
                          builder: (_) => SmartPlaylistsPage(
                            backend: b,
                            storageDirectory: MusicDataScope.maybeOf(context)
                                ?.cacheDirectory,
                          ),
                        ),
                      ),
              ),
              const Divider(height: KiyoraMetrics.space32),
              MusicDataSettings(
                preferences: widget.musicDataPreferences,
                onChanged: widget.onMusicDataPreferencesChanged ?? (_) {},
                onClearCache:
                    b.hasLibrary &&
                        !b.switchingProfile &&
                        MusicDataScope.maybeOf(context)?.cacheDirectory != null
                    ? () => unawaited(_clearExternalDataCache())
                    : null,
                onRefreshMissing:
                    b.hasLibrary &&
                        !b.switchingProfile &&
                        b.currentTrack.value != null &&
                        widget.musicDataPreferences.enabled
                    ? () => unawaited(_refreshCurrentTrackInfo())
                    : null,
              ),
              if (!widget.mobile) ...[
                const Divider(height: KiyoraMetrics.space32),
                DiscordPresenceSettings(backend: b),
              ],
              const Divider(height: KiyoraMetrics.space32),
              _title('Синхронизация'),
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Синхронизировать библиотеку'),
                subtitle: Text(_runtimeLabel(b.runtime?.mode)),
                trailing: const Icon(Icons.sync),
                onTap: b.busy ? null : b.synchronize,
              ),
              const Divider(height: KiyoraMetrics.space32),
              if (b.error != null && !isSilentError(b.error))
                Semantics(
                  liveRegion: true,
                  child: Text(
                    userErrorMessage(b.error),
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              const DiagnosticsView(),
              const Divider(height: KiyoraMetrics.space32),
              _title('О приложении'),
              const ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text('KIYORA'),
                subtitle: Text('Ваша музыка в Telegram. Автор: arkfarin.'),
              ),
              const ReleaseUpdates(),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.code),
                title: const Text('GitHub'),
                subtitle: const Text('Arkfarin/kiyora'),
                trailing: const Icon(Icons.open_in_new),
                onTap: _openProject,
              ),
              TextButton(
                onPressed: () => showLicensePage(
                  context: context,
                  applicationName: 'KIYORA',
                ),
                child: const Text('Лицензии'),
              ),
            ],
          ),
        ),
      ),
    ),
  );
  Widget _title(String title) => Padding(
    padding: const EdgeInsets.only(bottom: KiyoraMetrics.space12),
    child: Text(title, style: Theme.of(context).textTheme.titleMedium),
  );
}

String _connectionLabel(String? state) => switch (state) {
  'ready' => 'Подключено',
  'waiting_for_network' => 'Ожидание сети',
  'connecting_to_proxy' => 'Подключение к прокси',
  'connecting' => 'Подключение…',
  'updating' => 'Обновление данных…',
  'not_started' => 'Не подключено',
  _ => 'Статус неизвестен',
};

String _runtimeLabel(vault.Mode? mode) => switch (mode) {
  vault.Mode.authRequired => 'Требуется вход',
  vault.Mode.discovering => 'Поиск медиатеки…',
  vault.Mode.syncing => 'Синхронизация…',
  vault.Mode.onlineReady => 'Медиатека подключена',
  vault.Mode.reconnecting => 'Восстановление подключения…',
  vault.Mode.degradedReadonly =>
    'Офлайн: музыка и избранное доступны; правки плейлистов после подключения',
  null => 'Статус подключения доступен после входа',
};

String _fileSize(BigInt size) {
  final value = size.toDouble();
  if (value < 1024) return '$size Б';
  if (value < 1024 * 1024) return '${(value / 1024).toStringAsFixed(1)} КиБ';
  if (value < 1024 * 1024 * 1024)
    return '${(value / (1024 * 1024)).toStringAsFixed(1)} МиБ';
  return '${(value / (1024 * 1024 * 1024)).toStringAsFixed(2)} ГиБ';
}
