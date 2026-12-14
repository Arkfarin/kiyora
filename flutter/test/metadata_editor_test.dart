import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/api/auth.dart' as auth;
import 'package:kiyora/core/bridge/generated/api/content.dart' as content;
import 'package:kiyora/core/bridge/generated/api/edits.dart' as edits;
import 'package:kiyora/core/bridge/generated/api/vault.dart' as vault;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/routing/navigation.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/features/library/track_actions.dart';

import 'backend_controller_test.dart' show TestApi;

class _MetadataApi extends TestApi {
  int attempts = 0;
  bool queueLocally = false;
  final revisions = <String>[];
  final submitted = <edits.MetadataEdit>[];

  @override
  Future<String> crateApiNewOperationId() async => 'op-${++attempts}';

  @override
  Future<edits.Command> crateApiEditsEditMetadata({
    required String sessionId,
    required String operationId,
    required String trackId,
    required edits.MetadataEdit edit,
    required auth.Operation operation,
  }) async {
    revisions.add(edit.expectedRevision!);
    submitted.add(edit);
    return edits.Command(
      operationId: operationId,
      entityId: trackId,
      state: queueLocally
          ? edits.CommandState.created
          : revisions.length == 1
          ? edits.CommandState.rejected
          : edits.CommandState.applied,
    );
  }

  @override
  Future<content.TrackDetail?> crateApiContentTrack({
    required String sessionId,
    required String trackId,
  }) async => content.TrackDetail(
    id: trackId,
    revision: 'rev-2',
    metadata: content.Metadata(
      title: 'Remote title',
      artist: 'Remote artist',
      album: 'Remote album',
      albumArtist: '',
      durationMs: BigInt.zero,
      year: 0,
      genre: '',
      trackNumber: 0,
      trackTotal: 0,
      discNumber: 0,
      bitrate: 0,
      codec: 'flac',
      composer: '',
      comment: '',
      copyright: '',
      publisher: '',
      language: '',
    ),
    sources: [],
  );
}

