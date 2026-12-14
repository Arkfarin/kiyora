import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:smooth_sheets/smooth_sheets.dart';

import '../../core/bridge/generated/api/content.dart' as content;
import '../../core/routing/navigation.dart';
import '../../core/state/backend_controller.dart';
import '../../core/state/music_data_scope.dart';
import '../../core/state/sync_capabilities.dart';

import 'package:kiyora_ui/kiyora_ui.dart';

import '../../core/widgets/artwork.dart';
import 'track_enrichment.dart';

/// Details are built from the local projection. Unavailable fields are omitted;
/// the UI must never infer sample rate, channel count or listening statistics.
List<(String, String)> knownTrackFields(content.TrackDetail track) {
  final metadata = track.metadata;
  final values = <(String, String)>[];
  void add(String name, String value) {
    if (value.trim().isNotEmpty) values.add((name, value.trim()));
  }

  add('Исполнитель', metadata.artist);
  add('Альбом', metadata.album);
  add('Исполнитель альбома', metadata.albumArtist);
  if (metadata.year > 0) add('Год выпуска', '${metadata.year}');
  add('Жанр', metadata.genre);
  add('Композитор', metadata.composer);
  if (metadata.trackNumber > 0) {
    add('Номер композиции', '${metadata.trackNumber}');
  }
  if (metadata.trackTotal > 0) {
    add('Всего композиций на диске', '${metadata.trackTotal}');
  }
  if (metadata.discNumber > 0) add('Номер диска', '${metadata.discNumber}');
  if (metadata.durationMs > BigInt.zero) {
    final seconds = metadata.durationMs ~/ BigInt.from(1000);
    final minutes = seconds ~/ BigInt.from(60);
    final remainder = seconds % BigInt.from(60);
    add('Длительность', '$minutes:${remainder.toString().padLeft(2, '0')}');
  }
  add('Кодек', metadata.codec);
  if (metadata.bitrate > 0) {
    add('Битрейт', '${metadata.bitrate} кбит/с');
  }
  for (final source in track.sources) {
    if (source.sizeBytes case final size? when size > BigInt.zero) {
      final mib = size.toDouble() / (1024 * 1024);
      add('Размер файла', '${mib.toStringAsFixed(1)} МиБ');
      break;
    }
  }
  add('Комментарий', metadata.comment);
  add('Авторские права', metadata.copyright);
  add('Издатель', metadata.publisher);
  add('Язык', metadata.language);
  return values;
}

/// The same view is used by the Android expandable sheet and Linux now-playing
/// information panel. Track data is already loaded or fetched through FRB.
class TrackDetails extends StatelessWidget {
  const TrackDetails({
    super.key,
    required this.backend,
    required this.track,
    this.navigation,
    this.onLyrics,
    this.onEdit,
    this.onOffline,
    this.onFavorite,
    this.showArtwork = true,
  });

  final BackendController backend;
  final content.TrackDetail? track;
  final MusicNavigation? navigation;
  final VoidCallback? onLyrics;
  final VoidCallback? onEdit;
  final VoidCallback? onOffline;
  final ValueChanged<bool>? onFavorite;
  final bool showArtwork;

  void _navigate(BuildContext context, Destination destination) {
    final detail = track;
    if (detail == null || navigation == null) return;
    final metadata = detail.metadata;
    if (destination == Destination.artist && metadata.artist.isEmpty) return;
    if (destination == Destination.album && metadata.album.isEmpty) return;
    navigation!.go(
      MusicLocation(
        destination,
        title: destination == Destination.album
            ? metadata.album
            : metadata.artist,
        artist: destination == Destination.album
            ? (metadata.albumArtist.isNotEmpty
                  ? metadata.albumArtist
                  : metadata.artist)
            : metadata.artist,
      ),
    );
  }

