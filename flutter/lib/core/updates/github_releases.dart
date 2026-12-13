import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Stable versions are published as GitHub Releases with locally verified assets.
/// Only official release URLs from the Kiyora repository can be opened.
const kiyoraReleasesUrl = 'https://github.com/Arkfarin/kiyora/releases';
const _latestApiUrl =
    'https://api.github.com/repos/Arkfarin/kiyora/releases/latest';

class AppVersion implements Comparable<AppVersion> {
  const AppVersion(this.major, this.minor, this.patch);
  final int major;
  final int minor;
  final int patch;

  static final _pattern = RegExp(r'^v?(\d+)\.(\d+)\.(\d+)(?:\+\d+)?$');

  static AppVersion? parse(String value) {
    final match = _pattern.firstMatch(value.trim());
    if (match == null) return null;
    return AppVersion(
      int.parse(match[1]!),
      int.parse(match[2]!),
      int.parse(match[3]!),
    );
  }

  @override
  int compareTo(AppVersion other) {
    final majorResult = major.compareTo(other.major);
    if (majorResult != 0) return majorResult;
    final minorResult = minor.compareTo(other.minor);
    if (minorResult != 0) return minorResult;
    return patch.compareTo(other.patch);
  }

  @override
  String toString() => '$major.$minor.$patch';
}

enum UpdatePlatform { androidArm64, linuxX64 }

class ReleaseInfo {
  const ReleaseInfo({required this.version, required this.page, this.download});
  final AppVersion version;
  final Uri page;
  final Uri? download;

  Uri get preferredUrl => download ?? page;

  static ReleaseInfo? parse(
    Map<String, dynamic> json,
    UpdatePlatform platform,
  ) {
    // Refuse prereleases and drafts even if the API or a proxy returns one.
    if (json['draft'] == true || json['prerelease'] == true) return null;
    final tag = json['tag_name'];
    if (tag is! String) return null;
    final version = AppVersion.parse(tag);
    if (version == null || tag != 'v$version') return null;

    final page = Uri.tryParse(
      json['html_url'] is String ? json['html_url'] as String : '',
    );
    if (page == null ||
        !isKiyoraReleaseUrl(page) ||
        page.path != '/Arkfarin/kiyora/releases/tag/$tag') {
      return null;
    }

    final expectedName = switch (platform) {
      UpdatePlatform.androidArm64 => 'kiyora-$tag-android-arm64.apk',
      UpdatePlatform.linuxX64 => 'kiyora-$tag-linux-x64.AppImage',
    };
    Uri? download;
    final assets = json['assets'];
    if (assets is List) {
      for (final asset in assets) {
        if (asset is! Map || asset['name'] != expectedName) continue;
        final url = asset['browser_download_url'];
        if (url is! String) continue;
        final parsed = Uri.tryParse(url);
        if (parsed != null &&
            isKiyoraReleaseUrl(parsed) &&
            parsed.path ==
                '/Arkfarin/kiyora/releases/download/$tag/$expectedName') {
          download = parsed;
          break;
        }
      }
    }

    return ReleaseInfo(version: version, page: page, download: download);
  }
}

bool isKiyoraReleaseUrl(Uri uri) =>
    uri.scheme == 'https' &&
    uri.host.toLowerCase() == 'github.com' &&
    uri.userInfo.isEmpty &&
    !uri.hasPort &&
    uri.query.isEmpty &&
    uri.fragment.isEmpty &&
    (uri.path == '/Arkfarin/kiyora/releases' ||
        uri.path.startsWith('/Arkfarin/kiyora/releases/'));

class UpdateLookupException implements Exception {
  const UpdateLookupException(this.message);
  final String message;
}

/// 404 means the maintainer has not published a stable release yet.
Future<ReleaseInfo?> checkLatestKiyoraRelease(UpdatePlatform platform) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 7);
  try {
    final request = await client
        .getUrl(Uri.parse(_latestApiUrl))
        .timeout(const Duration(seconds: 8));
    request.headers.set(
      HttpHeaders.acceptHeader,
      'application/vnd.github+json',
    );
    request.headers.set(HttpHeaders.userAgentHeader, 'Kiyora-Update-Check');
    final response = await request.close().timeout(const Duration(seconds: 8));

    if (response.statusCode == HttpStatus.notFound) return null;
    if (response.statusCode == HttpStatus.forbidden ||
        response.statusCode == HttpStatus.tooManyRequests) {
      throw const UpdateLookupException(
        'GitHub временно ограничил запросы. Попробуйте позже.',
      );
    }
    if (response.statusCode != HttpStatus.ok) {
      throw const UpdateLookupException(
        'Не удалось получить список релизов GitHub.',
      );
    }

    final buffer = BytesBuilder(copy: false);
    await for (final chunk in response.timeout(const Duration(seconds: 8))) {
      if (buffer.length + chunk.length > 256 * 1024) {
        throw const UpdateLookupException(
          'Некорректный ответ GitHub Releases.',
        );
      }
      buffer.add(chunk);
    }
    final json = jsonDecode(utf8.decode(buffer.takeBytes()));
    if (json is! Map<String, dynamic>) {
      throw const UpdateLookupException('Некорректный ответ GitHub Releases.');
    }
    final release = ReleaseInfo.parse(json, platform);
    if (release == null) {
      throw const UpdateLookupException(
        'GitHub вернул неподдерживаемые данные релиза.',
      );
    }
    return release;
  } on UpdateLookupException {
    rethrow;
  } on SocketException {
    throw const UpdateLookupException(
      'Нет подключения к GitHub. Проверьте интернет.',
    );
  } on Exception {
    throw const UpdateLookupException(
      'Не удалось проверить обновления. Попробуйте позже.',
    );
  } finally {
    client.close(force: true);
  }
}
