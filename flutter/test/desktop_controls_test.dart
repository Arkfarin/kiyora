import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora_ui/kiyora_ui.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/api/content.dart' as content;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/routing/navigation.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/features/queue/queue_view.dart';
import 'package:kiyora/features/player/player.dart';
import 'package:kiyora/features/settings/settings_view.dart';

import 'backend_controller_test.dart' show TestApi;

final testQueue = api.Queue(
  id: 'queue',
  revision: BigInt.one,
  total: BigInt.from(3),
  shuffle: false,
  repeat: api.Repeat.off,
);

class QueueApi extends TestApi {
  final moves = <api.QueueEdit>[];
  api.Queue currentQueue = testQueue;

  @override
  Future<api.QueuePage> crateApiQueue({
    required String sessionId,
    required int offset,
    required int limit,
  }) async => api.QueuePage(
    queue: currentQueue,
    offset: offset,
    trackIds: ['first', 'second', 'third'].skip(offset).take(limit).toList(),
    details: [
      for (final _ in ['first', 'second', 'third'].skip(offset).take(limit))
        null,
    ],
  );
  @override
  Future<content.TrackDetail?> crateApiContentTrack({
    required String sessionId,
    required String trackId,
  }) async => null;

  @override
  Future<api.Queue> crateApiEditQueue({
    required String sessionId,
    required String queueId,
    required BigInt revision,
    required api.QueueEdit edit,
  }) async {
    expect(queueId, currentQueue.id);
    expect(revision, currentQueue.revision);
    moves.add(edit);
    currentQueue = api.Queue(
      id: currentQueue.id,
      revision: revision + BigInt.one,
      total: currentQueue.total,
      shuffle: false,
      repeat: api.Repeat.off,
    );
    return currentQueue;
  }
}

class RecordingController extends BackendController {
  final moves = <api.QueueEdit>[];
  final transports = <api.Transport>[];
  final selectedProfiles = <String>[];
  final volumeChanges = <double>[];
  @override
  Future<void> editQueue(api.QueueEdit edit) async {
    moves.add(edit);
  }

  @override
  Future<void> transport(api.Transport command) async {
    transports.add(command);
  }

  @override
  Future<void> setVolume(double volume) async {
    volumeChanges.add(volume);
    playbackVolume.value = volume;
  }

  @override
  Future<void> chooseProfile(String id) async {
    selectedProfiles.add(id);
    session = api.Session(profileId: id, sessionId: 'session');
    notifyListeners();
  }
}