  Future<void> _copy(BuildContext context) async {
    final detail = track;
    if (detail == null) return;
    final lines = <String>[
      detail.metadata.title,
      for (final (label, value) in knownTrackFields(detail)) '$label: $value',
    ];
    await Clipboard.setData(ClipboardData(text: lines.join('\n')));
    if (context.mounted) {
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(const SnackBar(content: Text('Сведения скопированы')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final detail = track;
    final theme = Theme.of(context);
    final tokens = KiyoraColors.of(context);
    if (detail == null) {
      return const Padding(
        padding: EdgeInsets.all(KiyoraMetrics.space24),
        child: Text('Выберите композицию, чтобы посмотреть сведения.'),
      );
    }
    final metadata = detail.metadata;
    final fields = knownTrackFields(detail);
    final technical = <String>{
      'Длительность',
      'Кодек',
      'Битрейт',
      'Размер файла',
    };
    final session = backend.session?.sessionId;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (showArtwork && session != null) ...[
              ClipRRect(
                borderRadius: BorderRadius.circular(
                  KiyoraMetrics.surfaceRadius,
                ),
                child: MusicArtwork(
                  sessionId: session,
                  trackId: detail.id,
                  digest: metadata.artworkDigest,
                  artist: metadata.artist,
                  album: metadata.album,
                  size: 112,
                ),
              ),
              const SizedBox(width: KiyoraMetrics.space16),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    metadata.title.isEmpty ? 'Без названия' : metadata.title,
                    style: theme.textTheme.titleLarge,
                  ),
                  if (metadata.artist.isNotEmpty) ...[
                    const SizedBox(height: KiyoraMetrics.space4),
                    Text(
                      metadata.artist,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: tokens.secondary,
                      ),
                    ),
                  ],
                  if (metadata.album.isNotEmpty)
                    Text(
                      metadata.album,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: tokens.muted,
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: KiyoraMetrics.space16),
        AdaptiveActionBar(
          primary: onFavorite != null && backend.hasLibrary
              ? ValueListenableBuilder<int>(
                  valueListenable: backend.favoriteRevision,
                  builder: (context, _, child) => FutureBuilder<bool>(
                    future: backend.isFavorite(detail.id),
                    builder: (context, snapshot) {
                      final liked = snapshot.data == true;
                      return ObsidianButton(
                        icon: liked
                            ? Icons.favorite_rounded
                            : Icons.favorite_border_rounded,
                        label: liked ? 'В избранном' : 'В избранное',
                        variant: liked
                            ? ObsidianButtonVariant.secondary
                            : ObsidianButtonVariant.primary,
                        onPressed:
                            !snapshot.hasData || !canEditLocalFavorite(backend)
                            ? null
                            : () => onFavorite!(!liked),
                      );
                    },
                  ),
                )
              : ObsidianButton(
                  label: 'Копировать',
                  icon: Icons.copy_outlined,
                  onPressed: () => _copy(context),
                ),
          secondary: [
            if (onOffline != null)
              ObsidianButton(
                label: 'Скачать',
                icon: Icons.download_outlined,
                onPressed: onOffline,
              ),
          ],
          overflow: [
            if (navigation != null && metadata.artist.isNotEmpty)
              ObsidianMenuAction(
                label: 'Исполнитель',
                icon: Icons.person_outline,
                onPressed: () => _navigate(context, Destination.artist),
              ),
            if (navigation != null && metadata.album.isNotEmpty)
              ObsidianMenuAction(
                label: 'Альбом',
                icon: Icons.album_outlined,
                onPressed: () => _navigate(context, Destination.album),
              ),
            if (onEdit != null)
              ObsidianMenuAction(
                label: 'Редактировать',
                icon: Icons.edit_outlined,
                onPressed: onEdit,
              ),
            if (onLyrics != null)
              ObsidianMenuAction(
                label: 'Текст песни',
                icon: Icons.lyrics_outlined,
                onPressed: onLyrics,
              ),
            if (onFavorite != null && backend.hasLibrary)
              ObsidianMenuAction(
                label: 'Копировать',
                icon: Icons.copy_outlined,
                onPressed: () => _copy(context),
              ),
          ],
        ),
        const SizedBox(height: KiyoraMetrics.space24),
        InfoTable(
          sections: [
            if (fields.any((f) => !technical.contains(f.$1)))
              InfoSection(
                title: 'Композиция',
                children: [
                  for (final (name, value) in fields)
                    if (!technical.contains(name))
                      InfoRow(label: name, value: value),
                ],
              ),
            if (fields.any((f) => technical.contains(f.$1)))
              TechnicalDetailsTable(
                fields: [
                  for (final field in fields)
                    if (technical.contains(field.$1)) field,
                ],
              ),
          ],
        ),
        const SizedBox(height: KiyoraMetrics.space20),
        TrackEnrichment(backend: backend, track: detail),
        const SizedBox(height: KiyoraMetrics.space24),
      ],
    );
  }
}

