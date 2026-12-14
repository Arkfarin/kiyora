import 'dart:async';

import 'package:flutter_slidable/flutter_slidable.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/api/auth.dart' as auth;
import 'package:kiyora/core/bridge/generated/api/edits.dart' as edits;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/routing/navigation.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/features/library/library_view.dart';
import 'package:kiyora/features/library/track_actions.dart';
import 'package:kiyora/features/queue/queue_view.dart';

import 'backend_controller_test.dart' show TestApi;

const session = api.Session(profileId: 'p', sessionId: 's', vaultId: 'v');

api.Queue queue(int revision) => api.Queue(
  id: 'q',
  revision: BigInt.from(revision),
  total: BigInt.two,
  shuffle: false,
  repeat: api.Repeat.off,
);

class _Native extends TestApi {
  int revision = 1;
  bool liked = false;
  final writes = <bool>[];
  final membershipRequests = <List<String>>[];
  Completer<void>? gate;

  @override
  Future<List<bool>> crateApiEditsFavoriteMembership({
    required String sessionId,
    required String setName,
    required List<String> trackIds,
  }) async {
    membershipRequests.add(List.of(trackIds));
    return List.filled(trackIds.length, liked);
  }

  @override
  Future<List<api.Track>> crateApiLibrary({
    required String sessionId,
    String? query,
    required int offset,
    required int limit,
  }) async => [
    for (var i = offset; i < 80 && i < offset + limit; i++)
      api.Track(
        id: 'track-$i',
        revision: '1',
        title: 'Song $i',
        artist: 'Artist',
        album: '',
        durationMs: BigInt.zero,
      ),
  ];

  @override
  Future<String> crateApiNewOperationId() async => 'op-${writes.length}';

  @override
  Future<edits.Command> crateApiEditsEdit({
    required String sessionId,
    required String operationId,
    required String entityId,
    required edits.LibraryEdit edit,
    required auth.Operation operation,
  }) async {
    final value = (edit as edits.LibraryEdit_Favorite).value;
    writes.add(value);
    await gate?.future;
    liked = value;
    return edits.Command(
      operationId: operationId,
      entityId: entityId,
      state: edits.CommandState.applied,
    );
  }

  @override
  Future<api.QueuePage> crateApiQueue({
    required String sessionId,
    required int offset,
    required int limit,
  }) async => api.QueuePage(
    queue: queue(revision),
    offset: offset,
    trackIds: ['track', 'track'].skip(offset).take(limit).toList(),
    details: List.filled((2 - offset).clamp(0, limit), null),
  );
}

void main() {
  late _Native native;
  late BackendController backend;
  setUp(() {
    native = _Native();
    RustLib.initMock(api: native);
    backend = BackendController()..session = session;
  });
  tearDown(() async {
    await backend.close();
    RustLib.dispose();
  });

  testWidgets('mobile swipe reveals favorite without applying it', (
    tester,
  ) async {
    var favorites = 0;
    var queued = 0;
    backend.queue.value = queue(1);
    Widget app({bool selecting = false, bool reducedMotion = false}) =>
        MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(disableAnimations: reducedMotion),
            child: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 360,
                  child: TrackRow(
                    backend: backend,
                    track: api.Track(
                      id: 'track',
                      revision: '1',
                      title: 'Song',
                      artist: 'Artist',
                      album: '',
                      durationMs: BigInt.zero,
                    ),
                    onPlay: () {},
                    onMenu: (_) {},
                    ownerSession: session.sessionId,
                    favorite: false,
                    onFavorite: () => favorites++,
                    onQueue: () => queued++,
                    mobile: true,
                    selecting: selecting,
                  ),
                ),
              ),
            ),
          ),
        );
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    final row = find.byType(Slidable);
    expect(row, findsOneWidget);
    await tester.drag(row, const Offset(-180, 0));
    await tester.pumpAndSettle();
    expect(favorites, 0);
    await tester.tap(find.text('В избранное'));
    await tester.pumpAndSettle();
    expect(favorites, 1);
    await tester.drag(row, const Offset(180, 0));
    await tester.pumpAndSettle();
    expect(queued, 0);
    await tester.tap(find.text('В очередь'));
    await tester.pumpAndSettle();
    expect(queued, 1);
    await tester.pumpWidget(app(selecting: true));
    expect(row, findsNothing);
    await tester.pumpWidget(app(reducedMotion: true));
    expect(row, findsNothing);
    expect(find.byTooltip('Добавить в избранное'), findsOneWidget);
  });

  testWidgets(
    'duplicate queue hearts unlock after a queue revision changes during write',
    (tester) async {
      backend.queue.value = queue(1);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: QueueView(backend: backend)),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byTooltip('Добавить в избранное'), findsNWidgets(2));
      native.gate = Completer<void>();
      await tester.tap(find.byTooltip('Добавить в избранное').first);
      await tester.pumpAndSettle();
      expect(find.byTooltip('Убрать из избранного'), findsNWidgets(2));
      expect(native.writes, [true]);
      native.revision = 2;
      backend.queue.value = queue(2);
      await tester.pumpAndSettle();
      native.gate!.complete();
      await tester.pumpAndSettle();
      expect(find.byTooltip('Убрать из избранного'), findsNWidgets(2));
      await tester.tap(find.byTooltip('Убрать из избранного').last);
      await tester.pumpAndSettle();
      expect(native.writes, [true, false]);
      expect(find.byTooltip('Добавить в избранное'), findsNWidgets(2));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('library row toggles without opening menu or starting playback', (
    tester,
  ) async {
    var plays = 0, menus = 0;
    var liked = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, update) => TrackRow(
              backend: backend,
              ownerSession: session.sessionId,
              favorite: liked,
              onFavorite: () => unawaited(
                setTrackFavorite(
                  backend,
                  'track',
                  !liked,
                ).then((_) => update(() => liked = !liked)),
              ),
              track: api.Track(
                id: 'track',
                revision: '1',
                title: 'Track',
                artist: 'Artist',
                album: '',
                durationMs: BigInt.zero,
              ),
              mobile: true,
              onPlay: () => plays++,
              onMenu: (_) => menus++,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Добавить в избранное'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Убрать из избранного'), findsOneWidget);
    expect(native.writes, [true]);
    expect(plays, 0);
    expect(menus, 0);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('library uses one membership batch for 80 rows', (tester) async {
    final navigation = MusicNavigation();
    addTearDown(navigation.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LibraryView(
            backend: backend,
            navigation: navigation,
            location: const MusicLocation(Destination.library),
            mobile: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(native.membershipRequests, hasLength(1));
    expect(native.membershipRequests.single, hasLength(80));
    expect(native.membershipRequests.single.toSet(), hasLength(80));
    expect(find.byTooltip('Добавить в избранное'), findsWidgets);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
