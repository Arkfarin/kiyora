import 'dart:async';
import 'dart:math' as math;

import 'package:fl_chart/fl_chart.dart' as chart;
import 'package:material_ui/material_ui.dart';

import 'package:kiyora_ui/kiyora_ui.dart';

enum WrappedPeriodUi {
  week('Неделя'),
  month('Месяц'),
  year('Год'),
  allTime('Всё время');

  const WrappedPeriodUi(this.label);
  final String label;
}

@immutable
class WrappedTrackUi {
  const WrappedTrackUi({
    required this.trackId,
    this.title,
    this.artist,
    required this.plays,
  });
  final String trackId;
  final String? title;
  final String? artist;
  final int plays;
}

@immutable
class WrappedGroupUi {
  const WrappedGroupUi({required this.name, required this.plays});
  final String name;
  final int plays;
}

@immutable
class WrappedDayUi {
  const WrappedDayUi({required this.dayStartMs, required this.plays});
  final int dayStartMs;
  final int plays;
}

/// Local occurrence ledger only. Counts are qualified plays, never minutes.
@immutable
class KiyoraWrappedData {
  const KiyoraWrappedData({
    required this.fromMs,
    required this.throughMs,
    required this.totalPlays,
    required this.uniqueTracks,
    required this.topTracks,
    required this.topArtists,
    required this.topAlbums,
    required this.topGenres,
    required this.activityByDay,
    required this.dayActivityTruncated,
    this.earliestRecordedMs,
  });

  final int fromMs;
  final int throughMs;
  final int totalPlays;
  final int uniqueTracks;
  final List<WrappedTrackUi> topTracks;
  final List<WrappedGroupUi> topArtists;
  final List<WrappedGroupUi> topAlbums;
  final List<WrappedGroupUi> topGenres;
  final List<WrappedDayUi> activityByDay;
  final bool dayActivityTruncated;
  final int? earliestRecordedMs;
}

/// Presentation has no bridge or provider dependency. Parent owns session
/// authorization and supplies a session-bound loader.
class KiyoraWrappedView extends StatefulWidget {
  const KiyoraWrappedView({
    super.key,
    required this.sessionKey,
    required this.load,
  });

  final String sessionKey;
  final Future<KiyoraWrappedData> Function(WrappedPeriodUi) load;

  @override
  State<KiyoraWrappedView> createState() => _KiyoraWrappedViewState();
}

