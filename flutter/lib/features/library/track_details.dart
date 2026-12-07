import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/bridge/generated/api/content.dart' as content;
import '../../core/routing/navigation.dart';
import '../../core/state/backend_controller.dart';
import '../../core/state/music_data_scope.dart';
import '../../core/state/sync_capabilities.dart';
import '../../core/theme/kiyora_theme.dart';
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
  if (metadata.discNumber > 0) add('Номер диска', '${metadata.discNumber}');
  if (metadata.durationMs > BigInt.zero) {
    final seconds = metadata.durationMs ~/ BigInt.from(1000);
    final minutes = seconds ~/ BigInt.from(60);
    final remainder = seconds % BigInt.from(60);
    add(
      'Продолжительность',
      '$minutes:${remainder.toString().padLeft(2, '0')}',
    );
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

  Widget _sectionTitle(BuildContext context, String title) => Padding(
    padding: const EdgeInsets.only(
      top: KiyoraMetrics.space20,
      bottom: KiyoraMetrics.space8,
    ),
    child: Text(title, style: Theme.of(context).textTheme.titleMedium),
  );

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
      'Продолжительность',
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
        const SizedBox(height: KiyoraMetrics.space12),
        Wrap(
          spacing: KiyoraMetrics.space8,
          runSpacing: KiyoraMetrics.space4,
          children: [
            if (onFavorite != null && backend.hasLibrary)
              ValueListenableBuilder<int>(
                valueListenable: backend.favoriteRevision,
                builder: (context, _, child) => FutureBuilder<bool>(
                  future: backend.isFavorite(detail.id),
                  builder: (context, snapshot) {
                    final liked = snapshot.data == true;
                    return ActionChip(
                      avatar: Icon(
                        liked ? Icons.favorite : Icons.favorite_border,
                        size: 18,
                      ),
                      label: Text(liked ? 'В избранном' : 'В избранное'),
                      onPressed:
                          !snapshot.hasData || !canEditLocalFavorite(backend)
                          ? null
                          : () => onFavorite!(!liked),
                    );
                  },
                ),
              ),
            if (navigation != null && metadata.artist.isNotEmpty)
              ActionChip(
                avatar: const Icon(Icons.person_outline, size: 18),
                label: const Text('Исполнитель'),
                onPressed: () => _navigate(context, Destination.artist),
              ),
            if (navigation != null && metadata.album.isNotEmpty)
              ActionChip(
                avatar: const Icon(Icons.album_outlined, size: 18),
                label: const Text('Альбом'),
                onPressed: () => _navigate(context, Destination.album),
              ),
            if (onOffline != null)
              ActionChip(
                avatar: const Icon(Icons.download_outlined, size: 18),
                label: const Text('Скачать'),
                onPressed: onOffline,
              ),
            if (onEdit != null)
              ActionChip(
                avatar: const Icon(Icons.edit_outlined, size: 18),
                label: const Text('Редактировать'),
                onPressed: onEdit,
              ),
            if (onLyrics != null)
              ActionChip(
                avatar: const Icon(Icons.lyrics_outlined, size: 18),
                label: const Text('Текст песни'),
                onPressed: onLyrics,
              ),
            ActionChip(
              avatar: const Icon(Icons.copy_outlined, size: 18),
              label: const Text('Копировать'),
              onPressed: () => _copy(context),
            ),
          ],
        ),
        _sectionTitle(context, 'Композиция'),
        for (final (name, value) in fields)
          if (!technical.contains(name)) _field(context, name, value),
        if (fields.any((f) => technical.contains(f.$1))) ...[
          _sectionTitle(context, 'Аудиофайл'),
          for (final (name, value) in fields)
            if (technical.contains(name)) _field(context, name, value),
        ],
        TrackEnrichment(backend: backend, track: detail),
        const SizedBox(height: KiyoraMetrics.space24),
      ],
    );
  }

  Widget _field(BuildContext context, String label, String value) => Padding(
    padding: const EdgeInsets.symmetric(vertical: KiyoraMetrics.space8),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 136,
          child: Text(
            label,
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: KiyoraColors.of(context).secondary),
          ),
        ),
        const SizedBox(width: KiyoraMetrics.space8),
        Expanded(
          child: Text(value, style: Theme.of(context).textTheme.bodyMedium),
        ),
      ],
    ),
  );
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
  return showModalBottomSheet<void>(
    context: context,
    useSafeArea: true,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (context) {
      final sheet = DraggableScrollableSheet(
        initialChildSize: 0.7,
        minChildSize: 0.35,
        maxChildSize: 1,
        expand: false,
        builder: (context, controller) => ListView(
          controller: controller,
          padding: const EdgeInsets.symmetric(
            horizontal: KiyoraMetrics.space20,
          ),
          children: [
            Text('Сведения', style: Theme.of(context).textTheme.headlineSmall),
            const SizedBox(height: KiyoraMetrics.space20),
            TrackDetails(
              backend: backend,
              track: detail,
              navigation: navigation,
              onLyrics: onLyrics,
              onEdit: onEdit,
              onOffline: onOffline,
              onFavorite: onFavorite,
            ),
          ],
        ),
      );
      if (dataScope == null) return sheet;
      return MusicDataScope(
        preferences: dataScope.preferences,
        cacheDirectory: dataScope.cacheDirectory,
        child: sheet,
      );
    },
  );
}
