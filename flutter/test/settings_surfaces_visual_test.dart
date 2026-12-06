// Widget layout checks for the five settings surfaces at narrow widths and
// enlarged text. Independent QA screenshots live in ignored qa-results.
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/api/offline.dart' as offline;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/notifications/diagnostics.dart';
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/core/theme/kiyora_theme.dart';
import 'package:kiyora/core/updates/github_releases.dart';
import 'package:kiyora/features/settings/diagnostics_view.dart';
import 'package:kiyora/features/settings/downloads_view.dart';
import 'package:kiyora/features/settings/profile_menu.dart';
import 'package:kiyora/features/settings/release_updates.dart';
import 'package:kiyora/features/settings/settings_view.dart';

import 'backend_controller_test.dart' show TestApi;

class _SettingsFixture extends TestApi {
  @override
  Future<offline.DownloadList> crateApiOfflineDownloads({
    required String sessionId,
  }) async => offline.DownloadList(
    rows: [
      offline.DownloadRow(
        title: 'Длинная композиция ночного города',
        artist: 'Север',
        download: offline.Download(
          id: 'pending-1',
          trackId: 'track-1',
          state: offline.Availability.downloading,
          bytesDownloaded: BigInt.from(512_000),
          totalBytes: BigInt.from(1_000_000),
          pinned: true,
        ),
      ),
      offline.DownloadRow(
        title: 'Скачанный трек',
        artist: 'Город',
        download: offline.Download(
          id: 'done-1',
          trackId: 'track-2',
          state: offline.Availability.fullyCached,
          bytesDownloaded: BigInt.from(1_000_000),
          totalBytes: BigInt.from(1_000_000),
          pinned: false,
        ),
      ),
    ],
    omittedHistory: 0,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('OLED settings, diagnostics, updates, downloads and menu adapt', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final apiFixture = _SettingsFixture();
    RustLib.initMock(api: apiFixture);
    const session = api.Session(
      profileId: 'local-profile',
      sessionId: 'local-session',
      vaultId: 'local-vault',
    );
    final backend = BackendController()
      ..session = session
      ..profiles = const [
        api.Profile(id: 'local-profile', label: 'Основной'),
        api.Profile(id: 'other-profile', label: 'Личный'),
      ];
    addTearDown(() async {
      await backend.close();
      RustLib.dispose();
    });
    Future<void> mount(
      Widget child, {
      required Size viewport,
      required Brightness brightness,
      double textScale = 1,
    }) async {
      await tester.pumpWidget(const SizedBox.shrink());
      tester.view.physicalSize = viewport;
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: kiyoraTheme(brightness),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(textScale)),
            child: child!,
          ),
          home: child,
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
    }

    await mount(
      Scaffold(
        body: SettingsView(
          backend: backend,
          themeMode: ThemeMode.dark,
          onThemeChanged: (_) {},
          mobile: true,
        ),
      ),
      viewport: const Size(360, 800),
      brightness: Brightness.dark,
    );
    expect(find.text('Аккаунт'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('Хранилище и загрузки'), 280);
    expect(tester.takeException(), isNull);

    await mount(
      Scaffold(
        body: SettingsView(
          backend: backend,
          themeMode: ThemeMode.light,
          onThemeChanged: (_) {},
        ),
      ),
      viewport: const Size(900, 620),
      brightness: Brightness.light,
    );
    expect(find.text('Настройки'), findsOneWidget);

    await mount(
      Scaffold(
        appBar: AppBar(actions: [ProfileMenuButton(backend: backend)]),
      ),
      viewport: const Size(320, 720),
      brightness: Brightness.dark,
      textScale: 1.6,
    );
    await tester.tap(find.byTooltip('Сменить профиль или выйти'));
    await tester.pumpAndSettle();
    expect(find.text('Личный'), findsOneWidget);
    expect(tester.takeException(), isNull);

    KiyoraDiagnostics.instance.recordCode('network.reconnecting');
    await mount(
      const Scaffold(
        body: SingleChildScrollView(
          padding: EdgeInsets.all(KiyoraMetrics.space16),
          child: DiagnosticsView(),
        ),
      ),
      viewport: const Size(360, 800),
      brightness: Brightness.dark,
    );
    expect(find.text('network.reconnecting'), findsOneWidget);

    await mount(
      Scaffold(
        body: ReleaseUpdates(
          platform: UpdatePlatform.androidArm64,
          loadVersion: () async => ('0.1.0', '1'),
          loadRelease: (_) async => ReleaseInfo(
            version: AppVersion.parse('0.2.0')!,
            page: Uri.parse(
              'https://github.com/Arkfarin/kiyora/releases/tag/v0.2.0',
            ),
            download: Uri.parse(
              'https://github.com/Arkfarin/kiyora/releases/download/v0.2.0/kiyora-v0.2.0-android-arm64.apk',
            ),
          ),
        ),
      ),
      viewport: const Size(360, 800),
      brightness: Brightness.dark,
      textScale: 1.6,
    );
    await tester.pumpAndSettle();
    expect(find.text('Доступна новая версия: 0.2.0'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await mount(
      DownloadsView(backend: backend),
      viewport: const Size(320, 720),
      brightness: Brightness.dark,
      textScale: 1.6,
    );
    await tester.pump();
    expect(find.text('Длинная композиция ночного города'), findsOneWidget);
    expect(find.byTooltip('Приостановить загрузку'), findsOneWidget);
    expect(find.byTooltip('Отменить загрузку'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
