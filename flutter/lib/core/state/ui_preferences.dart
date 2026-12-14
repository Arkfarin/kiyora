import 'dart:convert';
import 'dart:io';

import 'music_data_preferences.dart';

class DesktopLayout {
  const DesktopLayout({
    this.leftWidth = 280,
    this.rightWidth = 320,
    this.compact = false,
    this.panel,
    this.page = 'home',
    this.id,
    this.title,
    this.artist,
    this.libraryFilter = 'tracks',
    this.searchFilter = 'tracks',
    this.sidebarFilter = 'playlists',
  });

  final double leftWidth, rightWidth;
  final bool compact;
  final String? panel, id, title, artist;
  final String page, libraryFilter, searchFilter, sidebarFilter;

  factory DesktopLayout.fromJson(Map<String, dynamic> json) {
    double width(String key, double fallback, double min, double max) {
      final raw = json[key];
      return raw is num && raw.isFinite
          ? raw.toDouble().clamp(min, max)
          : fallback;
    }

    String? bounded(String key) {
      final raw = json[key];
      return raw is String && raw.isNotEmpty && raw.length <= 512 ? raw : null;
    }

    String filter(String key, String fallback) =>
        const [
          'tracks',
          'playlists',
          'albums',
          'artists',
          'downloaded',
        ].contains(json[key])
        ? json[key] as String
        : fallback;
    final id = bounded('id');
    final title = bounded('title');
    final artist = bounded('artist');
    final page = switch (json['page']) {
      'playlist' when id != null => 'playlist',
      'album' when title != null && artist != null => 'album',
      'artist' when artist != null => 'artist',
      'home' ||
      'library' ||
      'search' ||
      'favorites' ||
      'settings' ||
      'imports' => json['page'] as String,
      _ => 'home',
    };
    return DesktopLayout(
      leftWidth: width('leftWidth', 280, 220, 420),
      rightWidth: width('rightWidth', 320, 280, 400),
      compact: json['compact'] == true,
      panel: const ['playing', 'queue', 'lyrics'].contains(json['panel'])
          ? json['panel'] as String
          : null,
      page: page,
      id: id,
      title: title,
      artist: artist,
      libraryFilter: filter('libraryFilter', 'tracks'),
      searchFilter: filter('searchFilter', 'tracks'),
      sidebarFilter: filter('sidebarFilter', 'playlists'),
    );
  }

  Map<String, Object> toJson() => {
    'leftWidth': leftWidth,
    'rightWidth': rightWidth,
    'compact': compact,
    if (panel != null) 'panel': panel!,
    'page': page,
    if (id != null) 'id': id!,
    if (title != null) 'title': title!,
    if (artist != null) 'artist': artist!,
    'libraryFilter': libraryFilter,
    'searchFilter': searchFilter,
    'sidebarFilter': sidebarFilter,
  };
}

class UiPreferences {
  const UiPreferences({
    this.theme = 'system',
    this.width = 1280,
    this.height = 720,
    this.maximized = false,
    this.fullscreen = false,
    this.minimized = false,
    this.desktopLayouts = const {},
    this.searchHistory = const {},
    this.pinnedPlaylistIds = const {},
    this.lastAudibleVolume = const {},
    this.shortcutOverrides = const {},
    this.motionIntensity = 'standard',
    this.musicData = const MusicDataPreferences(),
  });

  final String theme;
  final String motionIntensity;
  final MusicDataPreferences musicData;
  final int width;
  final int height;
  final bool maximized, fullscreen, minimized;
  final Map<String, DesktopLayout> desktopLayouts;
  final Map<String, List<String>> searchHistory;

  /// Per-profile presentation order only; playlist membership lives in Rust.
  final Map<String, List<String>> pinnedPlaylistIds;

  /// Linux UI bindings only. Parsed by the central shortcut registry.
  final Map<String, String> shortcutOverrides;

  /// UI-only memory of the gain immediately before a desktop mute. The actual
  /// muted volume remains persisted by the Rust playback queue per profile.
  final Map<String, double> lastAudibleVolume;

