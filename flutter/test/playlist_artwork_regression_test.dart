import 'dart:async';
import 'dart:typed_data';

// The platform interface is a transitive dependency of file_selector.
// ignore: depend_on_referenced_packages
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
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
import 'package:kiyora/features/library/library_view.dart';

import 'backend_controller_test.dart' show TestApi;

class _Picker extends FileSelectorPlatform {
  Future<XFile?> response = Future.value(null);
  int opens = 0;
  @override
  Future<XFile?> openFile({
    List<XTypeGroup>? acceptedTypeGroups,
    String? initialDirectory,
    String? confirmButtonText,
  }) {
    opens++;
    expect(acceptedTypeGroups!.single.extensions, contains('png'));
    return response;
  }
}

typedef _Edit = ({
  String session,
  String operation,
  String title,
  String revision,
  Uint8List? bytes,
  bool clear,
});

class _Native extends TestApi {
  String title = 'Playlist title';
  String revision = '10';
  String? digest = 'existing-cover';
  int artworkReads = 0;
  int serial = 0;
  bool conflict = false, unknown = false;
  final sent = <_Edit>[];
  final statusIds = <String>[];
  Completer<edits.Command>? gate;
  @override
  Future<List<content.Playlist>> crateApiContentPlaylists({
    required String sessionId,
    String? query,
    required int offset,
    required int limit,
  }) async => offset == 0
      ? [
          content.Playlist(
            id: 'list',
            title: title,
            revision: revision,
            artworkDigest: digest,
          ),
        ]
      : [];

  @override
  Future<edits.PlaylistPage?> crateApiEditsPlaylist({
    required String sessionId,
    required String playlistId,
    required String query,
    required int offset,
    required int limit,
  }) async => edits.PlaylistPage(
    id: 'list',
    title: title,
    revision: revision,
    artworkDigest: digest,
    total: BigInt.zero,
    offset: offset,
    items: [],
  );

  @override
  Future<content.Artwork?> crateApiContentPlaylistArtwork({
    required String sessionId,
    required String playlistId,
    required auth.Operation operation,
  }) async {
    artworkReads++;
    return null;
  }

  @override
  Future<String> crateApiNewOperationId() async => 'op-${++serial}';

  @override
  Future<edits.Command> crateApiEditsEditPlaylist({
    required String sessionId,
    required String operationId,
    required String playlistId,
    required String title,
    Uint8List? artwork,
    required bool clearArtwork,
    required String expectedRevision,
    required auth.Operation operation,
  }) async {
    expect(playlistId, 'list');
    sent.add((
      session: sessionId,
      operation: operationId,
      title: title,
      revision: expectedRevision,
      bytes: artwork,
      clear: clearArtwork,
    ));
    if (conflict) {
      conflict = false;
      this.title = 'Renamed remotely';
      revision = '11';
      throw const api.BridgeError(
        code: 'EditNotSent',
        message: 'stale',
        retryable: true,
      );
    }
    if (gate != null) return gate!.future;
    if (!unknown) {
      expect(title, this.title);
      expect(expectedRevision, revision);
      revision = (int.parse(revision) + 1).toString();
      digest = clearArtwork ? null : 'new-cover';
    }
    return edits.Command(
      operationId: operationId,
      entityId: playlistId,
      state: unknown ? edits.CommandState.unknown : edits.CommandState.applied,
    );
  }

  @override
  Future<edits.Command?> crateApiEditsCommandStatus({
    required String sessionId,
    required String operationId,
  }) async {
    statusIds.add(operationId);
    return null;
  }
}

class _Backend extends BackendController {
  void switchSession(api.Session next) {
    session = next;
    runtime = vault.Status(session: next, mode: vault.Mode.onlineReady);
    notifyListeners();
  }
}

const _session = api.Session(
  profileId: 'profile',
  sessionId: 'session',
  vaultId: 'vault',
);
const _other = api.Session(
  profileId: 'other',
  sessionId: 'other-session',
  vaultId: 'other-vault',
);

