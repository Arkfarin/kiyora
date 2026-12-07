import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import 'package:material_ui/material_ui.dart';

import '../../core/bridge/generated/api/content.dart' as content;
import '../../core/bridge/generated/api/music_intelligence.dart' as mi;
import '../../core/state/backend_controller.dart';
import '../../core/state/enrichment_cache.dart';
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

class _TrackEnrichmentState extends State<TrackEnrichment> {
  String? _requestKey;
  (String?, String?, String?)? _requestSession;
  (String?, String?)? _trackOwner;
  int _requestEpoch = 0;
  Future<CachedEnrichment?>? _future;
  MusicDataPreferences? _currentPreferences;

  (String?, String?, String?) get _sessionIdentity {
    final session = widget.backend.session;
    return (session?.sessionId, session?.profileId, session?.vaultId);
  }

  (String?, String?) get _owner {
    final session = widget.backend.session;
    return (session?.profileId, session?.vaultId);
  }

  @override
  void initState() {
    super.initState();
    widget.backend.addListener(_backendChanged);
    _trackOwner = _owner;
  }

  void _backendChanged() {
    if (!mounted || _requestSession == _sessionIdentity) {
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
      _requestKey = null;
    }
    if (!identical(oldWidget.track, widget.track) ||
        oldWidget.backend != widget.backend) {
      _trackOwner = _owner;
    }
    _configure();
  }