class _KiyoraWrappedViewState extends State<KiyoraWrappedView> {
  WrappedPeriodUi _period = WrappedPeriodUi.month;
  KiyoraWrappedData? _data;
  bool _loading = true;
  bool _failed = false;
  int _epoch = 0;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  @override
  void didUpdateWidget(covariant KiyoraWrappedView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sessionKey != widget.sessionKey) _reload();
  }

  @override
  void dispose() {
    _epoch++;
    super.dispose();
  }

  void _reload() {
    final epoch = ++_epoch;
    final session = widget.sessionKey;
    final period = _period;
    final load = widget.load;
    // Clear immediately: never show old period/profile figures underneath
    // new controls, and do not retain them in an outgoing animation.
    _data = null;
    _loading = true;
    _failed = false;
    unawaited(() async {
      try {
        final result = await load(period).timeout(const Duration(seconds: 30));
        if (!mounted || epoch != _epoch || session != widget.sessionKey) return;
        setState(() {
          _data = result;
          _loading = false;
        });
      } catch (_) {
        if (!mounted || epoch != _epoch || session != widget.sessionKey) return;
        setState(() {
          _failed = true;
          _loading = false;
        });
      }
    }());
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = KiyoraColors.of(context);
    return ColoredBox(
      color: colors.canvas,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final wide = constraints.maxWidth >= 760;
          final padding = wide ? KiyoraMetrics.space32 : KiyoraMetrics.space16;
          return SingleChildScrollView(
            padding: EdgeInsets.all(padding),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 1040),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      'KIYORA / WRAPPED',
                      style: theme.textTheme.labelLarge?.copyWith(
                        color: theme.colorScheme.primary,
                        letterSpacing: 1.4,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Semantics(
                      header: true,
                      child: Text(
                        'Твоя музыка в цифрах',
                        style: theme.textTheme.headlineMedium,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'Личная статистика по записанным прослушиваниям.',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: colors.secondary,
                      ),
                    ),
                    const SizedBox(height: 20),
                    SegmentedActionGroup<WrappedPeriodUi>(
                      options: {
                        for (final period in WrappedPeriodUi.values)
                          period: period.label,
                      },
                      selected: _period,
                      onChanged: (period) {
                        if (_period == period) return;
                        setState(() {
                          _period = period;
                          _reload();
                        });
                      },
                    ),
                    const SizedBox(height: 24),
                    if (_loading)
                      Semantics(
                        liveRegion: true,
                        child: Column(
                          children: [
                            if (!MediaQuery.disableAnimationsOf(context))
                              const LinearProgressIndicator(),
                            const SizedBox(height: 16),
                            const Text('Загружаем статистику…'),
                          ],
                        ),
                      )
                    else if (_failed)
                      _Surface(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text('Не удалось загрузить статистику.'),
                            const SizedBox(height: 8),
                            ObsidianButton(
                              onPressed: () => setState(_reload),
                              label: 'Повторить',
                            ),
                          ],
                        ),
                      )
                    else if (_data case final data?)
                      _Report(data: data, wide: wide, period: _period),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

String _date(int ms) {
  final date = DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
  String two(int number) => number.toString().padLeft(2, '0');
  return '${two(date.day)}.${two(date.month)}.${date.year}';
}

class _Surface extends StatelessWidget {
  const _Surface({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final colors = KiyoraColors.of(context);
    return Material(
      color: colors.panel,
      shape: RoundedRectangleBorder(
        side: BorderSide(color: colors.border),
        borderRadius: BorderRadius.circular(KiyoraMetrics.overlayRadius),
      ),
      child: Padding(padding: const EdgeInsets.all(16), child: child),
    );
  }
}

class _Report extends StatelessWidget {
  const _Report({required this.data, required this.wide, required this.period});
  final KiyoraWrappedData data;
  final bool wide;
  final WrappedPeriodUi period;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = KiyoraColors.of(context);
    final summary = [
      _Metric(
        label: 'Прослушивания',
        value: data.totalPlays,
        icon: Icons.headphones,
      ),
      _Metric(
        label: 'Уникальные треки',
        value: data.uniqueTracks,
        icon: Icons.library_music_outlined,
      ),
    ];
    final rankings = [
      _Ranking(
        title: 'Топ треков',
        icon: Icons.music_note_outlined,
        rows: [
          for (final track in data.topTracks)
            (
              track.title?.trim().isNotEmpty == true
                  ? track.title!
                  : 'Трек недоступен',
              track.artist,
              track.plays,
            ),
        ],
      ),
      _Ranking(
        title: 'Топ исполнителей',
        icon: Icons.person_outline,
        rows: [
          for (final group in data.topArtists) (group.name, null, group.plays),
        ],
      ),
      _Ranking(
        title: 'Топ альбомов',
        icon: Icons.album_outlined,
        rows: [
          for (final group in data.topAlbums) (group.name, null, group.plays),
        ],
      ),
      _Ranking(
        title: 'Топ жанров',
        icon: Icons.library_music_outlined,
        rows: [
          for (final group in data.topGenres) (group.name, null, group.plays),
        ],
      ),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          period == WrappedPeriodUi.allTime
              ? 'Всё время · по ${_date(data.throughMs)} (UTC)'
              : '${_date(data.fromMs)} — ${_date(data.throughMs)} (UTC)',
          style: theme.textTheme.bodySmall?.copyWith(color: colors.secondary),
        ),
        const SizedBox(height: 12),
        _Surface(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                data.earliestRecordedMs == null
                    ? 'История прослушиваний пока не записана.'
                    : 'Первая доступная запись: ${_date(data.earliestRecordedMs!)} (UTC).',
                style: theme.textTheme.titleSmall,
              ),
              const SizedBox(height: 6),
              Text(
                'В отчёт входят только подтверждённые прослушивания из новой истории. Старые записи без даты не учитываются. Полнота истории не гарантируется.',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colors.secondary,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        ResponsiveGrid(
          maxColumns: wide ? 2 : 1,
          minItemWidth: 240,
          children: summary,
        ),
        const SizedBox(height: 16),
        if (data.totalPlays == 0)
          const _Surface(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.insights_outlined, size: 32),
                SizedBox(height: 12),
                Text('Нет записанных прослушиваний за этот период.'),
                SizedBox(height: 6),
                Text(
                  'Выберите другой период или возвращайтесь после новых прослушиваний.',
                ),
              ],
            ),
          )
        else ...[
          _Activity(data: data),
          const SizedBox(height: 16),
          for (final ranking in rankings) ...[
            ranking,
            const SizedBox(height: 12),
          ],
        ],
      ],
    );
  }
}

class _Metric extends StatelessWidget {
  const _Metric({required this.label, required this.value, required this.icon});
  final String label;
  final int value;
  final IconData icon;
  @override
  Widget build(BuildContext context) => Semantics(
    label: '$label: $value',
    excludeSemantics: true,
    child: ObsidianStat(label: label, value: '$value', icon: icon),
  );
}