void main() {
  late RecordingController backend;
  late QueueApi native;
  setUp(() {
    native = QueueApi();
    RustLib.initMock(api: native);
    backend = RecordingController()..session = TestApi.session;
    backend.queue.value = testQueue;
  });
  tearDown(() async {
    await backend.close();
    RustLib.dispose();
  });

  api.Playback playing(String id) => api.Playback.playing(
    trackId: id,
    positionMs: BigInt.from(1000),
    durationMs: BigInt.from(10000),
  );

  testWidgets('desktop volume and mute retain the previous audible level', (
    tester,
  ) async {
    backend.playbackVolume.value = 0.6;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(child: DesktopVolumeControl(backend: backend)),
        ),
      ),
    );
    expect(find.byTooltip('Выключить звук'), findsOneWidget);
    await tester.tap(find.byTooltip('Выключить звук'));
    await tester.pump();
    expect(backend.volumeChanges, [0.0]);
    expect(find.byTooltip('Включить звук'), findsOneWidget);
    await tester.tap(find.byTooltip('Включить звук'));
    await tester.pump();
    expect(backend.volumeChanges, [0.0, 0.6]);
    final slider = find.byKey(const ValueKey('desktop-volume-slider'));
    expect(slider, findsOneWidget);
    await tester.drag(slider, const Offset(-25, 0));
    await tester.pump();
    expect(backend.volumeChanges.length, 3);
    expect(backend.volumeChanges.last, inInclusiveRange(0.0, 1.0));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('restored mute uses previous level after player remount', (
    tester,
  ) async {
    backend.playbackVolume.value = 0;
    final saved = <double>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DesktopVolumeControl(
            backend: backend,
            lastAudibleVolume: 0.34,
            onLastAudibleVolumeChanged: saved.add,
          ),
        ),
      ),
    );
    await tester.tap(find.byTooltip('Включить звук'));
    await tester.pump();
    expect(backend.volumeChanges, [0.34]);
    await tester.tap(find.byTooltip('Выключить звук'));
    await tester.pump();
    expect(backend.volumeChanges, [0.34, 0]);
    expect(saved, [0.34]);
  });

  testWidgets(
    'Android mini player swipes navigate occurrences once, taps still open player',
    (tester) async {
      var opened = 0;
      backend.playback.value = playing('first');
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            bottomNavigationBar: PlayerBar(
              backend: backend,
              mobile: true,
              openPlayer: () => opened++,
              openQueue: () {},
              openLyrics: () {},
            ),
          ),
        ),
      );
      await tester.pump();
      final target = find.byKey(const ValueKey('mini-player-swipe-target'));
      expect(target, findsOneWidget);
      await tester.drag(target, const Offset(-100, 0));
      await tester.pump();
      expect(backend.transports, [const api.Transport.next()]);
      await tester.drag(target, const Offset(100, 0));
      await tester.pump();
      expect(backend.transports, [
        const api.Transport.next(),
        const api.Transport.previous(),
      ]);
      await tester.drag(target, const Offset(-25, 0));
      await tester.pump();
      expect(backend.transports, hasLength(2));
      await tester.tap(target);
      await tester.pump();
      expect(opened, 1);
      backend.queue.value = api.Queue(
        id: 'single',
        revision: BigInt.zero,
        total: BigInt.one,
        shuffle: false,
        repeat: api.Repeat.off,
      );
      await tester.drag(target, const Offset(-110, 0));
      await tester.pump();
      expect(
        backend.transports,
        hasLength(2),
        reason: 'a single occurrence has nowhere to skip',
      );
    },
  );

  testWidgets('desktop player keeps volume and transport within 900 px', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(900, 620);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    backend.playback.value = playing('first');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          bottomNavigationBar: PlayerBar(
            backend: backend,
            mobile: false,
            openPlayer: () {},
            openQueue: () {},
            openLyrics: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('desktop-volume-slider')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('mini player follows buffering and idle without track metadata', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PlayerBar(
            backend: backend,
            mobile: true,
            openPlayer: () {},
            openQueue: () {},
            openLyrics: () {},
          ),
        ),
      ),
    );
    expect(find.byTooltip('Пауза'), findsNothing);
    backend.playback.value = api.Playback.buffering(
      trackId: 'first',
      positionMs: BigInt.zero,
      durationMs: BigInt.from(10000),
    );
    await tester.pump();
    expect(find.byTooltip('Пауза'), findsOneWidget);
    await tester.tap(find.byTooltip('Пауза'));
    await tester.pump();
    expect(backend.transports, [const api.Transport.pause()]);
    backend.playback.value = const api.Playback.idle();
    await tester.pump();
    expect(find.byTooltip('Пауза'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'playhead ticks rebuild progress without rebuilding mini player identity',
    (tester) async {
      backend.playback.value = playing('first');
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PlayerBar(
              backend: backend,
              mobile: true,
              openPlayer: () {},
              openQueue: () {},
              openLyrics: () {},
            ),
          ),
        ),
      );
      final identity = find.text('Загрузка композиции…');
      final initialTitle = tester.widget<Text>(identity);
      final pause = find.byWidgetPredicate(
        (widget) => widget is IconButton && widget.tooltip == 'Пауза',
      );
      final initialButton = tester.widget<IconButton>(pause);
      for (var i = 2; i < 9; i++) {
        backend.playback.value = api.Playback.playing(
          trackId: 'first',
          positionMs: BigInt.from(i * 1000),
          durationMs: BigInt.from(10000),
        );
        await tester.pump();
        expect(tester.widget<Text>(identity), same(initialTitle));
        expect(tester.widget<IconButton>(pause), same(initialButton));
        expect(
          tester
              .widget<LinearProgressIndicator>(
                find.byType(LinearProgressIndicator),
              )
              .value,
          closeTo(i / 10, 0.0001),
        );
      }
      backend.playback.value = api.Playback.paused(
        trackId: 'first',
        positionMs: BigInt.from(8000),
        durationMs: BigInt.from(10000),
      );
      await tester.pump();
      expect(find.byTooltip('Воспроизвести'), findsOneWidget);
      expect(tester.widget<Text>(identity), same(initialTitle));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final size in [const Size(320, 600), const Size(800, 360)]) {
    testWidgets('full player remains usable at $size with large text', (
      tester,
    ) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final navigation = MusicNavigation();
      addTearDown(navigation.dispose);
      backend.playback.value = playing('first');
      backend.currentTrack.value = content.TrackDetail(
        id: 'first',
        revision: '1',
        sources: const [],
        metadata: content.Metadata(
          title: 'A long composition title for a narrow music player',
          artist: 'An artist with a long name',
          album: '',
          albumArtist: '',
          durationMs: BigInt.from(10000),
          year: 0,
          genre: '',
          trackNumber: 0,
      trackTotal: 0,
          discNumber: 0,
          bitrate: 0,
          codec: '',
          composer: '',
          comment: '',
          copyright: '',
      publisher: '',
      language: '',
        ),
      );
      int opened = 0;
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(1.6)),
            child: child!,
          ),
          home: FullscreenPlayer(
            backend: backend,
            navigation: navigation,
            openQueue: () => opened++,
            openLyrics: () {},
          ),
        ),
      );
      // A playing progress widget intentionally schedules vsync frames and
      // must never be pumped until it stops to inspect its starting state.
      await tester.pump();
      expect(find.text('-0:09'), findsOneWidget);
      expect(find.byTooltip('Добавить в любимые'), findsOneWidget);
      // At compact widths the queue is an accessible icon-only button.
      final queue = find
          .descendant(
            of: find.byType(AdaptiveActionBar),
            matching: find.byType(ObsidianButton),
          )
          .first;
      await tester.ensureVisible(queue);
      await tester.pump();
      await tester.tap(queue);
      expect(opened, 1);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('seek is discarded after track changes during drag', (
    tester,
  ) async {
    backend.playback.value = playing('first');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: PlaybackProgress(backend: backend)),
      ),
    );
    final slider = find.byType(Slider);
    final gesture = await tester.startGesture(tester.getCenter(slider));
    await gesture.moveBy(const Offset(50, 0));
    await tester.pump();
    backend.playback.value = playing('second');
    await tester.pump();
    await gesture.up();
    await tester.pump();
    expect(backend.transports, isEmpty);
    expect(tester.widget<Slider>(slider).value, 1000);
    await tester.tap(slider);
    await tester.pump();
    expect(backend.transports, hasLength(1));
    expect(backend.transports.single, isA<api.Transport_Seek>());
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('background busy state cannot disable seek or pause', (
    tester,
  ) async {
    backend.playback.value = playing('first');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              PlaybackProgress(backend: backend),
              PlayerBar(
                backend: backend,
                mobile: true,
                openPlayer: () {},
                openQueue: () {},
                openLyrics: () {},
              ),
            ],
          ),
        ),
      ),
    );
    final slider = find.byType(Slider);
    final pause = find.byWidgetPredicate(
      (widget) => widget is IconButton && widget.tooltip == 'Пауза',
    );
    expect(tester.widget<IconButton>(pause).onPressed, isNotNull);
    final gesture = await tester.startGesture(tester.getCenter(slider));
    await gesture.moveBy(const Offset(50, 0));
    await tester.pump();
    backend.busy = true;
    backend.clearError();
    await tester.pump();
    expect(tester.widget<Slider>(slider).onChanged, isNotNull);
    expect(tester.widget<IconButton>(pause).onPressed, isNotNull);
    backend.busy = false;
    backend.clearError();
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(backend.transports, hasLength(1));
    expect(backend.transports.single, isA<api.Transport_Seek>());
    await tester.tap(pause);
    await tester.pumpAndSettle();
    expect(backend.transports.last, const api.Transport.pause());
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final (from, to) in [(0, 2), (2, 0)]) {
    testWidgets('desktop drag sends queue move $from to $to', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: QueueView(backend: backend)),
        ),
      );
      await tester.pumpAndSettle();
      final handles = find.byType(ReorderableDragStartListener);
      final destination = to > from
          ? Offset(
              tester.getCenter(handles.at(to)).dx,
              tester.getBottomLeft(find.byType(ReorderableListView)).dy - 24,
            )
          : tester.getCenter(handles.at(to)) - const Offset(0, 20);
      final origin = tester.getCenter(handles.at(from));
      final gesture = await tester.startGesture(origin);
      await gesture.moveBy(Offset(0, to > from ? 24 : -24));
      await tester.pump();
      // Drag continuously across each virtualized row so ReorderableListView
      // has a frame to update the insertion target at intermediate slots.
      for (var step = 1; step <= 12; step++) {
        await gesture.moveTo(Offset.lerp(origin, destination, step / 12)!);
        await tester.pump(const Duration(milliseconds: 40));
      }
      await tester.pump(const Duration(milliseconds: 120));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(native.moves, [api.QueueEdit.move(from: from, to: to)]);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets(
    'profile radio group supports keyboard selection and busy guard',
    (tester) async {
      backend.profiles = const [
        api.Profile(id: 'profile', label: 'First profile'),
        api.Profile(id: 'second', label: 'Second profile'),
      ];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SettingsView(
              backend: backend,
              themeMode: ThemeMode.system,
              onThemeChanged: (_) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      // The directory and search now participate in keyboard traversal.
      // Tab into the selected profile instead of assuming the first tab stop.
      bool profileFocused() =>
          FocusManager.instance.primaryFocus?.context
              ?.findAncestorWidgetOfExactType<RadioListTile<String>>() !=
          null;
      for (var i = 0; i < 25 && !profileFocused(); i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
      }
      expect(profileFocused(), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(backend.selectedProfiles, ['second']);
      backend.busy = true;
      backend.clearError(); // Notify the screen of the in-flight command.
      await tester.pumpAndSettle();
      await tester.tap(find.text('First profile'));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      expect(backend.selectedProfiles, ['second']);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