  static List<String> normalizeHistory(Iterable<Object?> values) {
    final result = <String>[];
    final seen = <String>{};
    for (final value in values) {
      if (value is! String) continue;
      final query = value.trim();
      if (query.isEmpty || query.length > 128 || !seen.add(query.toLowerCase()))
        continue;
      result.add(query);
      if (result.length == 10) break;
    }
    return List.unmodifiable(result);
  }

  factory UiPreferences.fromJson(Map<String, dynamic> json) {
    final theme = json['theme'];
    final intensity = json['motionIntensity'];
    final width = json['width'];
    final height = json['height'];
    final histories = <String, List<String>>{};
    final pinnedPlaylists = <String, List<String>>{};
    final audible = <String, double>{};
    final shortcuts = <String, String>{};
    final rawShortcuts = json['shortcutOverrides'];
    if (rawShortcuts is Map<String, dynamic>) {
      for (final entry in rawShortcuts.entries.take(32)) {
        if (entry.key.length <= 48 &&
            entry.value is String &&
            (entry.value as String).length <= 32) {
          shortcuts[entry.key] = entry.value as String;
        }
      }
    }
    final rawHistory = json['searchHistory'];
    if (rawHistory is Map<String, dynamic>) {
      for (final entry in rawHistory.entries.take(8)) {
        if (entry.key.isEmpty || entry.key.length > 128 || entry.value is! List)
          continue;
        final normalized = normalizeHistory(entry.value as List);
        if (normalized.isNotEmpty) histories[entry.key] = normalized;
      }
    }
    final rawPinned = json['pinnedPlaylistIds'];
    if (rawPinned is Map<String, dynamic>) {
      for (final entry in rawPinned.entries.take(8)) {
        if (entry.key.isEmpty ||
            entry.key.length > 128 ||
            entry.value is! List) {
          continue;
        }
        final ids = <String>[];
        final seen = <String>{};
        for (final value in entry.value as List) {
          if (value is String &&
              value.isNotEmpty &&
              value.length <= 128 &&
              seen.add(value)) {
            ids.add(value);
          }
          if (ids.length >= 20) break;
        }
        if (ids.isNotEmpty) pinnedPlaylists[entry.key] = List.unmodifiable(ids);
      }
    }
    final rawAudible = json['lastAudibleVolume'];
    if (rawAudible is Map<String, dynamic>) {
      for (final entry in rawAudible.entries.take(8)) {
        final value = entry.value;
        if (entry.key.isEmpty || entry.key.length > 128 || value is! num) {
          continue;
        }
        final gain = value.toDouble();
        if (gain.isFinite && gain > 0 && gain <= 1) audible[entry.key] = gain;
      }
    }
    final layouts = <String, DesktopLayout>{};
    final rawLayouts = json['desktopLayouts'];
    if (rawLayouts is Map<String, dynamic>) {
      for (final entry in rawLayouts.entries.take(8)) {
        if (entry.key.isNotEmpty &&
            entry.key.length <= 128 &&
            entry.value is Map<String, dynamic>) {
          layouts[entry.key] = DesktopLayout.fromJson(
            entry.value as Map<String, dynamic>,
          );
        }
      }
    }
    return UiPreferences(
      theme: ['system', 'light', 'dark'].contains(theme)
          ? theme as String
          : 'system',
      motionIntensity:
          const ['minimal', 'standard', 'expressive'].contains(intensity)
          ? intensity as String
          : 'standard',
      musicData: MusicDataPreferences.fromJson(json['musicData']),
      width: width is int && width >= 720 && width <= 7680 ? width : 1280,
      height: height is int && height >= 540 && height <= 4320 ? height : 720,
      maximized: json['maximized'] == true,
      fullscreen: json['fullscreen'] == true,
      minimized: json['minimized'] == true,
      desktopLayouts: Map.unmodifiable(layouts),
      searchHistory: Map.unmodifiable(histories),
      pinnedPlaylistIds: Map.unmodifiable(pinnedPlaylists),
      lastAudibleVolume: Map.unmodifiable(audible),
      shortcutOverrides: Map.unmodifiable(shortcuts),
    );
  }

