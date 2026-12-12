import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/api/auth.dart' as auth;
import 'package:kiyora/core/bridge/generated/api/content.dart' as content;
import 'package:kiyora/core/bridge/generated/api/offline.dart' as offline;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/features/library/track_offline.dart';

import 'backend_controller_test.dart' show TestApi, TestOperation;

class _QueueApi extends TestApi {
  int ids = 0;
  int starts = 0;
  String? jobId;
  final reads = <String>[];
  final cancels = <String>[];
  var state = offline.Availability.queued;
  bool discoverExisting = false;

  @override
  Future<String> crateApiNewOperationId() async => 'op-${++ids}';

  @override
  Future<auth.Operation> crateApiAuthOperationNew() async => TestOperation();

  @override
  Future<content.TrackDetail?> crateApiContentTrack({
    required String sessionId,
    required String trackId,
  }) async => content.TrackDetail(
    id: trackId,
    revision: '1',
    metadata: content.Metadata(
      title: 'Track',
      artist: 'Artist',
      album: '',
      albumArtist: '',
      durationMs: BigInt.zero,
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
    preferredSourceId: 'preferred',
    sources: const [content.Source(id: 'preferred')],
  );

  offline.Download result(String id, String trackId) => offline.Download(
    id: id,
    trackId: trackId,
    state: id == jobId ? state : offline.Availability.remoteOnly,
    bytesDownloaded: BigInt.zero,
    totalBytes: BigInt.from(2048),
    pinned: true,
  );

  @override
  Future<offline.Download> crateApiOfflineStatus({
    required String sessionId,
    required String downloadId,
    required String trackId,
    required String sourceId,
    required auth.Operation operation,
  }) async {
    reads.add(downloadId);
    return result(discoverExisting ? jobId! : downloadId, trackId);
  }

  @override
  Future<offline.Download> crateApiOfflineDownload({
    required String sessionId,
    required String downloadId,
    required String trackId,
    required String sourceId,
    required bool pinned,
    required auth.Operation operation,
  }) async {
    starts++;
    jobId = downloadId;
    return result(downloadId, trackId);
  }

  @override
  Future<offline.Download> crateApiOfflineCancel({
    required String sessionId,
    required String downloadId,
    required auth.Operation operation,
  }) async {
    cancels.add(downloadId);
    return result(downloadId, 'track');
  }
}

Future<void> mount(WidgetTester tester, _QueueApi native) async {
  RustLib.initMock(api: native);
  final backend = BackendController()..session = TestApi.session;
  addTearDown(() async {
    await backend.close();
    RustLib.dispose();
  });
  final track = api.Track(
    id: 'track',
    revision: '1',
    title: 'Track',
    artist: 'Artist',
    album: '',
    durationMs: BigInt.zero,
  );
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showTrackOffline(context, backend, track),
            child: const Text('Open'),
          ),
        ),
      ),
    ),
  );
}

Future<void> tap(WidgetTester tester, String label) async {
  await tester.tap(find.text(label));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  await tester.pump();
}

void main() {
  testWidgets('queued job survives reopening and polls until downloading', (
    tester,
  ) async {
    final native = _QueueApi();
    await mount(tester, native);
    await tap(tester, 'Open');
    await tap(tester, 'Скачать');
    expect(find.text('В очереди на загрузку'), findsOneWidget);
    expect(find.text('Продолжить загрузку'), findsNothing);
    expect(find.text('Сохранено для офлайн-доступа'), findsNothing);
    final id = native.jobId;
    await tap(tester, 'Закрыть');
    await tap(tester, 'Open');
    expect(native.reads.last, id);
    expect(native.starts, 1);
    expect(find.text('В очереди на загрузку'), findsOneWidget);
    native.state = offline.Availability.downloading;
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    expect(find.text('Загрузка…'), findsOneWidget);
    expect(native.reads.last, id);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'discovered queued job is cancellable and polls for confirmation',
    (tester) async {
      final native = _QueueApi()
        ..jobId = 'automatic'
        ..discoverExisting = true;
      await mount(tester, native);
      await tap(tester, 'Open');
      expect(find.text('В очереди на загрузку'), findsOneWidget);
      await tap(tester, 'Отменить загрузку');
      expect(native.cancels, ['automatic']);
      expect(native.starts, 0);
      expect(find.text('Отмена загрузки…'), findsOneWidget);
      native.state = offline.Availability.cancelled;
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(find.text('Загрузка отменена'), findsOneWidget);
      expect(find.text('Продолжить загрузку'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
