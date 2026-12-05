import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora/core/updates/github_releases.dart';

Map<String, dynamic> payload({
  String tag = 'v0.2.0',
  bool draft = false,
  bool prerelease = false,
  String? url,
  String? assetUrl,
}) => {
  'tag_name': tag,
  'draft': draft,
  'prerelease': prerelease,
  'html_url': url ?? 'https://github.com/Arkfarin/kiyora/releases/tag/$tag',
  'assets': [
    {
      'name': 'kiyora-$tag-android-arm64.apk',
      'browser_download_url':
          assetUrl ??
          'https://github.com/Arkfarin/kiyora/releases/download/$tag/kiyora-$tag-android-arm64.apk',
    },
    {
      'name': 'kiyora-$tag-linux-x64.tar.gz',
      'browser_download_url':
          'https://github.com/Arkfarin/kiyora/releases/download/$tag/kiyora-$tag-linux-x64.tar.gz',
    },
  ],
};

void main() {
  test(
    'version comparison uses semantic integers and ignores build number',
    () {
      expect(AppVersion.parse('0.2.0+2').toString(), '0.2.0');
      expect(AppVersion.parse('v0.2.0'), isNotNull);
      expect(AppVersion.parse('v0.2.0-rc.1'), isNull);
      expect(AppVersion.parse('0.2'), isNull);
      expect(
        AppVersion.parse('0.10.0')!.compareTo(AppVersion.parse('0.9.99')!),
        greaterThan(0),
      );
      expect(
        AppVersion.parse('0.2.0')!.compareTo(AppVersion.parse('0.2.0')!),
        0,
      );
    },
  );

  test('release resolves appropriate verified asset for each target', () {
    final android = ReleaseInfo.parse(payload(), UpdatePlatform.androidArm64)!;
    expect(android.version.toString(), '0.2.0');
    expect(android.download!.path, endsWith('kiyora-v0.2.0-android-arm64.apk'));

    final linux = ReleaseInfo.parse(payload(), UpdatePlatform.linuxX64)!;
    expect(linux.download!.path, endsWith('kiyora-v0.2.0-linux-x64.tar.gz'));
  });

  test('missing expected asset opens release page instead', () {
    final release = ReleaseInfo.parse({
      ...payload(),
      'assets': <Object>[],
    }, UpdatePlatform.androidArm64)!;
    expect(release.download, isNull);
    expect(release.preferredUrl, release.page);
  });

  test(
    'rejects modified hosts, redirects, drafts and pre-release versions',
    () {
      expect(
        ReleaseInfo.parse(payload(draft: true), UpdatePlatform.linuxX64),
        isNull,
      );
      expect(
        ReleaseInfo.parse(payload(prerelease: true), UpdatePlatform.linuxX64),
        isNull,
      );
      expect(
        ReleaseInfo.parse(payload(tag: 'v0.2.0-rc.1'), UpdatePlatform.linuxX64),
        isNull,
      );
      expect(
        ReleaseInfo.parse(
          payload(
            url: 'https://github.com.evil.example/Arkfarin/kiyora/releases/tag/v0.2.0',
          ),
          UpdatePlatform.linuxX64,
        ),
        isNull,
      );
      expect(
        ReleaseInfo.parse(
          payload(assetUrl: 'https://malicious.example/kiyora.apk'),
          UpdatePlatform.androidArm64,
        )!.download,
        isNull,
      );
      expect(
        isKiyoraReleaseUrl(
          Uri.parse('https://github.com@evil.example/Arkfarin/kiyora/releases'),
        ),
        false,
      );
      expect(
        isKiyoraReleaseUrl(
          Uri.parse('http://github.com/Arkfarin/kiyora/releases'),
        ),
        false,
      );
      expect(
        isKiyoraReleaseUrl(
          Uri.parse('https://github.com/Arkfarin/kiyora/releases'),
        ),
        true,
      );
    },
  );
}