  Map<String, Object> toJson() => {
    'theme': theme,
    if (motionIntensity != 'standard') 'motionIntensity': motionIntensity,
    if (!musicData.isDefault) 'musicData': musicData.toJson(),
    'width': width,
    'height': height,
    'maximized': maximized,
    if (fullscreen) 'fullscreen': true,
    if (minimized) 'minimized': true,
    if (desktopLayouts.isNotEmpty)
      'desktopLayouts': {
        for (final entry in desktopLayouts.entries)
          entry.key: entry.value.toJson(),
      },
    if (searchHistory.isNotEmpty) 'searchHistory': searchHistory,
    if (pinnedPlaylistIds.isNotEmpty) 'pinnedPlaylistIds': pinnedPlaylistIds,
    if (lastAudibleVolume.isNotEmpty) 'lastAudibleVolume': lastAudibleVolume,
    if (shortcutOverrides.isNotEmpty) 'shortcutOverrides': shortcutOverrides,
  };
}

/// Presentation settings only. Telegram credentials and library state stay in Rust.
/// Writes are ordered and replace the file atomically on Linux and Android.
class UiPreferencesStore {
  UiPreferencesStore(this.file);
  final File file;
  UiPreferences value = const UiPreferences();
  Future<void> _pending = Future.value();
  final Set<String> _blockedProfiles = <String>{};

  Future<void> flush() => _pending;

  /// Fences writes queued by a route that is being torn down while its
  /// profile is deleted. The deletion journal survives application restarts.
  void blockProfile(String profileId) => _blockedProfiles.add(profileId);

  void unblockProfile(String profileId) => _blockedProfiles.remove(profileId);

  /// Removes only values belonging to the specified profile. Other profiles
  /// and device-wide UI settings remain intact.
  Future<void> removeProfileData(String profileId) async {
    blockProfile(profileId);
    await flush();
    await _save(
      UiPreferences.fromJson({
        ...value.toJson(),
        'desktopLayouts': {
          for (final entry in value.desktopLayouts.entries)
            if (entry.key != profileId) entry.key: entry.value.toJson(),
        },
        'searchHistory': {
          for (final entry in value.searchHistory.entries)
            if (entry.key != profileId) entry.key: entry.value,
        },
        'pinnedPlaylistIds': {
          for (final entry in value.pinnedPlaylistIds.entries)
            if (entry.key != profileId) entry.key: entry.value,
        },
        'lastAudibleVolume': {
          for (final entry in value.lastAudibleVolume.entries)
            if (entry.key != profileId) entry.key: entry.value,
        },
      }),
    );
  }

  factory UiPreferencesStore.linux() {
    final env = Platform.environment;
    final isolated = env['KIYORA_DATA_DIR'];
    if (isolated != null && isolated.isNotEmpty) {
      return UiPreferencesStore(File('$isolated/ui-preferences.json'));
    }
    final configured = env['XDG_CONFIG_HOME'];
    final home = env['HOME'];
    final root = configured != null && configured.startsWith('/')
        ? configured
        : home != null
        ? '$home/.config'
        : null;
    if (root == null)
      throw const FileSystemException('Configuration directory unavailable');
    return UiPreferencesStore(File('$root/kiyora/ui-preferences.json'));
  }

