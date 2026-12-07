/// Device-local privacy policy for optional external music metadata requests.
/// Music metadata (title, artist, album and length) can be sent to enabled
/// providers. Telegram keys, vault identifiers and audio bytes never are.
enum MusicDataProvider {
  lrclib,
  musicBrainz,
  coverArtArchive,
  wikidata,
  commons,
}

extension MusicDataProviderLabels on MusicDataProvider {
  String get label => switch (this) {
    MusicDataProvider.lrclib => 'LRCLIB',
    MusicDataProvider.musicBrainz => 'MusicBrainz',
    MusicDataProvider.coverArtArchive => 'Cover Art Archive',
    MusicDataProvider.wikidata => 'Wikidata',
    MusicDataProvider.commons => 'Wikimedia Commons',
  };

  String get purpose => switch (this) {
    MusicDataProvider.lrclib => 'Синхронизированные тексты и обычные тексты',
    MusicDataProvider.musicBrainz => 'Исполнители, релизы и записи',
    MusicDataProvider.coverArtArchive => 'Обложки известных релизов',
    MusicDataProvider.wikidata => 'Информация об исполнителях и внешние ссылки',
    MusicDataProvider.commons => 'Изображения с лицензией и атрибуцией',
  };
}

class MusicDataPreferences {
  const MusicDataPreferences({
    this.autoLyrics = false,
    this.syncedLyrics = true,
    this.artistPhotos = false,
    this.albumArt = false,
    this.extraInfo = false,
    this.allowMobileData = false,
    this.providerPriority = const [
      MusicDataProvider.lrclib,
      MusicDataProvider.musicBrainz,
      MusicDataProvider.coverArtArchive,
      MusicDataProvider.wikidata,
      MusicDataProvider.commons,
    ],
    this.disabledProviders = const {},
  });

  final bool autoLyrics;
  final bool syncedLyrics;
  final bool artistPhotos;
  final bool albumArt;
  final bool extraInfo;
  final bool allowMobileData;
  final List<MusicDataProvider> providerPriority;
  final Set<MusicDataProvider> disabledProviders;

  bool get enabled => autoLyrics || artistPhotos || albumArt || extraInfo;

  bool get isDefault =>
      !autoLyrics &&
      syncedLyrics &&
      !artistPhotos &&
      !albumArt &&
      !extraInfo &&
      !allowMobileData &&
      disabledProviders.isEmpty &&
      providerPriority.length == MusicDataProvider.values.length &&
      List.generate(
        MusicDataProvider.values.length,
        (i) => i,
      ).every((i) => providerPriority[i] == MusicDataProvider.values[i]);

  bool providerEnabled(MusicDataProvider provider) =>
      !disabledProviders.contains(provider);

  MusicDataPreferences copyWith({
    bool? autoLyrics,
    bool? syncedLyrics,
    bool? artistPhotos,
    bool? albumArt,
    bool? extraInfo,
    bool? allowMobileData,
    List<MusicDataProvider>? providerPriority,
    Set<MusicDataProvider>? disabledProviders,
  }) => MusicDataPreferences(
    autoLyrics: autoLyrics ?? this.autoLyrics,
    syncedLyrics: syncedLyrics ?? this.syncedLyrics,
    artistPhotos: artistPhotos ?? this.artistPhotos,
    albumArt: albumArt ?? this.albumArt,
    extraInfo: extraInfo ?? this.extraInfo,
    allowMobileData: allowMobileData ?? this.allowMobileData,
    providerPriority: providerPriority ?? this.providerPriority,
    disabledProviders: disabledProviders ?? this.disabledProviders,
  );

  factory MusicDataPreferences.fromJson(Object? value) {
    if (value is! Map<String, dynamic>) return const MusicDataPreferences();
    const defaults = MusicDataPreferences();
    final rawOrder = value['providers'];
    final ordered = <MusicDataProvider>[];
    if (rawOrder is List) {
      for (final entry in rawOrder.take(16)) {
        if (entry is! String) continue;
        for (final provider in MusicDataProvider.values) {
          if (provider.name == entry && !ordered.contains(provider)) {
            ordered.add(provider);
          }
        }
      }
    }
    for (final provider in MusicDataProvider.values) {
      if (!ordered.contains(provider)) ordered.add(provider);
    }
    final rawDisabled = value['disabledProviders'];
    final disabled = <MusicDataProvider>{};
    if (rawDisabled is List) {
      for (final entry in rawDisabled.take(16)) {
        if (entry is! String) continue;
        for (final provider in MusicDataProvider.values) {
          if (provider.name == entry) disabled.add(provider);
        }
      }
    }
    return MusicDataPreferences(
      autoLyrics: value['autoLyrics'] == true,
      syncedLyrics: value['syncedLyrics'] != false,
      artistPhotos: value['artistPhotos'] == true,
      albumArt: value['albumArt'] == true,
      extraInfo: value['extraInfo'] == true,
      allowMobileData: value['allowMobileData'] == true,
      providerPriority: List.unmodifiable(
        ordered.isEmpty ? defaults.providerPriority : ordered,
      ),
      disabledProviders: Set.unmodifiable(disabled),
    );
  }

  Map<String, Object> toJson() => {
    'autoLyrics': autoLyrics,
    'syncedLyrics': syncedLyrics,
    'artistPhotos': artistPhotos,
    'albumArt': albumArt,
    'extraInfo': extraInfo,
    'allowMobileData': allowMobileData,
    'providers': providerPriority.map((p) => p.name).toList(),
    'disabledProviders': disabledProviders.map((p) => p.name).toList(),
  };
}
