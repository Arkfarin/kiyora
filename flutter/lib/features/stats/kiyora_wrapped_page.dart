import 'package:material_ui/material_ui.dart';

import '../../core/bridge/generated/api/intelligence_stats.dart' as stats;
import '../../core/state/backend_controller.dart';
import 'kiyora_wrapped_view.dart';

/// Session-aware adapter: the presentation component never handles a raw
/// bridge session or receives a credential/private Telegram identifier.
class KiyoraWrappedPage extends StatelessWidget {
  const KiyoraWrappedPage({super.key, required this.backend});

  final BackendController backend;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('KIYORA Wrapped')),
    body: AnimatedBuilder(
      animation: backend,
      builder: (context, _) {
        final sessionId = backend.session?.sessionId;
        if (sessionId == null || !backend.hasLibrary) {
          return const Center(
            child: Padding(
              padding: EdgeInsets.all(24),
              child: Text(
                'Откройте профиль с медиатекой, чтобы увидеть статистику.',
              ),
            ),
          );
        }
        return KiyoraWrappedView(
          sessionKey: sessionId,
          load: (period) => _load(sessionId, period),
        );
      },
    ),
  );

  Future<KiyoraWrappedData> _load(
    String session,
    WrappedPeriodUi period,
  ) async {
    final report = await stats.kiyoraWrapped(
      sessionId: session,
      period: switch (period) {
        WrappedPeriodUi.week => stats.WrappedPeriod.week,
        WrappedPeriodUi.month => stats.WrappedPeriod.month,
        WrappedPeriodUi.year => stats.WrappedPeriod.year,
        WrappedPeriodUi.allTime => stats.WrappedPeriod.allTime,
      },
      top: 20,
    );
    // All values originate from the local QualifiedListening ledger. There is
    // no duration in these receipts, so this screen never estimates minutes.
    return KiyoraWrappedData(
      fromMs: report.fromMs.toInt(),
      throughMs: report.throughMs.toInt(),
      totalPlays: report.totalPlays.toInt(),
      uniqueTracks: report.uniqueTracks.toInt(),
      topTracks: [
        for (final track in report.topTracks)
          WrappedTrackUi(
            trackId: track.trackId,
            title: track.title,
            artist: track.artist,
            plays: track.plays.toInt(),
          ),
      ],
      topArtists: [
        for (final item in report.topArtists)
          WrappedGroupUi(name: item.name, plays: item.plays.toInt()),
      ],
      topAlbums: [
        for (final item in report.topAlbums)
          WrappedGroupUi(name: item.name, plays: item.plays.toInt()),
      ],
      topGenres: [
        for (final item in report.topGenres)
          WrappedGroupUi(name: item.name, plays: item.plays.toInt()),
      ],
      activityByDay: [
        for (final day in report.activityByDay)
          WrappedDayUi(
            dayStartMs: day.dayStartMs.toInt(),
            plays: day.plays.toInt(),
          ),
      ],
      dayActivityTruncated: report.dayActivityTruncated,
      earliestRecordedMs: report.earliestRecordedMs?.toInt(),
    );
  }
}
