import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/api/auth.dart' as auth;
import 'package:kiyora/core/bridge/generated/api/content.dart' as content;
import 'package:kiyora/core/bridge/generated/api/edits.dart' as edits;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/routing/navigation.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/features/library/library_view.dart';

import 'backend_controller_test.dart' show TestApi;

const session = api.Session(profileId: 'p', sessionId: 's', vaultId: 'v');

api.Queue queue(int revision) => api.Queue(
  id: 'queue',
  revision: BigInt.from(revision),
  total: BigInt.one,
  shuffle: false,
  repeat: api.Repeat.off,
);

api.Track track(int n) => api.Track(
  id: 'track-$n',
  revision: '1',
  title: 'Song $n',
  artist: 'Artist',
  album: '',
  durationMs: BigInt.zero,
);

class _Native extends TestApi {
  final calls = <(String, String, BigInt, List<String>, bool)>[];
  final memberships = <List<String>>[];
  Completer<void>? gate;
  bool fail = false;

  @override
  Future<List<api.Track>> crateApiLibrary({
    required String sessionId,
    String? query,
    required int offset,
    required int limit,
  }) async =>
      [for (var i = 0; i < 4; i++) track(i)]
          .where((t) => t.title.contains(query ?? ''))
          .skip(offset)
          .take(limit)
          .toList();

  @override
  Future<List<bool>> crateApiEditsFavoriteMembership({
    required String sessionId,
    required String setName,
    required List<String> trackIds,
  }) async {
    memberships.add(List.of(trackIds));
    return List.filled(trackIds.length, false);
  }

  @override
  Future<edits.PlaylistPage?> crateApiEditsPlaylist({
    required String sessionId,
    required String playlistId,
    required String query,
    required int offset,
    required int limit,
  }) async => edits.PlaylistPage(
    id: playlistId,
    title: 'Collection',
    revision: '1',
    total: BigInt.from(3),
    offset: offset,
    items: [
      edits.PlaylistEntry(entryId: 'a', position: 0, track: track(0)),
      edits.PlaylistEntry(entryId: 'b', position: 1, track: track(1)),
      edits.PlaylistEntry(entryId: 'c', position: 2, track: track(0)),
    ].skip(offset).take(limit).toList(),
  );

  @override
  Future<content.Artwork?> crateApiContentPlaylistArtwork({
    required String sessionId,
    required String playlistId,
    required auth.Operation operation,
  }) async => null;

  @override
  Future<api.Queue> crateApiEditQueue({
    required String sessionId,
    required String queueId,
    required BigInt revision,
    required api.QueueEdit edit,
  }) async {
    final append = edit as api.QueueEdit_Append;
    calls.add((
      sessionId,
      queueId,
      revision,
      List.of(append.trackIds),
      append.next,
    ));
    await gate?.future;
    if (fail)
      throw const api.BridgeError(
        code: 'Conflict',
        message: 'changed',
        retryable: false,
      );
    return queue(revision.toInt() + 1);
  }

  @override
  Future<api.QueuePage> crateApiQueue({
    required String sessionId,
    required int offset,
    required int limit,
  }) async =>
      api.QueuePage(queue: queue(9), offset: offset, trackIds: [], details: []);
}

