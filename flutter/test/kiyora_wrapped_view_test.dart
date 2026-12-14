import 'dart:async';

import 'package:fl_chart/fl_chart.dart' as chart;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/theme/kiyora_theme.dart';
import 'package:kiyora/features/stats/kiyora_wrapped_view.dart';

const _day = 86400000;
final _start = DateTime.utc(2025, 1, 1).millisecondsSinceEpoch;
KiyoraWrappedData report({
  int plays = 17,
  String title = 'Local favorite',
  List<WrappedDayUi>? days,
  bool truncated = false,
}) => KiyoraWrappedData(
  fromMs: _start,
  throughMs: _start + 400 * _day,
  totalPlays: plays,
  uniqueTracks: plays == 0 ? 0 : 3,
  topTracks: plays == 0
      ? []
      : [
          WrappedTrackUi(
            trackId: 'track',
            title: title,
            artist: 'Artist A',
            plays: 8,
          ),
        ],
  topArtists: plays == 0
      ? []
      : [const WrappedGroupUi(name: 'Artist A', plays: 8)],
  topAlbums: plays == 0
      ? []
      : [const WrappedGroupUi(name: 'Album A', plays: 8)],
  topGenres: plays == 0
      ? []
      : [const WrappedGroupUi(name: 'Genre A', plays: 8)],
  activityByDay:
      days ?? (plays == 0 ? [] : [WrappedDayUi(dayStartMs: _start, plays: 8)]),
  dayActivityTruncated: truncated,
  earliestRecordedMs: plays == 0 ? null : _start,
);

void main() {
  Widget app(
    String session,
    Future<KiyoraWrappedData> Function(WrappedPeriodUi) load, {
    bool reducedMotion = false,
  }) => MaterialApp(
    theme: kiyoraTheme(Brightness.dark),
    home: Scaffold(
      body: MediaQuery(
        data: MediaQueryData(disableAnimations: reducedMotion),
        child: KiyoraWrappedView(sessionKey: session, load: load),
      ),
    ),
  );

  testWidgets(
    'period controls reload real report and ignore earlier period response',
    (tester) async {
      final requests = <(WrappedPeriodUi, Completer<KiyoraWrappedData>)>[];
      Future<KiyoraWrappedData> load(WrappedPeriodUi period) {
        final reply = Completer<KiyoraWrappedData>();
        requests.add((period, reply));
        return reply.future;
      }

      await tester.pumpWidget(app('a', load, reducedMotion: true));
      expect(requests.single.$1, WrappedPeriodUi.month);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      await tester.tap(find.text('Неделя'));
      await tester.pump();
      expect(requests.last.$1, WrappedPeriodUi.week);
      requests.last.$2.complete(report(title: 'Week track'));
      await tester.pumpAndSettle();
      requests.first.$2.complete(report(title: 'Old month track'));
      await tester.pumpAndSettle();
      expect(find.text('Week track'), findsOneWidget);
      expect(find.text('Old month track'), findsNothing);
      expect(find.text('Album A'), findsOneWidget);
      expect(find.text('Genre A'), findsOneWidget);
    },
  );

  testWidgets(
    'session change immediately clears data and rejects late old session reply',
    (tester) async {
      final stale = Completer<KiyoraWrappedData>();
      final latest = Completer<KiyoraWrappedData>();
      await tester.pumpWidget(app('a', (_) => stale.future));
      await tester.pumpWidget(app('b', (_) => latest.future));
      stale.complete(report(title: 'Other profile'));
      await tester.pump();
      expect(find.text('Other profile'), findsNothing);
      expect(find.text('Загружаем статистику…'), findsOneWidget);
      latest.complete(report(title: 'Current profile'));
      await tester.pumpAndSettle();
      expect(find.text('Current profile'), findsOneWidget);
      await tester.pumpWidget(app('c', (_) async => report(plays: 0)));
      await tester.pumpAndSettle();
      expect(find.text('Current profile'), findsNothing);
      expect(
        find.text('Нет записанных прослушиваний за этот период.'),
        findsOneWidget,
      );
    },
  );

  testWidgets('empty report explains missing coverage without inventing time', (
    tester,
  ) async {
    await tester.pumpWidget(app('a', (_) async => report(plays: 0)));
    await tester.pumpAndSettle();
    expect(
      find.text('История прослушиваний пока не записана.'),
      findsOneWidget,
    );
    expect(
      find.text('Нет записанных прослушиваний за этот период.'),
      findsOneWidget,
    );
    expect(find.text('0'), findsNWidgets(2));
    expect(find.textContaining('минут'), findsNothing);
  });

  testWidgets(
    'activity is capped at latest 366 UTC days with explicit coverage warning',
    (tester) async {
      final semantics = tester.ensureSemantics();
      final days = List.generate(
        367,
        (i) => WrappedDayUi(dayStartMs: _start + i * _day, plays: i + 1),
      );
      await tester.pumpWidget(
        app('a', (_) async => report(days: days, truncated: true)),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('последние 366 дней'), findsOneWidget);
      expect(
        find.bySemanticsLabel('01.01.2025 UTC: 1 прослушиваний'),
        findsNothing,
      );
      final rows = tester.widgetList<chart.BarChart>(
        find.byType(chart.BarChart),
      );
      expect(rows.fold(0, (sum, row) => sum + row.data.barGroups.length), 366);
      final first = rows.first.data;
      final group = first.barGroups.first;
      expect(
        first.barTouchData.touchTooltipData
            .getTooltipItem(group, 0, group.barRods.first, 0)
            ?.text,
        '02.01.2025 · 2',
      );
      expect(
        find.bySemanticsLabel('02.01.2025 UTC: 2 прослушиваний'),
        findsOneWidget,
      );
      expect(find.bySemanticsLabel('Прослушивания: 17'), findsOneWidget);
      semantics.dispose();
    },
  );

  testWidgets('failed load can retry without leaving the chosen period', (
    tester,
  ) async {
    var count = 0;
    await tester.pumpWidget(
      app('a', (_) async {
        if (++count == 1) throw StateError('mock failure');
        return report();
      }),
    );
    await tester.pumpAndSettle();
    expect(find.text('Не удалось загрузить статистику.'), findsOneWidget);
    await tester.tap(find.text('Повторить'));
    await tester.pumpAndSettle();
    expect(find.text('Local favorite'), findsOneWidget);
    expect(count, 2);
  });

  testWidgets('compact Android layout fits narrow viewport and large text', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: kiyoraTheme(Brightness.dark),
        home: Scaffold(
          body: MediaQuery(
            data: const MediaQueryData(
              textScaler: TextScaler.linear(1.5),
              disableAnimations: true,
            ),
            child: KiyoraWrappedView(
              sessionKey: 'a',
              load: (_) async => report(),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Твоя музыка в цифрах'), findsOneWidget);
    expect(find.text('Local favorite'), findsOneWidget);
  });
}