  void _configure() {
    final scope = MusicDataScope.maybeOf(context);
    final prefs = scope?.preferences;
    _currentPreferences = prefs;
    final active = widget.backend.session;
    final session = active?.sessionId;
    _requestSession = _sessionIdentity;
    final wantArtist =
        prefs != null &&
        (prefs.artistPhotos || prefs.extraInfo) &&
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
        _trackOwner != _owner ||
        prefs == null ||
        (!wantArtist && !wantCover && !wantRecording)) {
      _requestEpoch++;
      _requestKey = null;
      _future = null;
      return;
    }
    final cacheKey = EnrichmentCacheKey(
      vaultId: active?.vaultId ?? '',
      track: widget.track,
      wikidata: prefs.providerEnabled(MusicDataProvider.wikidata),
      commons:
          prefs.artistPhotos &&
          prefs.providerEnabled(MusicDataProvider.commons),
    );
    final root = scope?.cacheDirectory;
    final candidate = root != null && active != null
        ? EnrichmentCacheStore(directory: root, profileId: active.profileId)
        : null;
    final cache = candidate != null && candidate.supports(cacheKey)
        ? candidate
        : null;
    final key = jsonEncode([
      session,
      active?.profileId,
      cacheKey.identity,
      root,
      wantArtist,
      wantCover,
      wantRecording,
      prefs.extraInfo,
      prefs.allowMobileData,
      cacheKey.wikidata,
      cacheKey.commons,
      prefs.disabledProviders.map((provider) => provider.name).toList()..sort(),
    ]);
    if (_requestKey == key) return;
    _requestKey = key;
    final epoch = ++_requestEpoch;
    _future = _lookup(
      session: session,
      track: widget.track.id,
      requestKey: key,
      requestEpoch: epoch,
      sessionIdentity: _sessionIdentity,
      cacheKey: cacheKey,
      cache: cache,
      preferences: prefs,
      wantArtist: wantArtist,
      wantCover: wantCover,
      wantRecording: wantRecording,
    );
  }

  Future<CachedEnrichment?> _lookup({
    required String session,
    required String track,
    required String requestKey,
    required int requestEpoch,
    required (String?, String?, String?) sessionIdentity,
    required EnrichmentCacheKey cacheKey,
    required EnrichmentCacheStore? cache,
    required MusicDataPreferences preferences,
    required bool wantArtist,
    required bool wantCover,
    required bool wantRecording,
  }) async {
    bool current() =>
        mounted &&
        _requestEpoch == requestEpoch &&
        _requestKey == requestKey &&
        _sessionIdentity == sessionIdentity &&
        _trackOwner == _owner &&
        widget.track.id == track;

    // Rust looks up its current projected metadata, including optimistic local
    // edits. Verify that it still matches this details panel before consuming
    // disk data or associating a successful remote response with a cache key.
    Future<bool> matchesRust() async {
      if (cache == null) return current();
      if (!current()) return false;
      try {
        final actual = await content.track(sessionId: session, trackId: track);
        return current() &&
            actual != null &&
            EnrichmentCacheKey(
                  vaultId: cacheKey.vaultId,
                  track: actual,
                  wikidata: cacheKey.wikidata,
                  commons: cacheKey.commons,
                ).identity ==
                cacheKey.identity;
      } catch (_) {
        return false;
      }
    }

    final cached = cache == null
        ? const CachedEnrichment()
        : await cache.read(
            cacheKey,
            artist: wantArtist,
            artwork: wantCover,
            recording: wantRecording,
          );
    if (!await matchesRust()) return null;
    final fetchArtist = wantArtist && cached.artist == null;
    final fetchCover = wantCover && cached.artwork == null;
    final fetchRecording = wantRecording && cached.recording == null;
    if (!fetchArtist && !fetchCover && !fetchRecording) return cached;
    // A local hit can be shown without mobile data consent or a live provider.
    // Only the missing components can cause an HTTP request.
    if (!await MusicNetworkPolicy.allowsExternalLookup(preferences)) {
      return current() ? cached : null;
    }
    if (!current()) return null;
    mi.ExternalArtist? artist;
    mi.ExternalArtwork? artwork;
    mi.ExternalRecording? recording;
    Object? failure;
    await Future.wait<void>([
      if (fetchArtist)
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
      if (fetchCover)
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
      if (fetchRecording)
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
    if (!await matchesRust()) return null;
    final fresh = CachedEnrichment(
      artist: artist == null ? null : _filterArtist(artist!, cacheKey),
      artwork: artwork,
      recording: recording,
    );
    if (cache != null && !fresh.empty) {
      try {
        await cache.put(cacheKey, fresh, isCurrent: current);
      } catch (_) {
        // A read-only disk or failed cache write never hides a Rust result.
      }
    }
    if (!current()) return null;
    final result = CachedEnrichment(
      artist: fresh.artist ?? cached.artist,
      artwork: fresh.artwork ?? cached.artwork,
      recording: fresh.recording ?? cached.recording,
    );
    // One provider can fail while another succeeds, including a local hit.
    if (result.empty && failure != null) {
      throw StateError('External enrichment is unavailable');
    }
    return result;
  }

  mi.ExternalArtist _filterArtist(
    mi.ExternalArtist artist,
    EnrichmentCacheKey key,
  ) {
    final allowImage = key.wikidata && key.commons;
    return mi.ExternalArtist(
      name: artist.name,
      country: artist.country,
      disambiguation: artist.disambiguation,
      description: key.wikidata ? artist.description : null,
      image: allowImage ? artist.image : null,
      imageMime: allowImage ? artist.imageMime : null,
      imageAuthor: allowImage ? artist.imageAuthor : null,
      imageLicense: allowImage ? artist.imageLicense : null,
      imageLicenseUrl: allowImage ? artist.imageLicenseUrl : null,
      source: artist.source,
    );
  }

  Future<void> _openPublicLink(Uri uri) async {
    // Both callers supply a URI already checked against the public provider
    // allowlist; no URL is launched automatically.
    try {
      if (Platform.isLinux) {
        final result = await Process.run('xdg-open', [uri.toString()]);
        if (result.exitCode == 0) return;
      } else if (Platform.isAndroid) {
        await const MethodChannel('io.github.arkfarin.kiyora/host')
            .invokeMethod<void>('openMusicDataUrl', uri.toString());
        return;
      }
    } catch (_) {
      // The browser or platform opener may be unavailable.
    }
    if (!mounted) return;
    try {
      await Clipboard.setData(ClipboardData(text: uri.toString()));
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(const SnackBar(content: Text('Ссылка скопирована')));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(content: Text('Не удалось открыть ссылку')),
        );
      }
    }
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
    final uri = publicEnrichmentSourceUri(source);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Источник: ${parts.join(' · ')}',
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: KiyoraColors.of(context).muted),
        ),
        if (uri != null)
          TextButton(
            onPressed: () => unawaited(_openPublicLink(uri)),
            child: const Text('Открыть источник'),
          ),
      ],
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
    return FutureBuilder<CachedEnrichment?>(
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
        final imageLicenseUri = publicEnrichmentLicenseUri(
          artist?.imageLicenseUrl,
        );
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
                  when prefs.artistPhotos &&
                      artist.image != null &&
                      license.trim().isNotEmpty)
                Text(
                  'Изображение: ${artist.imageAuthor ?? 'Wikimedia Commons'} · $license',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              if (artist.image != null &&
                  prefs.artistPhotos &&
                  imageLicenseUri != null)
                TextButton(
                  onPressed: () => unawaited(_openPublicLink(imageLicenseUri)),
                  child: const Text('Открыть лицензию изображения'),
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