  Future<void> load() async {
    try {
      if (await file.length() > 65536)
        throw const FormatException('Preferences file too large');
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, dynamic>)
        throw const FormatException('Invalid preferences');
      value = UiPreferences.fromJson(decoded);
    } on FileSystemException catch (error) {
      if (error.osError?.errorCode != 2) rethrow;
    }
  }

  Future<void> setTheme(String theme) =>
      _save(UiPreferences.fromJson({...value.toJson(), 'theme': theme}));

  Future<void> setMotionIntensity(String intensity) => _save(
    UiPreferences.fromJson({...value.toJson(), 'motionIntensity': intensity}),
  );

  Future<void> setMusicData(MusicDataPreferences data) => _save(
    UiPreferences.fromJson({...value.toJson(), 'musicData': data.toJson()}),
  );

  Future<void> setWindow(Map<String, dynamic> window) => _save(
    UiPreferences.fromJson({
      ...value.toJson(),
      for (final key in const [
        'width',
        'height',
        'maximized',
        'fullscreen',
        'minimized',
      ])
        if (window.containsKey(key)) key: window[key],
    }),
  );

  Future<void> setDesktopLayout(String profileId, DesktopLayout layout) {
    if (profileId.isEmpty ||
        profileId.length > 128 ||
        _blockedProfiles.contains(profileId)) {
      return Future.value();
    }
    return _save(
      UiPreferences.fromJson({
        ...value.toJson(),
        'desktopLayouts': {
          profileId: layout.toJson(),
          for (final entry in value.desktopLayouts.entries)
            if (entry.key != profileId) entry.key: entry.value.toJson(),
        },
      }),
    );
  }

  Future<void> setSearchHistory(String profileId, Iterable<String> queries) {
    if (profileId.isEmpty ||
        profileId.length > 128 ||
        _blockedProfiles.contains(profileId)) {
      return Future.value();
    }
    final normalized = UiPreferences.normalizeHistory(queries);
    final histories = <String, List<String>>{
      if (normalized.isNotEmpty) profileId: normalized,
      for (final entry in value.searchHistory.entries)
        if (entry.key != profileId) entry.key: entry.value,
    };
    return _save(
      UiPreferences.fromJson({...value.toJson(), 'searchHistory': histories}),
    );
  }

  Future<void> setPinnedPlaylistIds(String profileId, Iterable<String> ids) {
    if (profileId.isEmpty ||
        profileId.length > 128 ||
        _blockedProfiles.contains(profileId)) {
      return Future.value();
    }
    final normalized = <String>[];
    final unique = <String>{};
    for (final id in ids) {
      if (id.isNotEmpty && id.length <= 128 && unique.add(id)) {
        normalized.add(id);
      }
      if (normalized.length >= 20) break;
    }
    return _save(
      UiPreferences.fromJson({
        ...value.toJson(),
        'pinnedPlaylistIds': {
          if (normalized.isNotEmpty) profileId: normalized,
          for (final entry in value.pinnedPlaylistIds.entries)
            if (entry.key != profileId) entry.key: entry.value,
        },
      }),
    );
  }

  Future<void> setShortcutOverrides(Map<String, String> bindings) => _save(
    UiPreferences.fromJson({...value.toJson(), 'shortcutOverrides': bindings}),
  );

  /// Save only on a mute/zero-volume action, never while dragging the slider.
  Future<void> setLastAudibleVolume(String profileId, double gain) {
    if (profileId.isEmpty ||
        profileId.length > 128 ||
        _blockedProfiles.contains(profileId) ||
        !gain.isFinite ||
        gain <= 0 ||
        gain > 1) {
      return Future.value();
    }
    final values = <String, double>{
      profileId: gain,
      for (final entry in value.lastAudibleVolume.entries)
        if (entry.key != profileId) entry.key: entry.value,
    };
    return _save(
      UiPreferences.fromJson({...value.toJson(), 'lastAudibleVolume': values}),
    );
  }

  Future<void> _save(UiPreferences next) {
    value = next;
    // A failed write must not poison all future attempts. Each caller still
    // receives its own failure, so the UI can report it.
    return _pending = _pending
        .catchError((Object _) {})
        .then((_) => _write(next));
  }

  Future<void> _write(UiPreferences snapshot) async {
    await file.parent.create(recursive: true);
    final temporary = await file.parent.createTemp('.ui-preferences-');
    final staged = File('${temporary.path}/settings.json');
    try {
      await staged.writeAsString(jsonEncode(snapshot.toJson()), flush: true);
      await staged.rename(file.path);
    } finally {
      if (await staged.exists()) await staged.delete();
      await temporary.delete();
    }
  }
}
