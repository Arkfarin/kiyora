import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/bridge/generated/api/content.dart' as content;
import '../../core/bridge/generated/api/music_intelligence.dart' as mi;
import '../../core/state/backend_controller.dart';
import '../../core/state/music_data_preferences.dart';
import '../../core/state/music_data_scope.dart';
import '../../core/state/music_network_policy.dart';
import '../../core/theme/kiyora_theme.dart';

/// Enrichment is requested only for an open details panel. The Rust scheduler
/// manages bounded HTTP requests; this widget never scans the music library.
class TrackEnrichment extends StatefulWidget {
  const TrackEnrichment({
    super.key,
    required this.backend,
    required this.track,
  });

  final BackendController backend;
  final content.TrackDetail track;

  @override
  State<TrackEnrichment> createState() => _TrackEnrichmentState();
}

class _EnrichmentResult {
  const _EnrichmentResult({this.artist, this.artwork, this.recording});
  final mi.ExternalArtist? artist;
  final mi.ExternalArtwork? artwork;
  final mi.ExternalRecording? recording;

  bool get empty => artist == null && artwork == null && recording == null;
}

class _TrackEnrichmentState extends State<TrackEnrichment> {
  String? _requestKey;
  String? _requestSession;
  int _requestEpoch = 0;
  Future<_EnrichmentResult?>? _future;
  MusicDataPreferences? _currentPreferences;

  @override
  void initState() {
    super.initState();
    widget.backend.addListener(_backendChanged);
  }

  void _backendChanged() {
    if (!mounted || _requestSession == widget.backend.session?.sessionId) {
      return;
    }
    // The same details route can outlive a profile switch. Never display
    // results fetched on behalf of the previously selected profile.
    setState(_configure);
  }

  @override
  void dispose() {
    _requestEpoch++;
    _requestKey = null;
    widget.backend.removeListener(_backendChanged);
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _configure();
  }

