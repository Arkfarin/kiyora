import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/updates/github_releases.dart';
import 'package:kiyora/features/settings/release_updates.dart';

void main() {
  Future<void> mount(
    WidgetTester tester, {
    required Future<ReleaseInfo?> Function(UpdatePlatform) loadRelease,
    String installedVersion = '0.1.0',
    Future<bool> Function(Uri)? openUrl,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListView(
            children: [
              ReleaseUpdates(
                platform: UpdatePlatform.androidArm64,
                loadVersion: () async => (installedVersion, '1'),
                loadRelease: loadRelease,
                openUrl: openUrl ?? (_) async => true,
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  ReleaseInfo release() => ReleaseInfo(
    version: AppVersion.parse('0.2.0')!,
    page: Uri.parse('https://github.com/Arkfarin/kiyora/releases/tag/v0.2.0'),
    download: Uri.parse(
      'https://github.com/Arkfarin/kiyora/releases/download/v0.2.0/kiyora-v0.2.0-android-arm64.apk',
    ),
  );

  testWidgets('shows package version, detects update and opens Android APK', (
    tester,
  ) async {
    final opened = <Uri>[];
    await mount(
      tester,
      loadRelease: (_) async => release(),
      openUrl: (uri) async {
        opened.add(uri);
        return true;
      },
    );
    expect(find.text('0.1.0 (1)'), findsOneWidget);
    expect(find.text('Доступна новая версия: 0.2.0'), findsOneWidget);
    await tester.tap(find.text('Скачать APK 0.2.0'));
    expect(opened.single.path, endsWith('.apk'));
  });

  testWidgets('current version does not display download action', (
    tester,
  ) async {
    await mount(
      tester,
      installedVersion: '0.2.0',
      loadRelease: (_) async => release(),
    );
    expect(find.text('Установлена актуальная версия.'), findsOneWidget);
    expect(find.textContaining('Скачать APK'), findsNothing);
  });

  testWidgets('no published release handled without crashes', (tester) async {
    await mount(tester, loadRelease: (_) async => null);
    expect(find.text('Стабильных релизов пока нет.'), findsOneWidget);
    expect(find.textContaining('Скачать APK'), findsNothing);
  });

  testWidgets('failed network checks expose friendly errors', (tester) async {
    await mount(
      tester,
      loadRelease: (_) async {
        throw const UpdateLookupException(
          'Нет подключения к GitHub. Проверьте интернет.',
        );
      },
    );
    expect(
      find.text('Нет подключения к GitHub. Проверьте интернет.'),
      findsOneWidget,
    );
    expect(find.byTooltip('Проверить обновления'), findsOneWidget);
  });
}