class _Ranking extends StatelessWidget {
  const _Ranking({required this.title, required this.icon, required this.rows});
  final String title;
  final IconData icon;
  final List<(String, String?, int)> rows;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = KiyoraColors.of(context);
    return _Surface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(icon, size: 20, color: theme.colorScheme.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text(title, style: theme.textTheme.titleLarge),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (rows.isEmpty)
            Text(
              'Нет доступных данных.',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: colors.secondary,
              ),
            ),
          for (var i = 0; i < rows.length; i++)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Semantics(
                label: '${i + 1}. ${rows[i].$1}, ${rows[i].$3} прослушиваний',
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: 32,
                      child: Text(
                        '${i + 1}',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: colors.secondary,
                        ),
                      ),
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(rows[i].$1, style: theme.textTheme.titleSmall),
                          if (rows[i].$2 case final artist?
                              when artist.trim().isNotEmpty)
                            Text(
                              artist,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: colors.secondary,
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 12),
                    Flexible(
                      flex: 0,
                      child: Text(
                        '${rows[i].$3}',
                        style: theme.textTheme.titleSmall,
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _Activity extends StatelessWidget {
  const _Activity({required this.data});
  final KiyoraWrappedData data;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = KiyoraColors.of(context);
    final ordered = data.activityByDay.toList()
      ..sort((a, b) => a.dayStartMs.compareTo(b.dayStartMs));
    final truncated = data.dayActivityTruncated || ordered.length > 366;
    final days = ordered
        .skip(ordered.length > 366 ? ordered.length - 366 : 0)
        .toList();
    final maxPlays = days.fold(
      1,
      (max, day) => day.plays > max ? day.plays : max,
    );
    return _Surface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            header: true,
            child: Text(
              'Активность по дням (UTC)',
              style: theme.textTheme.titleLarge,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            'Дни с записанными прослушиваниями, в хронологическом порядке.',
            style: theme.textTheme.bodySmall?.copyWith(color: colors.secondary),
          ),
          if (truncated) ...[
            const SizedBox(height: 8),
            Text(
              'Показаны только последние 366 дней с записями. Более ранняя активность входит в общие итоги.',
              style: theme.textTheme.bodySmall?.copyWith(color: colors.warning),
            ),
          ],
          const SizedBox(height: 16),
          if (days.isEmpty)
            const Text('Нет доступных данных по дням.')
          else ...[
            _DayActivityChart(days: days, maxPlays: maxPlays),
            const SizedBox(height: 12),
            Text(
              '${_date(days.first.dayStartMs)} — ${_date(days.last.dayStartMs)} · максимум $maxPlays за день',
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: const Text('Числа по дням'),
              children: [
                for (final day in days.reversed)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Semantics(
                      label:
                          '${_date(day.dayStartMs)} UTC: ${day.plays} прослушиваний',
                      excludeSemantics: true,
                      child: Row(
                        children: [
                          Expanded(child: Text(_date(day.dayStartMs))),
                          Text('${day.plays}'),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// Renders the existing wrapped intensity chart with fl_chart. Each row has a
/// bounded number of days so even the full year remains legible on a phone.
class _DayActivityChart extends StatelessWidget {
  const _DayActivityChart({required this.days, required this.maxPlays});

  final List<WrappedDayUi> days;
  final int maxPlays;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = KiyoraColors.of(context);
    const width = KiyoraMetrics.space12;
    const gap = KiyoraMetrics.space4;
    return LayoutBuilder(
      builder: (context, constraints) {
        final perRow = math.max(
          1,
          ((constraints.maxWidth + gap) / (width + gap)).floor(),
        );
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: gap,
          children: [
            for (var i = 0; i < days.length; i += perRow)
              _row(
                days.sublist(i, math.min(i + perRow, days.length)),
                theme,
                colors,
              ),
          ],
        );
      },
    );
  }

  Widget _row(List<WrappedDayUi> days, ThemeData theme, KiyoraColors colors) {
    const width = KiyoraMetrics.space12;
    const gap = KiyoraMetrics.space4;
    return SizedBox(
      width: (width + gap) * days.length - gap,
      height: KiyoraMetrics.space24,
      child: Stack(
        fit: StackFit.expand,
        clipBehavior: Clip.none,
        children: [
          chart.BarChart(
            chart.BarChartData(
              alignment: chart.BarChartAlignment.start,
              groupsSpace: gap,
              minY: 0,
              maxY: 1,
              titlesData: const chart.FlTitlesData(show: false),
              gridData: const chart.FlGridData(show: false),
              borderData: chart.FlBorderData(show: false),
              barTouchData: chart.BarTouchData(
                touchTooltipData: chart.BarTouchTooltipData(
                  getTooltipColor: (_) => colors.raised,
                  getTooltipItem: (group, _, _, _) {
                    final day = days[group.x];
                    return chart.BarTooltipItem(
                      '${_date(day.dayStartMs)} · ${day.plays}',
                      theme.textTheme.bodySmall!,
                    );
                  },
                ),
              ),
              barGroups: [
                for (final (index, day) in days.indexed)
                  chart.BarChartGroupData(
                    x: index,
                    barRods: [
                      chart.BarChartRodData(
                        toY: 1,
                        width: width,
                        color: Color.lerp(
                          colors.card,
                          theme.colorScheme.primary,
                          (day.plays / maxPlays).clamp(0.15, 1.0),
                        ),
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ],
                  ),
              ],
            ),
            duration: Duration.zero,
          ),
          IgnorePointer(
            child: Row(
              spacing: gap,
              children: [
                for (final day in days)
                  Semantics(
                    label:
                        '${_date(day.dayStartMs)} UTC: ${day.plays} прослушиваний',
                    child: const SizedBox(width: width),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
