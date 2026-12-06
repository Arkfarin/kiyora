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

class _IndependentSectionsApi extends EmptyLibrary {
  final recent = Completer<List<api.Track>>();
  int libraryRequests = 0;

  @override
  Future<List<api.Track>> crateApiLibrary({
    required String sessionId,
    String? query,
    required int offset,
    required int limit,
  }) async {
    libraryRequests++;
    return [
      api.Track(
        id: 'track-one',
        title: 'Track One',
        revision: '1',
        artist: 'An Artist',
        album: 'An Album',
        durationMs: BigInt.from(90000),
      ),
    ];
  }

  @override
  Future<List<api.Track>> crateApiContentRecentlyPlayed({
    required String sessionId,
    required int limit,
  }) => recent.future;
}

void main() {
  testWidgets(
    'one delayed or failed home section does not block other sections',
    (tester) async {
      tester.view.physicalSize = const Size(1100, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final native = _IndependentSectionsApi();
      RustLib.initMock(api: native);
      final backend = BackendController()..session = TestApi.session;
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
      await tester.pump(const Duration(milliseconds: 20));
      expect(native.libraryRequests, 1);
      expect(find.text('Track One'), findsOneWidget);
      expect(find.text('В вашей медиатеке'), findsOneWidget);
      expect(find.text('Недавно прослушанное'), findsOneWidget);
      native.recent.completeError(StateError('recent unavailable'));
      await tester.pump();
      expect(find.text('Track One'), findsOneWidget);
      expect(find.textContaining('Недавно прослушанное:'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(tester.takeException(), isNull);
    },
  );
}
