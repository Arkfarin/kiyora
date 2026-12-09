import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:kiyora_ui/kiyora_ui.dart';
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
import 'audio_controls_settings.dart';
import 'music_data_settings.dart';
import 'profile_menu.dart';
import 'diagnostics_view.dart';
import 'downloads_view.dart';
import 'release_updates.dart';
import '../stats/kiyora_wrapped_page.dart';
import '../stats/smart_playlists_page.dart';
import '../library/track_details.dart';
import '../../core/notifications/user_error.dart';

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
    _search.dispose();
    _detailRevision.dispose();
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

  Future<void> _setAudioEffects({
    required String? expectedSession,
    int? crossfadeMs,
    bool? normalization,
  }) async {
    final session = b.session?.sessionId;
    final current = _audioEffects;
    if (!mounted ||
        session == null ||
        session != expectedSession ||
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
    if (!_cacheEditable) return;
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
        _cacheEditable &&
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
        LyricsCacheStore(
          directory: root,
          profileId: profile,
        ).clearExternalOnly(),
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

  _SettingsCategory _selected = _SettingsCategory.account;
  final _search = TextEditingController();
  final _detailRevision = ValueNotifier<int>(0);
  bool _detailOpen = false;
  bool _detailRefreshScheduled = false;

  /// A compact detail is a real root Navigator route. The shell's back handler
  /// stays underneath it. Refresh the route from the owning state when async
  /// cache/audio reads finish or the app updates preferences.
  void _refreshDetail() {
    if (!_detailOpen || _detailRefreshScheduled) return;
    _detailRefreshScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _detailRefreshScheduled = false;
      if (mounted && _detailOpen) _detailRevision.value++;
    });
  }

  List<_SettingsCategory> get _categories => [
    for (final category in _SettingsCategory.values)
      if (category != _SettingsCategory.shortcuts || !widget.mobile) category,
  ];

  Future<void> _openCategory(_SettingsCategory category, bool split) async {
    FocusManager.instance.primaryFocus?.unfocus();
    if (split) {
      setState(() => _selected = category);
      return;
    }
    if (_detailOpen) return;
    _detailOpen = true;
    try {
      await Navigator.of(context, rootNavigator: true).push<void>(
        MaterialPageRoute<void>(
          builder: (routeContext) => Scaffold(
            appBar: AppBar(title: Text(category.title)),
            body: SafeArea(
              child: ListenableBuilder(
                listenable: Listenable.merge([
                  _detailRevision,
                  b,
                  b.currentTrack,
                ]),
                builder: (context, _) => mounted
                    ? _detail(context, category, showHeading: false)
                    : const SizedBox.shrink(),
              ),
            ),
          ),
        ),
      );
    } finally {
      _detailOpen = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    _refreshDetail();
    return ListenableBuilder(
      listenable: Listenable.merge([b, b.currentTrack]),
      builder: (context, _) => LayoutBuilder(
        builder: (context, constraints) {
          final scale = MediaQuery.textScalerOf(context).scale(1);
          final split =
              !widget.mobile &&
              constraints.maxWidth >= (scale > 1.4 ? 760 : 600);
          final selected = _categories.contains(_selected)
              ? _selected
              : _SettingsCategory.account;
          if (!split) {
            return Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 620),
                child: _directory(context, split: false),
              ),
            );
          }
          // The category labels need an actual text column beside their
          // icons. A 224px directory split Russian words in the middle when
          // Linux had an open side panel, even at normal text scale.
          final directoryWidth = constraints.maxWidth >= 1040 ? 320.0 : 280.0;
          return Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                width: directoryWidth,
                child: _directory(context, split: true),
              ),
              const VerticalDivider(width: 1),
              Expanded(child: _detail(context, selected, showHeading: true)),
            ],
          );
        },
      ),
    );
  }

  Widget _directory(BuildContext context, {required bool split}) {
    String normalize(String text) => text.toLowerCase().replaceAll('ё', 'е');
    final terms = normalize(_search.text)
        .trim()
        .split(RegExp(r'\s+'))
        .where((term) => term.isNotEmpty)
        .toList();
    bool matches(_SettingsCategory category) => terms.every(
      (term) => normalize(
        '${category.title} ${category.description} ${category.keywords.join(' ')}',
      ).contains(term),
    );
    String? description(_SettingsCategory category) {
      if (terms.isEmpty) return split ? null : category.description;
      final matching = category.keywords
          .where(
            (keyword) => terms.any((term) => normalize(keyword).contains(term)),
          )
          .join(' · ');
      return matching.isEmpty ? category.description : matching;
    }

    final visible = _categories.where(matches).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            KiyoraMetrics.space16,
            KiyoraMetrics.space16,
            KiyoraMetrics.space16,
            KiyoraMetrics.space12,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: KiyoraMetrics.space12,
            children: [
              if (!widget.mobile)
                Text(
                  'Настройки',
                  style: Theme.of(context).textTheme.headlineSmall,
                ),
              ObsidianField(
                key: const ValueKey('settings-search'),
                label: 'Поиск настроек',
                icon: Icons.search_rounded,
                controller: _search,
                onChanged: (_) => setState(() {}),
              ),
              if (terms.isNotEmpty)
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Найдено категорий: ${visible.length}',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                    KiyoraIconButton(
                      tooltip: 'Очистить поиск',
                      onPressed: () => setState(_search.clear),
                      icon: Icons.close,
                    ),
                  ],
                ),
            ],
          ),
        ),
        Expanded(
          child: ListView(
            key: const PageStorageKey('settings-directory'),
            padding: const EdgeInsets.fromLTRB(
              KiyoraMetrics.space16,
              0,
              KiyoraMetrics.space16,
              KiyoraMetrics.space24,
            ),
            children: [
              if (visible.isEmpty)
                const Padding(
                  padding: EdgeInsets.all(KiyoraMetrics.space16),
                  child: Text('Ничего не найдено. Попробуйте другой запрос.'),
                )
              else
                for (final group in [0, 1, 2, 3])
                  if (visible.any((c) => c.group == group)) ...[
                    SettingsGroup(
                      title: const [
                        'Профиль и интерфейс',
                        'Музыка и звук',
                        'Данные и хранилище',
                        'Система',
                      ][group],
                      children: [
                        for (final category in visible.where(
                          (c) => c.group == group,
                        ))
                          SettingsTile(
                            key: ValueKey('settings-category-${category.name}'),
                            title: category.title,
                            description: description(category),
                            icon: category.icon,
                            selected: split && category == _selected,
                            onTap: () => _openCategory(category, split),
                          ),
                      ],
                    ),
                    const SizedBox(height: KiyoraMetrics.space20),
                  ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _detail(
    BuildContext context,
    _SettingsCategory category, {
    required bool showHeading,
  }) => Align(
    alignment: Alignment.topCenter,
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 720),
      child: ListView(
        key: PageStorageKey('settings-detail-${category.name}'),
        padding: const EdgeInsets.all(KiyoraMetrics.space16),
        children: [
          if (showHeading) ...[
            Text(
              category.title,
              style: Theme.of(context).textTheme.headlineSmall,
            ),
            const SizedBox(height: KiyoraMetrics.space8),
          ],
          Text(
            category.description,
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: KiyoraMetrics.space20),
          ..._categoryContent(context, category),
        ],
      ),
    ),
  );

  bool get _audioEditable =>
      !_audioSaving &&
      !_audioLoading &&
      _audioEffects != null &&
      _audioSession == b.session?.sessionId &&
      !b.switchingProfile;
  bool get _libraryAvailable => b.hasLibrary && !b.switchingProfile;
  bool get _cacheEditable => !b.busy && !_cacheLoading && _libraryAvailable;

  List<Widget> _categoryContent(
    BuildContext context,
    _SettingsCategory category,
  ) {
    switch (category) {
      case _SettingsCategory.account:
        return [
          SettingsGroup(
            title: 'Профили',
            description: 'Медиатеки каждого профиля сохраняются отдельно.',
            children: [
              RadioGroup<String>(
                groupValue: b.session?.profileId,
                onChanged: (id) {
                  if (!b.busy && !b.switchingProfile && id != null)
                    b.chooseProfile(id);
                },
                child: Column(
                  children: [
                    for (final profile in b.profiles)
                      RadioListTile<String>(
                        value: profile.id,
                        title: Text(profile.label),
                        enabled: !b.busy && !b.switchingProfile,
                        secondary: PopupMenuButton<String>(
                          enabled: !b.busy && !b.switchingProfile,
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
              SettingsTile(
                title: 'Добавить профиль',
                icon: Icons.person_add_alt_1_outlined,
                onTap: b.busy || b.switchingProfile
                    ? null
                    : () => showCreateProfileDialog(context, b),
              ),
            ],
          ),
          const SizedBox(height: KiyoraMetrics.space24),
          SettingsGroup(
            title: 'Telegram',
            children: [
              SettingsTile(
                icon: Icons.refresh,
                title: 'Подключиться снова',
                description: _connectionLabel(b.details?.connection),
                onTap: b.busy || b.switchingProfile ? null : b.reconnect,
              ),
              SettingsTile(
                icon: Icons.logout,
                title: 'Выйти из Telegram',
                description: 'Локальная медиатека останется на устройстве',
                onTap: b.busy || b.switchingProfile
                    ? null
                    : () => confirmTelegramLogout(context, b),
              ),
              if (widget.onLogin != null &&
                  b.hasLibrary &&
                  b.authorization is! auth.Authorization_Ready)
                SettingsTile(
                  icon: Icons.login,
                  title: 'Войти в Telegram',
                  description: 'Для синхронизации музыки',
                  onTap: b.busy || b.switchingProfile ? null : widget.onLogin,
                ),
            ],
          ),
        ];
      case _SettingsCategory.appearance:
        return [
          SettingsGroup(
            title: 'Внешний вид',
            children: [
              SettingsSelectTile<ThemeMode>(
                title: 'Тема',
                icon: Icons.palette_outlined,
                value: widget.themeMode,
                options: const {
                  ThemeMode.system: 'Как в системе',
                  ThemeMode.dark: 'Тёмная',
                  ThemeMode.light: 'Светлая',
                },
                onChanged: widget.onThemeChanged,
              ),
              SettingsSelectTile<KiyoraMotionIntensity>(
                title: 'Интенсивность анимаций',
                icon: Icons.animation_rounded,
                value: widget.motionIntensity,
                options: {
                  for (final intensity in KiyoraMotionIntensity.values)
                    intensity: intensity.label,
                },
                onChanged: widget.onMotionIntensityChanged,
              ),
            ],
          ),
        ];
      case _SettingsCategory.playback:
        final session = b.session?.sessionId;
        return [
          SettingsGroup(
            title: 'Переходы и громкость',
            children: [
              if (_audioEffects == null) ...[
                SettingsTile(
                  title: 'Crossfade между треками',
                  icon: Icons.swap_horiz_rounded,
                  value: _audioLoading ? 'Загрузка…' : 'Недоступно',
                ),
                SettingsTile(
                  title: 'Нормализация громкости',
                  icon: Icons.volume_up_outlined,
                  value: _audioLoading ? 'Загрузка…' : 'Недоступно',
                ),
              ] else ...[
                SettingsSelectTile<int>(
                  title: 'Crossfade между треками',
                  icon: Icons.swap_horiz_rounded,
                  description: 'Плавный переход между композициями',
                  value: _audioEffects!.crossfadeMs,
                  options: {
                    0: 'Выключен (Gapless)',
                    500: '0,5 секунды',
                    1000: '1 секунда',
                    2000: '2 секунды',
                    3000: '3 секунды',
                    5000: '5 секунд',
                    if (![
                      0,
                      500,
                      1000,
                      2000,
                      3000,
                      5000,
                    ].contains(_audioEffects!.crossfadeMs))
                      _audioEffects!.crossfadeMs:
                          '${_audioEffects!.crossfadeMs} мс',
                  },
                  onChanged: _audioEditable
                      ? (value) => unawaited(
                          _setAudioEffects(
                            expectedSession: session,
                            crossfadeMs: value,
                          ),
                        )
                      : null,
                ),
                SettingsSwitchTile(
                  title: 'Нормализация громкости',
                  icon: Icons.volume_up_outlined,
                  description: 'Мягкое выравнивание уровня между композициями',
                  value: _audioEffects!.normalization,
                  onChanged: _audioEditable
                      ? (value) => unawaited(
                          _setAudioEffects(
                            expectedSession: session,
                            normalization: value,
                          ),
                        )
                      : null,
                ),
              ],
            ],
          ),
          const SizedBox(height: KiyoraMetrics.space12),
          Text(
            _audioLoading
                ? 'Загрузка аудионастроек…'
                : _audioEffects == null
                ? 'Аудионастройки недоступны для текущего профиля.'
                : 'Crossfade работает, когда следующий трек подготовлен. Иначе сохраняется обычный Gapless. Настройки локальны для профиля.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ];
      case _SettingsCategory.effects:
        return [
          if (_libraryAvailable)
            AudioControlsSettings(backend: b)
          else
            const SettingsGroup(
              title: 'Обработка звука',
              children: [
                SettingsTile(
                  icon: Icons.equalizer_rounded,
                  title: 'Эквалайзер и таймер сна',
                  description: 'Подключите медиатеку, чтобы настроить звук.',
                ),
              ],
            ),
        ];
      case _SettingsCategory.library:
        return [
          SettingsGroup(
            title: 'Музыкальная статистика',
            children: [
              SettingsTile(
                icon: Icons.insights_outlined,
                title: 'KIYORA Wrapped',
                description: 'Треки, исполнители, альбомы и активность по реальным прослушиваниям',
                onTap: !_libraryAvailable
                    ? null
                    : () => Navigator.of(context).push<void>(
                        MaterialPageRoute<void>(
                          builder: (_) => KiyoraWrappedPage(backend: b),
                        ),
                      ),
              ),
              SettingsTile(
                icon: Icons.auto_awesome_outlined,
                title: 'Умные плейлисты',
                description: 'Подбор музыки по жанру, исполнителю, истории и доступности офлайн',
                onTap: !_libraryAvailable
                    ? null
                    : () => Navigator.of(context).push<void>(
                        MaterialPageRoute<void>(
                          builder: (_) => SmartPlaylistsPage(
                            backend: b,
                            storageDirectory: MusicDataScope.maybeOf(
                              this.context,
                            )?.cacheDirectory,
                          ),
                        ),
                      ),
              ),
            ],
          ),
        ];
      case _SettingsCategory.storage:
        return [
          SettingsGroup(
            title: 'Загрузки и кэш',
            children: [
              SettingsTile(
                icon: Icons.download_outlined,
                title: 'Загрузки',
                description: 'Очередь, прогресс и история загрузок',
                onTap: !_libraryAvailable
                    ? null
                    : () => Navigator.of(context).push<void>(
                        MaterialPageRoute<void>(
                          builder: (_) => DownloadsView(backend: b),
                        ),
                      ),
              ),
              SettingsTile(
                icon: Icons.storage_outlined,
                title: 'Локальный кэш',
                description: _cacheLoading && _cache == null
                    ? 'Загрузка размера кэша…'
                    : _cache == null || _cacheSession != b.session?.sessionId
                    ? 'Доступность музыки офлайн зависит от скачанных файлов.'
                    : '${_fileSize(_cache!.usedBytes)} из ${_fileSize(_cache!.quotaBytes)}',
                trailing: _cacheLoading
                    ? const SizedBox.square(
                        dimension: 24,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : KiyoraIconButton(
                        tooltip: 'Обновить размер кэша',
                        onPressed: _cacheEditable ? _loadCache : null,
                        icon: Icons.refresh,
                      ),
              ),
              SettingsTile(
                icon: Icons.tune_rounded,
                title: 'Изменить лимит кэша',
                onTap: _cacheEditable ? _chooseQuota : null,
              ),
            ],
          ),
          const SizedBox(height: KiyoraMetrics.space24),
          ObsidianButton(
            label: 'Очистить незакреплённые файлы',
            icon: Icons.delete_outline,
            variant: ObsidianButtonVariant.destructive,
            onPressed: _cacheEditable ? _clearUnpinned : null,
          ),
        ];
      case _SettingsCategory.musicData:
        return [
          MusicDataSettings(
            preferences: widget.musicDataPreferences,
            onChanged: widget.onMusicDataPreferencesChanged ?? (_) {},
            onClearCache:
                _libraryAvailable &&
                    MusicDataScope.maybeOf(this.context)?.cacheDirectory != null
                ? () => unawaited(_clearExternalDataCache())
                : null,
            onRefreshMissing:
                _libraryAvailable &&
                    b.currentTrack.value != null &&
                    widget.musicDataPreferences.enabled
                ? () => unawaited(_refreshCurrentTrackInfo())
                : null,
          ),
        ];
      case _SettingsCategory.sync:
        return [
          SettingsGroup(
            title: 'Состояние хранилища',
            children: [
              SettingsTile(
                icon: Icons.sync,
                title: 'Синхронизировать библиотеку',
                description: _runtimeLabel(b.runtime?.mode),
                onTap: b.busy || b.switchingProfile ? null : b.synchronize,
              ),
            ],
          ),
        ];
      case _SettingsCategory.shortcuts:
        return [
          SettingsGroup(
            title: 'Управление',
            children: [
              SettingsTile(
                icon: Icons.keyboard_outlined,
                title: 'Горячие клавиши',
                description: 'Настроить сочетания и открыть шпаргалку (Ctrl+/)',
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
          ),
        ];
      case _SettingsCategory.backup:
        return [
          const SettingsGroup(
            title: 'Резервное копирование',
            children: [
              SettingsTile(
                icon: Icons.info_outline,
                title: 'Экспорт и восстановление',
                description: 'В этой версии приложения интерфейс экспорта и восстановления резервных копий ещё не доступен. Музыка и данные медиатеки хранятся в подключённом Telegram-хранилище.',
              ),
            ],
          ),
        ];
      case _SettingsCategory.diagnostics:
        return [
          if (b.error != null && !isSilentError(b.error))
            Semantics(
              liveRegion: true,
              child: Text(
                userErrorMessage(b.error),
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          const DiagnosticsView(),
        ];
      case _SettingsCategory.about:
        return [
          SettingsGroup(
            title: 'KIYORA',
            children: [
              const SettingsTile(
                icon: Icons.music_note_rounded,
                title: 'KIYORA',
                description: 'Ваша музыка в Telegram. Автор: arkfarin.',
              ),
              SettingsTile(
                icon: Icons.code,
                title: 'GitHub',
                description: 'Arkfarin/kiyora',
                onTap: _openProject,
                trailing: const Icon(Icons.open_in_new),
              ),
              SettingsTile(
                icon: Icons.description_outlined,
                title: 'Лицензии',
                onTap: () => showLicensePage(
                  context: context,
                  applicationName: 'KIYORA',
                ),
              ),
            ],
          ),
          const SizedBox(height: KiyoraMetrics.space24),
          const ReleaseUpdates(),
        ];
    }
  }

  Future<void> _clearUnpinned() async {
    if (!_cacheEditable) return;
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
          ObsidianButton(
            label: 'Очистить',
            variant: ObsidianButtonVariant.destructive,
            onPressed: () => Navigator.pop(context, true),
          ),
        ],
      ),
    );
    if (confirmed == true &&
        mounted &&
        _cacheEditable &&
        b.session?.sessionId == session) {
      await b.operate((op) async {
        await offline.clearUnpinned(sessionId: session, operation: op);
      });
      if (mounted && b.session?.sessionId == session) await _loadCache();
    }
  }
}

enum _SettingsCategory {
  account(
    'Аккаунт',
    'Профили и подключение Telegram',
    Icons.person_outline,
    0,
    [
      'Добавить профиль',
      'Переименовать',
      'Удалить профиль',
      'Войти в Telegram',
      'Выйти из Telegram',
      'Подключиться снова',
    ],
  ),
  appearance('Оформление', 'Тема и анимации', Icons.palette_outlined, 0, [
    'Тема',
    'Светлая',
    'Тёмная',
    'Как в системе',
    'Интенсивность анимаций',
  ]),
  shortcuts('Ввод и сочетания', 'Горячие клавиши', Icons.keyboard_outlined, 0, [
    'Горячие клавиши',
    'Клавиатура',
    'Сочетания',
    'Ctrl',
  ]),
  playback(
    'Воспроизведение',
    'Плавные переходы и громкость',
    Icons.play_circle_outline,
    1,
    ['Crossfade между треками', 'Gapless', 'Нормализация громкости'],
  ),
  effects(
    'Звук и эффекты',
    'Эквалайзер и таймер сна',
    Icons.equalizer_rounded,
    1,
    ['Эквалайзер', 'Пресеты', 'Таймер сна', 'Бас', 'Предусиление'],
  ),
  library(
    'Медиатека',
    'Статистика и умные плейлисты',
    Icons.library_music_outlined,
    1,
    [
      'KIYORA Wrapped',
      'Умные плейлисты',
      'История прослушиваний',
      'Музыкальная статистика',
    ],
  ),
  storage(
    'Хранилище и загрузки',
    'Офлайн-музыка, размер и лимит кэша',
    Icons.storage_outlined,
    2,
    [
      'Загрузки',
      'Локальный кэш',
      'Изменить лимит кэша',
      'Очистить незакреплённые файлы',
      'Кеш',
    ],
  ),
  musicData(
    'Музыкальные данные',
    'Тексты, обложки и внешние источники',
    Icons.lyrics_outlined,
    2,
    [
      'Автоматически искать тексты',
      'Синхронизированные тексты LRC',
      'Фотографии исполнителей',
      'Обложки альбомов',
      'Дополнительная информация',
      'Мобильный интернет',
      'Источники и порядок',
      'LRCLIB',
      'MusicBrainz',
      'Wikidata',
      'Wikimedia Commons',
      'Cover Art Archive',
      'Очистить кеш внешних данных',
      'Сведения о текущем треке',
    ],
  ),
  sync('Синхронизация', 'Состояние Telegram-хранилища', Icons.sync, 2, [
    'Синхронизировать библиотеку',
    'Подключение',
  ]),
  backup(
    'Резервные копии',
    'Доступность экспорта и восстановления',
    Icons.backup_outlined,
    2,
    ['Бэкап', 'Backup', 'Экспорт', 'Восстановление'],
  ),
  diagnostics(
    'Дополнительно',
    'Диагностика и ошибки',
    Icons.monitor_heart_outlined,
    3,
    ['Диагностика', 'Журнал', 'Ошибки'],
  ),
  about(
    'О приложении',
    'Обновления, GitHub и лицензии',
    Icons.info_outline,
    3,
    ['KIYORA', 'GitHub', 'Лицензии', 'Версия', 'Обновления'],
  );

  const _SettingsCategory(
    this.title,
    this.description,
    this.icon,
    this.group,
    this.keywords,
  );
  final String title, description;
  final IconData icon;
  final int group;
  final List<String> keywords;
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