  @override
  void didUpdateWidget(covariant TrackEnrichment oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.backend != widget.backend) {
      oldWidget.backend.removeListener(_backendChanged);
      widget.backend.addListener(_backendChanged);
    }
    _configure();
  }

  void _configure() {
    final prefs = MusicDataScope.maybeOf(context)?.preferences;
    _currentPreferences = prefs;
    final session = widget.backend.session?.sessionId;
    _requestSession = session;
    final wantArtist =
        prefs != null &&
        prefs.artistPhotos &&
        prefs.providerEnabled(MusicDataProvider.musicBrainz);
    final wantRecording =
        prefs != null &&
        prefs.extraInfo &&
        prefs.providerEnabled(MusicDataProvider.musicBrainz);
    final wantCover =
        prefs != null &&
        prefs.albumArt &&
        prefs.providerEnabled(MusicDataProvider.musicBrainz) &&
        prefs.providerEnabled(MusicDataProvider.coverArtArchive) &&
        (widget.track.metadata.artworkDigest?.isEmpty ?? true);
    if (session == null ||
        prefs == null ||
        (!wantArtist && !wantCover && !wantRecording)) {
      _requestEpoch++;
      _requestKey = null;
      _future = null;
      return;
    }
    final key =
        '$session/${widget.track.id}/${widget.track.revision}/'
        '$wantArtist/$wantCover/$wantRecording/'
        '${prefs.artistPhotos}/${prefs.extraInfo}/${prefs.allowMobileData}/'
        '${prefs.disabledProviders.join(',')}';
    if (_requestKey == key) return;
    _requestKey = key;
    final epoch = ++_requestEpoch;
    _future = _lookup(
      session: session,
      track: widget.track.id,
      requestKey: key,
      requestEpoch: epoch,
      preferences: prefs,
      wantArtist: wantArtist,
      wantCover: wantCover,
      wantRecording: wantRecording,
    );
  }

  Future<_EnrichmentResult?> _lookup({
    required String session,
    required String track,
    required String requestKey,
    required int requestEpoch,
    required MusicDataPreferences preferences,
    required bool wantArtist,
    required bool wantCover,
    required bool wantRecording,
  }) async {
    if (!await MusicNetworkPolicy.allowsExternalLookup(preferences))
      return null;
    bool current() =>
        mounted &&
        _requestEpoch == requestEpoch &&
        _requestKey == requestKey &&
        widget.backend.session?.sessionId == session &&
        widget.track.id == track;
    // Mobile connectivity/policy checks can await Android platform channels.
    // If the user disabled a provider or changed profile meanwhile, no
    // request should leave the device after that await.
    if (!current()) return null;
    mi.ExternalArtist? artist;
    mi.ExternalArtwork? artwork;
    mi.ExternalRecording? recording;
    Object? failure;
    await Future.wait<void>([
      if (wantArtist)
        () async {
          try {
            if (!current()) return;
            artist = await mi.lookupExternalArtist(
              sessionId: session,
              trackId: track,
              priority: mi.LookupPriority.page,
            );
          } catch (error) {
            failure = error;
          }
        }(),
      if (wantCover)
        () async {
          try {
            if (!current()) return;
            artwork = await mi.lookupExternalCover(
              sessionId: session,
              trackId: track,
              priority: mi.LookupPriority.page,
            );
          } catch (error) {
            failure = error;
          }
        }(),
      if (wantRecording)
        () async {
          try {
            if (!current()) return;
            recording = await mi.lookupExternalRecording(
              sessionId: session,
              trackId: track,
              priority: mi.LookupPriority.page,
            );
          } catch (error) {
            failure = error;
          }
        }(),
    ]);
    // One provider can fail while another succeeds. Report errors only when
    // neither source could supply trustworthy information.
    if (!current()) return null;
    if (artist == null &&
        artwork == null &&
        recording == null &&
        failure != null) {
      throw StateError('External enrichment is unavailable');
    }
    return _EnrichmentResult(
      artist: artist,
      artwork: artwork,
      recording: recording,
    );
  }

  Widget _source(BuildContext context, mi.EnrichmentSource source) {
    final attribution = source.attribution.trim().isEmpty
        ? source.provider
        : source.attribution;
    final parts = <String>[
      attribution,
      if (source.license case final license? when license.trim().isNotEmpty)
        license.trim(),
    ];
    return Text(
      'Источник: ${parts.join(' · ')}',
      style: Theme.of(context).textTheme.bodySmall
          ?.copyWith(color: KiyoraColors.of(context).muted),
    );
  }

  Widget _heading(BuildContext context, String text) => Padding(
    padding: const EdgeInsets.only(
      top: KiyoraMetrics.space20,
      bottom: KiyoraMetrics.space8,
    ),
    child: Text(text, style: Theme.of(context).textTheme.titleMedium),
  );

  @override
  Widget build(BuildContext context) {
    final future = _future;
    if (future == null) return const SizedBox.shrink();
    return FutureBuilder<_EnrichmentResult?>(
      future: future,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return Padding(
            padding: const EdgeInsets.symmetric(
              vertical: KiyoraMetrics.space12,
            ),
            child: Row(
              children: [
                const SizedBox.square(
                  dimension: KiyoraMetrics.space16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: KiyoraMetrics.space12),
                Flexible(
                  child: Text(
                    'Ищем дополнительные сведения…',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ],
            ),
          );
        }
        if (snapshot.hasError) {
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: KiyoraMetrics.space8),
            child: Row(
              children: [
                const Expanded(
                  child: Text('Внешние сведения временно недоступны.'),
                ),
                TextButton(
                  onPressed: () => setState(() {
                    _requestKey = null;
                    _configure();
                  }),
                  child: const Text('Повторить'),
                ),
              ],
            ),
          );
        }
        final info = snapshot.data;
        if (info == null || info.empty) return const SizedBox.shrink();
        final prefs = _currentPreferences;
        if (prefs == null) return const SizedBox.shrink();
        final artist = info.artist;
        final artwork = info.artwork;
        final recording = info.recording;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (artist != null) ...[
              _heading(context, 'Об исполнителе'),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (artist.image case final image?
                      when prefs.artistPhotos && image.isNotEmpty) ...[
                    ClipRRect(
                      borderRadius: BorderRadius.circular(
                        KiyoraMetrics.surfaceRadius,
                      ),
                      child: Image.memory(
                        image,
                        width: 88,
                        height: 88,
                        fit: BoxFit.cover,
                        errorBuilder: (_, _, _) => const SizedBox.shrink(),
                      ),
                    ),
                    const SizedBox(width: KiyoraMetrics.space12),
                  ],
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          artist.name,
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        if (artist.country case final country?
                            when prefs.extraInfo && country.trim().isNotEmpty)
                          Text('Страна: $country'),
                        if (artist.description case final description?
                            when prefs.extraInfo &&
                                description.trim().isNotEmpty)
                          Text(description),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: KiyoraMetrics.space8),
              _source(context, artist.source),
              if (artist.imageLicense case final license?
                  when prefs.artistPhotos && license.trim().isNotEmpty)
                Text(
                  'Изображение: ${artist.imageAuthor ?? 'Wikimedia Commons'} · $license',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
            ],
            if (recording != null && prefs.extraInfo) ...[
              _heading(context, 'Международный каталог'),
              Text(
                recording.title,
                style: Theme.of(context).textTheme.titleMedium,
              ),
              if (recording.artist.trim().isNotEmpty) Text(recording.artist),
              const SizedBox(height: KiyoraMetrics.space8),
              _source(context, recording.source),
            ],
            if (artwork != null && artwork.bytes.isNotEmpty) ...[
              _heading(context, 'Обложка альбома из внешнего источника'),
              Align(
                alignment: Alignment.centerLeft,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(
                    KiyoraMetrics.surfaceRadius,
                  ),
                  child: Image.memory(
                    artwork.bytes,
                    width: 144,
                    height: 144,
                    fit: BoxFit.cover,
                    errorBuilder: (_, _, _) => const SizedBox.shrink(),
                  ),
                ),
              ),
              const SizedBox(height: KiyoraMetrics.space8),
              _source(context, artwork.source),
            ],
          ],
        );
      },
    );
  }
}