void main() {
  Finder input(String label) => find.byWidgetPredicate(
    (widget) => widget is TextField && widget.decoration?.labelText == label,
  );

  testWidgets(
    'shared metadata form validates numbers and sends only changed fields',
    (tester) async {
      final native = _MetadataApi();
      RustLib.initMock(api: native);
      const session = api.Session(
        profileId: 'profile',
        sessionId: 'metadata-session',
        vaultId: 'vault',
      );
      final backend = BackendController()
        ..session = session
        ..runtime = const vault.Status(
          session: session,
          mode: vault.Mode.onlineReady,
        );
      final navigation = MusicNavigation();
      addTearDown(() async {
        await backend.close();
        navigation.dispose();
        RustLib.dispose();
      });
      const root = 'metadata-track';
      final track = api.Track(
        id: root,
        revision: 'original-rev',
        title: 'Original title',
        artist: 'Original artist',
        album: 'Original album',
        durationMs: BigInt.zero,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showTrackActions(
                  context,
                  backend,
                  navigation,
                  track,
                  anchor: const Offset(100, 100),
                ),
                child: const Text('Actions'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Actions'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Редактировать данные'));
      await tester.pumpAndSettle();

      await tester.ensureVisible(input('Год'));
      await tester.enterText(input('Год'), 'not a year');
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      expect(native.submitted, isEmpty);
      expect(find.textContaining('Исправьте ошибки в полях'), findsOneWidget);

      for (final (label, value) in [
        ('Год', '2023'),
        ('Жанр', 'Synthwave'),
        ('Исполнитель альбома', 'Various Artists'),
        ('Всего треков в альбоме', '12'),
        ('Номер диска', '2'),
        ('Композитор', 'Айым'),
        ('Издатель', 'Independent'),
        ('Язык', 'ky'),
      ]) {
        await tester.ensureVisible(input(label));
        await tester.enterText(input(label), value);
        await tester.pump();
      }
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      expect(native.submitted, hasLength(1));
      final sent = native.submitted.single;
      expect(sent.expectedRevision, 'original-rev');
      expect(sent.title, isNull);
      expect(sent.artist, isNull);
      expect(sent.album, isNull);
      expect(sent.year, 2023);
      expect(sent.genre, 'Synthwave');
      expect(sent.albumArtist, 'Various Artists');
      expect(sent.trackTotal, 12);
      expect(sent.discNumber, 2);
      expect(sent.composer, 'Айым');
      expect(sent.publisher, 'Independent');
      expect(sent.language, 'ky');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('unsaved metadata requires explicit confirmation to close', (
    tester,
  ) async {
    final native = _MetadataApi();
    RustLib.initMock(api: native);
    const session = api.Session(
      profileId: 'profile',
      sessionId: 'metadata-session',
      vaultId: 'vault',
    );
    final backend = BackendController()
      ..session = session
      ..runtime = const vault.Status(
        session: session,
        mode: vault.Mode.onlineReady,
      );
    final navigation = MusicNavigation();
    addTearDown(() async {
      await backend.close();
      navigation.dispose();
      RustLib.dispose();
    });
    final track = api.Track(
      id: 'track-id',
      revision: 'rev-1',
      title: 'Original',
      artist: 'Artist',
      album: 'Album',
      durationMs: BigInt.zero,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showTrackActions(
                context,
                backend,
                navigation,
                track,
                anchor: const Offset(100, 100),
              ),
              child: const Text('Actions'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Редактировать данные'));
    await tester.pumpAndSettle();
    await tester.enterText(input('Название'), 'Draft edited title');
    await tester.tap(find.text('Закрыть'));
    await tester.pumpAndSettle();
    expect(find.text('Отменить изменения?'), findsOneWidget);
    await tester.tap(find.text('Продолжить редактирование'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(input('Название')).controller?.text,
      'Draft edited title',
    );
    await tester.tap(find.text('Закрыть'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Отменить изменения').last);
    await tester.pumpAndSettle();
    expect(find.text('Данные композиции'), findsNothing);
    expect(native.submitted, isEmpty);
  });
  testWidgets('rejected edit can reload current revision and be saved again', (
    tester,
  ) async {
    final native = _MetadataApi();
    RustLib.initMock(api: native);
    const session = api.Session(
      profileId: 'profile',
      sessionId: 'session',
      vaultId: 'vault',
    );
    final backend = BackendController()
      ..session = session
      ..runtime = const vault.Status(
        session: session,
        mode: vault.Mode.onlineReady,
      );
    final navigation = MusicNavigation();
    addTearDown(() async {
      await backend.close();
      navigation.dispose();
      RustLib.dispose();
    });
    final track = api.Track(
      id: 'track-id',
      revision: 'rev-1',
      title: 'Original',
      artist: 'Original artist',
      album: 'Original album',
      durationMs: BigInt.zero,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showTrackActions(
                context,
                backend,
                navigation,
                track,
                anchor: const Offset(100, 100),
              ),
              child: const Text('Actions'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Редактировать данные'));
    await tester.pumpAndSettle();

    final title = find.byType(TextField).first;
    await tester.enterText(title, 'Edited title');
    await tester.tap(find.text('Сохранить'));
    await tester.pumpAndSettle();
    expect(find.text('Загрузить актуальные данные'), findsOneWidget);
    expect(tester.widget<TextField>(title).enabled, isFalse);
    expect(native.revisions, ['rev-1']);

    await tester.tap(find.text('Загрузить актуальные данные'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(title).controller?.text, 'Remote title');
    expect(tester.widget<TextField>(title).enabled, isTrue);
    await tester.enterText(title, 'Edited again');
    await tester.tap(find.text('Сохранить'));
    await tester.pumpAndSettle();
    expect(native.revisions, ['rev-1', 'rev-2']);
    expect(find.text('Изменения сохранены'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('offline metadata edit commits locally without ONLINE_READY', (
    tester,
  ) async {
    final native = _MetadataApi()..queueLocally = true;
    RustLib.initMock(api: native);
    const session = api.Session(
      profileId: 'profile',
      sessionId: 'offline-session',
      vaultId: 'vault',
    );
    final backend = BackendController()
      ..session = session
      ..runtime = const vault.Status(
        session: session,
        mode: vault.Mode.reconnecting,
      );
    final navigation = MusicNavigation();
    addTearDown(() async {
      await backend.close();
      navigation.dispose();
      RustLib.dispose();
    });
    final track = api.Track(
      id: 'track-id',
      revision: '12',
      title: 'Original',
      artist: 'Original artist',
      album: 'Original album',
      durationMs: BigInt.zero,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showTrackActions(
                context,
                backend,
                navigation,
                track,
                anchor: const Offset(100, 100),
              ),
              child: const Text('Actions'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Actions'));
    await tester.pumpAndSettle();
    final edit = find.text('Редактировать данные');
    expect(
      tester
          .widget<PopupMenuItem<String>>(
            find.ancestor(
              of: edit,
              matching: find.byType(PopupMenuItem<String>),
            ),
          )
          .enabled,
      isTrue,
    );
    await tester.tap(edit);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'Updated offline');
    await tester.tap(find.text('Сохранить'));
    await tester.pumpAndSettle();
    expect(native.revisions, ['12']);
    expect(native.attempts, 1);
    expect(
      find.text('Изменение сохранено локально. Ожидает синхронизации.'),
      findsOneWidget,
    );
    expect(backend.busy, isFalse);
    expect(tester.takeException(), isNull);
  });
}
