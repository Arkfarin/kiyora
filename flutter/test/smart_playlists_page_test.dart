import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/api/intelligence_stats.dart'
    as stats;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/core/theme/kiyora_theme.dart';
import 'package:kiyora/features/stats/smart_playlists_page.dart';
import 'package:material_ui/material_ui.dart';

import 'desktop_shell_test.dart' show EmptyLibrary;

class _Api extends EmptyLibrary {
  final plays = <(String, List<String>, int)>[];
  final scans = <int>[];
  Completer<stats.SmartPlaylistPage>? gate;

  api.Track track(String id) => api.Track(
    id: id,
    revision: '1',
    title: id,
    artist: '',
    album: '',
    durationMs: BigInt.one,
  );

  @override
  Future<stats.SmartPlaylistPage> crateApiIntelligenceStatsSmartPlaylist({
    required String sessionId,
    required stats.SmartPlaylistRules rules,
    required int offset,
    required int limit,
  }) async {
    expect(sessionId, 'session');
    if (limit == 256) {
      scans.add(offset);
      if (offset == 256 && gate != null) return gate!.future;
      if (offset == 256)
        return stats.SmartPlaylistPage(
          tracks: [track('third')],
          playHistoryBounded: false,
          scanLimitReached: false,
        );
    }
    return stats.SmartPlaylistPage(
      tracks: [track('first'), track('second')],
      nextOffset: limit,
      playHistoryBounded: false,
      scanLimitReached: false,
    );
  }

  @override
  Future<api.Queue> crateApiPlay({
    required String sessionId,
    required List<String> trackIds,
    required int position,
  }) async {
    plays.add((sessionId, List.of(trackIds), position));
    return api.Queue(
      id: 'queue-${plays.length}',
      revision: BigInt.one,
      total: BigInt.from(trackIds.length),
      position: BigInt.from(position),
      currentTrackId: trackIds[position],
      shuffle: false,
      repeat: api.Repeat.off,
    );
  }
}

Future<void> _tap(WidgetTester tester, String label) async {
  final finder = find.text(label);
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pump();
}

void main() {
  testWidgets(
    'actual page installs complete queue, shuffles all IDs, and fences a changed queue',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1100, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final native = _Api();
      RustLib.initMock(api: native);
      final backend = BackendController()
        ..session = const api.Session(
          profileId: 'profile',
          sessionId: 'session',
          vaultId: 'vault',
        );
      addTearDown(() async {
        await backend.close();
        RustLib.dispose();
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: kiyoraTheme(Brightness.dark),
          home: SmartPlaylistsPage(backend: backend),
        ),
      );
      await tester.pumpAndSettle();
      await _tap(tester, 'Слушать всё');
      await tester.pumpAndSettle();
      expect(native.scans, [0, 256]);
      expect(native.plays.single.$1, 'session');
      expect(native.plays.single.$2, ['first', 'second', 'third']);
      expect(native.plays.single.$3, 0);
      expect(backend.queue.value!.total, BigInt.from(3));
      await _tap(tester, 'Перемешать');
      await tester.pumpAndSettle();
      expect(native.plays.length, 2);
      expect(
        native.plays.last.$2,
        unorderedEquals(['first', 'second', 'third']),
      );
      expect(native.plays.last.$3, 0);
      native.gate = Completer<stats.SmartPlaylistPage>();
      await _tap(tester, 'Слушать всё');
      expect(native.scans.last, 256);
      await backend.play(['manual'], 0);
      native.gate!.complete(
        stats.SmartPlaylistPage(
          tracks: [native.track('third')],
          playHistoryBounded: false,
          scanLimitReached: false,
        ),
      );
      await tester.pumpAndSettle();
      expect(native.plays.length, 3);
      expect(native.plays.last.$2, ['manual']);
      expect(backend.queue.value!.currentTrackId, 'manual');
      expect(find.textContaining('Повторите запуск'), findsOneWidget);
      await _tap(tester, 'first');
      await tester.pumpAndSettle();
      expect(native.plays.last.$2, ['first']);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
