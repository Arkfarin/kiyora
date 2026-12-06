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

class _PlaylistApi extends TestApi {
  String title = 'Old title';
  bool deleted = false;
  int serial = 0;
  final editsSent = <edits.LibraryEdit>[];

  @override
  Future<List<content.Playlist>> crateApiContentPlaylists({
    required String sessionId,
    String? query,
    required int offset,
    required int limit,
  }) async => deleted || offset > 0
      ? []
      : [content.Playlist(id: 'list', title: title, revision: 'rev-1')];

  @override
  Future<String> crateApiNewOperationId() async => 'op-${++serial}';

  @override
  Future<edits.Command> crateApiEditsEdit({
    required String sessionId,
    required String operationId,
    required String entityId,
    required edits.LibraryEdit edit,
    required auth.Operation operation,
  }) async {
    expect(sessionId, 'session');
    expect(entityId, 'list');
    editsSent.add(edit);
    switch (edit) {
      case edits.LibraryEdit_RenamePlaylist(:final title):
        this.title = title;
      case edits.LibraryEdit_DeletePlaylist():
        deleted = true;
      default:
        fail('Playlist menu must only edit its playlist');
    }
    return edits.Command(
      operationId: operationId,
      entityId: entityId,
      state: edits.CommandState.applied,
    );
  }
}

void main() {
  const session = api.Session(
    profileId: 'profile',
    sessionId: 'session',
    vaultId: 'vault',
  );

  testWidgets(
    'playlist can be renamed and deleted without deleting its tracks',
    (tester) async {
      final native = _PlaylistApi();
      RustLib.initMock(api: native);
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
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: LibraryView(
              backend: backend,
              navigation: navigation,
              location: const MusicLocation(Destination.library),
              initialFilter: LibraryFilter.playlists,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final menu = find.byKey(const ValueKey('playlist-actions-list'));
      expect(find.text('Old title'), findsOneWidget);
      expect(menu, findsOneWidget);

      await tester.tap(menu);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Переименовать'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, 'New title');
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      expect(native.editsSent, hasLength(1));
      expect(native.editsSent.single, isA<edits.LibraryEdit_RenamePlaylist>());
      expect(find.text('New title'), findsOneWidget);

      await tester.tap(menu);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Удалить плейлист').last);
      await tester.pumpAndSettle();
      expect(find.textContaining('Сами композиции останутся'), findsOneWidget);
      await tester.tap(find.text('Отмена'));
      await tester.pumpAndSettle();
      expect(native.editsSent, hasLength(1));
      expect(find.text('New title'), findsOneWidget);

      await tester.tap(menu);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Удалить плейлист').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Удалить плейлист').last);
      await tester.pumpAndSettle();
      expect(native.editsSent, hasLength(2));
      expect(native.editsSent.last, isA<edits.LibraryEdit_DeletePlaylist>());
      expect(native.deleted, isTrue);
      expect(find.text('New title'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'playlist edit controls are disabled until shared vault is online',
    (tester) async {
      final native = _PlaylistApi();
      RustLib.initMock(api: native);
      final backend = BackendController()
        ..session = session
        ..runtime = const vault.Status(
          session: session,
          mode: vault.Mode.authRequired,
        );
      final navigation = MusicNavigation();
      addTearDown(() async {
        await backend.close();
        navigation.dispose();
        RustLib.dispose();
      });
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: LibraryView(
              backend: backend,
              navigation: navigation,
              location: const MusicLocation(Destination.library),
              initialFilter: LibraryFilter.playlists,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final menu = tester.widget<PopupMenuButton<String>>(
        find.byKey(const ValueKey('playlist-actions-list')),
      );
      expect(menu.enabled, isFalse);
      expect(native.editsSent, isEmpty);
    },
  );
}