Future<BackendController> mount(
  WidgetTester tester,
  _Native native, {
  bool playlist = false,
  bool mobile = false,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1000, 900);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  RustLib.initMock(api: native);
  final b = BackendController()
    ..session = session
    ..queue.value = queue(1);
  final nav = MusicNavigation();
  addTearDown(() async {
    await b.close();
    nav.dispose();
    RustLib.dispose();
  });
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: LibraryView(
          backend: b,
          navigation: nav,
          location: playlist
              ? const MusicLocation(
                  Destination.playlist,
                  id: 'playlist',
                  title: 'Collection',
                )
              : const MusicLocation(Destination.library),
          mobile: mobile,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return b;
}

Future<void> selectMode(WidgetTester tester) async {
  await tester.tap(find.text('Выбрать композиции'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'queued bulk action cannot silently rebase to a newer queue revision',
    (tester) async {
      final native = _Native();
      final b = await mount(tester, native);
      await selectMode(tester);
      await tester.tap(find.text('Song 0'));
      await tester.pumpAndSettle();
      final gate = Completer<api.Queue>();
      final preceding = b.playContext((_) => gate.future);
      await tester.tap(find.byTooltip('Выбранные в очередь'));
      await tester.pump();
      expect(native.calls, isEmpty);
      gate.complete(queue(2));
      await preceding;
      await tester.pumpAndSettle();
      expect(native.calls, isEmpty);
      expect(b.queue.value?.revision, BigInt.two);
      expect(find.textContaining('Добавление не подтверждено'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Ctrl and Shift select a range, append once in list order, no per-track detail',
    (tester) async {
      final native = _Native();
      await mount(tester, native);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.tap(find.text('Song 0'));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.tap(find.text('Song 2'));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(find.text('Выбрано: 3'), findsOneWidget);
      await tester.tap(find.byTooltip('Выбранные в очередь'));
      await tester.pumpAndSettle();
      final call = native.calls.single;
      expect(
        (call.$1, call.$2, call.$3, call.$5),
        ('s', 'queue', BigInt.one, false),
      );
      expect(call.$4, ['track-0', 'track-1', 'track-2']);
      expect(native.trackReads, isEmpty);
      expect(native.memberships.length, 1);
      expect(find.text('Выбрано: 3'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'playlist duplicate occurrences remain distinct, next action is single flight',
    (tester) async {
      final native = _Native()..gate = Completer<void>();
      await mount(tester, native, playlist: true);
      await selectMode(tester);
      await tester.tap(find.text('Выбрать загруженные строки'));
      await tester.pumpAndSettle();
      expect(find.text('Выбрано: 3'), findsOneWidget);
      await tester.tap(find.byTooltip('Выбранные следующими'));
      await tester.pump();
      await tester.tap(find.byTooltip('Выбранные следующими'));
      await tester.pump();
      expect(native.calls.length, 1);
      expect(native.calls.single.$4, ['track-0', 'track-1', 'track-0']);
      expect(native.calls.single.$5, isTrue);
      native.gate!.complete();
      await tester.pumpAndSettle();
      expect(find.text('Выбрано: 3'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'projection revision clears selection; profile switch discards late result',
    (tester) async {
      final native = _Native()..gate = Completer<void>();
      final b = await mount(tester, native);
      await selectMode(tester);
      await tester.tap(find.text('Выбрать загруженные строки'));
      await tester.pumpAndSettle();
      b.libraryRevision.value++;
      await tester.pumpAndSettle();
      expect(find.text('Выбрано: 4'), findsNothing);
      await selectMode(tester);
      await tester.tap(find.text('Выбрать загруженные строки'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Выбранные в очередь'));
      await tester.pump();
      b.session = const api.Session(
        profileId: 'p',
        sessionId: 's',
        vaultId: 'different',
      );
      b.queue.value = queue(8);
      b.notifyListeners();
      native.gate!.complete();
      await tester.pumpAndSettle();
      expect(b.queue.value?.revision, BigInt.from(8));
      expect(find.text('Выбрано: 4'), findsNothing);
      expect(native.calls.length, 1);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'failed append reconciles current queue and requires explicit reselection',
    (tester) async {
      final native = _Native()..fail = true;
      final b = await mount(tester, native, mobile: true);
      await selectMode(tester);
      await tester.tap(find.text('Song 0'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Выбранные в очередь'));
      await tester.pumpAndSettle();
      expect(native.calls.length, 1);
      expect(b.queue.value?.revision, BigInt.from(9));
      expect(find.textContaining('Добавление не подтверждено'), findsOneWidget);
      expect(find.byTooltip('Выбранные в очередь'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