Future<void> showTrackDetailsSheet(
  BuildContext context,
  BackendController backend,
  content.TrackDetail detail, {
  MusicNavigation? navigation,
  VoidCallback? onLyrics,
  VoidCallback? onEdit,
  VoidCallback? onOffline,
  ValueChanged<bool>? onFavorite,
}) {
  // Modal sheets are inserted into Navigator's overlay, above the ordinary
  // library subtree. Capture the device-local opt-in policy explicitly so
  // sheet lookups enforce the same policy as the desktop details panel.
  final dataScope = MusicDataScope.maybeOf(context);
  final theme = Theme.of(context);
  final hostContext = context;
  return Navigator.of(context).push<void>(
    ModalSheetRoute<void>(
      swipeDismissible: true,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      transitionDuration: KiyoraMotion.of(context)
          .duration(context, KiyoraMotionRole.panel),
      viewportBuilder: (context, child) =>
          SafeArea(bottom: false, child: SheetViewport(child: child)),
      builder: (context) {
        final sheet = Sheet(
          initialOffset: const SheetOffset(0.7),
          snapGrid: const SheetSnapGrid.stepless(
            minOffset: SheetOffset(0.35),
            maxOffset: SheetOffset(1),
          ),
          scrollConfiguration: const SheetScrollConfiguration(),
          decoration: MaterialSheetDecoration(
            size: SheetSize.stretch,
            color: theme.bottomSheetTheme.modalBackgroundColor,
            shape: theme.bottomSheetTheme.shape,
            clipBehavior: Clip.antiAlias,
          ),
          child: SafeArea(
            top: false,
            child: Column(
              children: [
                Center(
                  child: Container(
                    margin: const EdgeInsets.symmetric(
                      vertical: KiyoraMetrics.space16,
                    ),
                    width: 32,
                    height: 4,
                    decoration: BoxDecoration(
                      color: theme.colorScheme.onSurfaceVariant,
                      borderRadius: BorderRadius.circular(
                        KiyoraMetrics.smallRadius,
                      ),
                    ),
                  ),
                ),
                Expanded(
                  child: ListView(
                    primary: true,
                    padding: const EdgeInsets.symmetric(
                      horizontal: KiyoraMetrics.space20,
                    ),
                    children: [
                      Text('Сведения', style: theme.textTheme.headlineSmall),
                      const SizedBox(height: KiyoraMetrics.space20),
                      TrackDetails(
                        backend: backend,
                        track: detail,
                        navigation: navigation,
                        onLyrics: onLyrics,
                        // Close the sheet before opening the editor. Keeping
                        // the source overflow route mounted caused its menu
                        // to resurface as soon as the dialog was dismissed.
                        onEdit: onEdit == null
                            ? null
                            : () {
                                Navigator.of(context).pop();
                                WidgetsBinding.instance.addPostFrameCallback((
                                  _,
                                ) {
                                  if (hostContext.mounted) onEdit();
                                });
                              },
                        onOffline: onOffline,
                        onFavorite: onFavorite,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
        if (dataScope == null) return sheet;
        return MusicDataScope(
          preferences: dataScope.preferences,
          cacheDirectory: dataScope.cacheDirectory,
          child: sheet,
        );
      },
    ),
  );
}