Future<_Backend> _mount(
  WidgetTester tester,
  _Native native,
  _Picker picker, {
  bool detail = false,
}) async {
  final previousPicker = FileSelectorPlatform.instance;
  FileSelectorPlatform.instance = picker;
  RustLib.initMock(api: native);
  final backend = _Backend()
    ..session = _session
    ..runtime = const vault.Status(
      session: _session,
      mode: vault.Mode.onlineReady,
    );
  final nav = MusicNavigation();
  addTearDown(() async {
    FileSelectorPlatform.instance = previousPicker;
    await backend.close();
    nav.dispose();
    RustLib.dispose();
  });
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: LibraryView(
          backend: backend,
          navigation: nav,
          location: detail
              ? const MusicLocation(
                  Destination.playlist,
                  id: 'list',
                  title: 'Stale nav title',
                )
              : const MusicLocation(Destination.library),
          initialFilter: LibraryFilter.playlists,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return backend;
}

Future<void> _menu(WidgetTester tester, String action) async {
  await tester.tap(find.byKey(const ValueKey('playlist-actions-list')));
  await tester.pumpAndSettle();
  await tester.tap(find.text(action));
  await tester.pumpAndSettle();
}

XFile _file(List<int> bytes) =>
    XFile.fromData(Uint8List.fromList(bytes), name: 'cover.png');

void main() {
  testWidgets('detail with no cover skips unnecessary native artwork read', (
    tester,
  ) async {
    final native = _Native()..digest = null;
    await _mount(tester, native, _Picker(), detail: true);
    expect(native.artworkReads, 0);
    await tester.tap(find.byKey(const ValueKey('playlist-actions-list')));
    await tester.pumpAndSettle();
    expect(find.text('Убрать обложку'), findsNothing);
    expect(find.text('Изменить обложку'), findsOneWidget);
  });

  testWidgets('replace and clear preserve title and use current revision', (
    tester,
  ) async {
    final native = _Native();
    final picker = _Picker()..response = Future.value(_file([1, 2, 3]));
    final backend = await _mount(tester, native, picker);
    await _menu(tester, 'Изменить обложку');
    expect(native.sent, isEmpty);
    await tester.tap(find.text('Сохранить'));
    await tester.pumpAndSettle();
    expect(native.sent.single.bytes, [1, 2, 3]);
    expect(native.sent.single.title, 'Playlist title');
    expect(native.sent.single.revision, '10');
    expect(native.sent.single.clear, isFalse);
    expect(backend.libraryRevision.value, 1);
    await _menu(tester, 'Убрать обложку');
    await tester.tap(find.text('Убрать'));
    await tester.pumpAndSettle();
    expect(native.sent.last.clear, isTrue);
    expect(native.sent.last.bytes, isNull);
    expect(native.sent.last.revision, '11');
    expect(native.sent.last.title, 'Playlist title');
    expect(picker.opens, 1);
    expect(backend.libraryRevision.value, 2);
  });

  testWidgets(
    'detail uses indexed revision and conflict requires explicit retry',
    (tester) async {
      final native = _Native()..conflict = true;
      final picker = _Picker()..response = Future.value(_file([4, 5]));
      final backend = await _mount(tester, native, picker, detail: true);
      await _menu(tester, 'Изменить обложку');
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      expect(native.sent.single.title, 'Playlist title');
      expect(backend.commandResults.value, isNull);
      expect(backend.libraryRevision.value, 0);
      await tester.tap(find.text('Обновить данные'));
      await tester.pumpAndSettle();
      expect(native.sent, hasLength(1));
      expect(find.text('Renamed remotely'), findsWidgets);
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      expect(native.sent, hasLength(2));
      expect(native.sent.last.title, 'Renamed remotely');
      expect(native.sent.last.revision, '11');
      expect(native.sent.last.bytes, [4, 5]);
      expect(native.sent.last.operation, isNot(native.sent.first.operation));
    },
  );

  testWidgets('unknown result checks existing operation without resending', (
    tester,
  ) async {
    final native = _Native()..unknown = true;
    final picker = _Picker()..response = Future.value(_file([6]));
    final backend = await _mount(tester, native, picker);
    await _menu(tester, 'Изменить обложку');
    await tester.tap(find.text('Сохранить'));
    await tester.pumpAndSettle();
    expect(backend.libraryRevision.value, 0);
    expect(
      find.text('Результат пока неизвестен. Дождитесь синхронизации.'),
      findsOneWidget,
    );
    await tester.tap(find.text('Проверить результат'));
    await tester.pumpAndSettle();
    expect(native.sent, hasLength(1));
    expect(native.statusIds, [native.sent.single.operation]);
    expect(backend.libraryRevision.value, 0);
  });

  testWidgets('cancelled and oversized files do not submit edits', (
    tester,
  ) async {
    final native = _Native();
    final picker = _Picker();
    await _mount(tester, native, picker);
    await _menu(tester, 'Изменить обложку');
    expect(native.sent, isEmpty);
    picker.response = Future.value(
      XFile.fromData(Uint8List(8 * 1024 * 1024 + 1)),
    );
    await _menu(tester, 'Изменить обложку');
    expect(find.textContaining('до 8 МиБ'), findsOneWidget);
    expect(native.sent, isEmpty);
  });

  testWidgets('profile change during file picker prevents edit', (
    tester,
  ) async {
    final native = _Native();
    final pending = Completer<XFile?>();
    final picker = _Picker()..response = pending.future;
    final backend = await _mount(tester, native, picker);
    await _menu(tester, 'Изменить обложку');
    backend.switchSession(_other);
    pending.complete(_file([1]));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(native.sent, isEmpty);
  });

  testWidgets('cover removal is actionable offline without opening a picker', (
    tester,
  ) async {
    final native = _Native();
    final picker = _Picker();
    final backend = await _mount(tester, native, picker);
    backend.runtime = const vault.Status(
      session: _session,
      mode: vault.Mode.reconnecting,
    );
    backend.notifyListeners();
    await tester.pumpAndSettle();
    await _menu(tester, 'Убрать обложку');
    expect(find.text('Убрать'), findsOneWidget);
    await tester.tap(find.text('Убрать'));
    await tester.pumpAndSettle();
    expect(native.sent, hasLength(1));
    expect(native.sent.single.clear, isTrue);
    expect(native.sent.single.bytes, isNull);
    expect(native.sent.single.revision, '10');
    expect(picker.opens, 0);
    expect(backend.busy, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'invalid revision omits artwork actions but keeps rename/delete',
    (tester) async {
      final native = _Native()..revision = 'invalid';
      await _mount(tester, native, _Picker());
      await tester.tap(find.byKey(const ValueKey('playlist-actions-list')));
      await tester.pumpAndSettle();
      expect(find.text('Изменить обложку'), findsNothing);
      expect(find.text('Убрать обложку'), findsNothing);
      expect(find.text('Переименовать'), findsOneWidget);
      expect(find.text('Удалить плейлист'), findsOneWidget);
    },
  );
}
