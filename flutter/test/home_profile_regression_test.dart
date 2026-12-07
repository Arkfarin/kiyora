import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/routing/navigation.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/features/home/home_view.dart';

import 'backend_controller_test.dart' show TestApi;
import 'desktop_shell_test.dart' show EmptyLibrary;

api.Track track(String title) => api.Track(
  id: title,
  title: title,
  revision: '1',
  artist: 'Artist',
  album: 'Album',
  durationMs: BigInt.from(90000),
);

class _HomeApi extends EmptyLibrary {
  final recent = <String, List<Completer<List<api.Track>>>>{};
  final historyPlays = <(String, String?)>[];
  @override
  Future<api.Queue> crateApiContentPlayListeningHistoryContext({
    required String sessionId,
    String? selectedTrackId,
  }) async {
    historyPlays.add((sessionId, selectedTrackId));
    return api.Queue(
      id: 'history',
      revision: BigInt.one,
      total: BigInt.one,
      position: BigInt.zero,
      currentTrackId: selectedTrackId,
      shuffle: false,
      repeat: api.Repeat.off,
    );
  }

  @override
  Future<List<api.Track>> crateApiContentRecentlyPlayed({
    required String sessionId,
    required int limit,
  }) {
    final request = Completer<List<api.Track>>();
    recent.putIfAbsent(sessionId, () => []).add(request);
    return request.future;
  }
}

class _Backend extends BackendController {
  void select(api.Session? next) {
    session = next;
    notifyListeners();
  }
}

void main() {
  testWidgets(
    'mobile history card retains menu and actual history playback at large text',
    (tester) async {
      tester.view.physicalSize = const Size(320, 740);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final native = _HomeApi();
      RustLib.initMock(api: native);
      final backend = _Backend()..session = TestApi.session;
      final navigation = MusicNavigation();
      addTearDown(() async {
        await backend.close();
        navigation.dispose();
        RustLib.dispose();
      });
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MediaQuery(
              data: const MediaQueryData(
                textScaler: TextScaler.linear(1.6),
                size: Size(320, 740),
              ),
              child: HomeView(
                backend: backend,
                navigation: navigation,
                mobile: true,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      native.recent['session']!.single.complete([
        track('History track with a long title'),
      ]);
      await tester.pumpAndSettle();
      final title = find.text('History track with a long title');
      await tester.ensureVisible(title);
      await tester.longPress(title);
      await tester.pumpAndSettle();
      expect(find.text('Добавить в очередь'), findsOneWidget);
      expect(native.historyPlays, isEmpty);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byTooltip('Действия с композицией'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Действия с композицией'));
      await tester.pumpAndSettle();
      expect(find.text('Добавить в очередь'), findsOneWidget);
      expect(native.historyPlays, isEmpty);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.ensureVisible(title);
      await tester.tap(title);
      await tester.pumpAndSettle();
      expect(native.historyPlays, [
        ('session', 'History track with a long title'),
      ]);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('home retains same-session data but fences profile changes', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1100, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final native = _HomeApi();
    RustLib.initMock(api: native);
    final backend = _Backend()..session = TestApi.session;
    final navigation = MusicNavigation();
    addTearDown(() async {
      await backend.close();
      navigation.dispose();
      RustLib.dispose();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: HomeView(backend: backend, navigation: navigation),
        ),
      ),
    );
    await tester.pump();
    native.recent['session']!.single.complete([
      track('Z recent'),
      track('A older'),
    ]);
    await tester.pump();
    await tester.pump();
    expect(find.text('Z recent'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('Z recent')).dx,
      lessThan(tester.getTopLeft(find.text('A older')).dx),
    );

    backend.libraryRevision.value++;
    await tester.pump();
    expect(find.text('Z recent'), findsOneWidget);
    final oldRequest = native.recent['session']!.last;

    backend.select(const api.Session(profileId: 'other', sessionId: 'other'));
    await tester.pump();
    expect(find.text('Z recent'), findsNothing);
    oldRequest.complete([track('Stale result')]);
    await tester.pump();
    expect(find.text('Stale result'), findsNothing);
    native.recent['other']!.single.complete([track('New profile')]);
    await tester.pump();
    await tester.pump();
    expect(find.text('New profile'), findsOneWidget);
    backend.libraryRevision.value++;
    await tester.pump();
    native.recent['other']!.last.completeError(StateError('unavailable'));
    await tester.pump();
    expect(find.textContaining('Недавно прослушанное:'), findsOneWidget);
    await tester.tap(find.text('Повторить'));
    await tester.pump();
    expect(find.textContaining('Недавно прослушанное:'), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    native.recent['other']!.last.complete([track('Recovered')]);
    await tester.pump();
    await tester.pump();
    expect(find.text('Recovered'), findsOneWidget);
    backend.select(null);
    await tester.pump();
    expect(find.text('Recovered'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });
}
