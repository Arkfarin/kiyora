import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../core/updates/github_releases.dart';
import '../../core/theme/kiyora_theme.dart';

typedef VersionLoader = Future<(String, String)> Function();
typedef ReleaseLoader = Future<ReleaseInfo?> Function(UpdatePlatform platform);
typedef UrlOpener = Future<bool> Function(Uri url);

Future<(String, String)> _systemAppVersion() async {
  final info = await PackageInfo.fromPlatform();
  return (info.version, info.buildNumber);
}

Future<bool> _openReleaseUrl(Uri url) async {
  if (!isKiyoraReleaseUrl(url)) return false;
  try {
    if (Platform.isAndroid) {
      await const MethodChannel('io.github.arkfarin.kiyora/host')
          .invokeMethod<void>('openExternalUrl', url.toString());
      return true;
    }
    if (Platform.isLinux) {
      final result = await Process.run('xdg-open', [url.toString()]);
      return result.exitCode == 0;
    }
  } catch (_) {
    // The URL can still be copied for opening in a browser manually.
  }
  return false;
}

class ReleaseUpdates extends StatefulWidget {
  const ReleaseUpdates({
    super.key,
    this.loadVersion = _systemAppVersion,
    this.loadRelease = checkLatestKiyoraRelease,
    this.openUrl = _openReleaseUrl,
    this.platform,
    this.autoCheck = true,
  });

  final VersionLoader loadVersion;
  final ReleaseLoader loadRelease;
  final UrlOpener openUrl;
  final UpdatePlatform? platform;
  final bool autoCheck;

  @override
  State<ReleaseUpdates> createState() => _ReleaseUpdatesState();
}

class _ReleaseUpdatesState extends State<ReleaseUpdates> {
  (String, String)? _installed;
  ReleaseInfo? _latest;
  String? _message;
  bool _checking = false;
  bool _checked = false;

  UpdatePlatform get _platform =>
      widget.platform ??
      (Platform.isAndroid
          ? UpdatePlatform.androidArm64
          : UpdatePlatform.linuxX64);

  @override
  void initState() {
    super.initState();
    unawaited(_initialize());
  }

  Future<void> _initialize() async {
    try {
      final version = await widget.loadVersion();
      if (!mounted) return;
      setState(() => _installed = version);
      if (widget.autoCheck) await _check();
    } catch (_) {
      if (mounted) {
        setState(
          () => _message = 'Не удалось определить установленную версию.',
        );
      }
    }
  }

  Future<void> _check() async {
    if (_checking || _installed == null) return;
    final current = AppVersion.parse(_installed!.$1);
    if (current == null) {
      setState(() => _message = 'Неподдерживаемый формат версии приложения.');
      return;
    }

    setState(() {
      _checking = true;
      _message = null;
    });
    try {
      final release = await widget.loadRelease(_platform);
      if (!mounted) return;
      setState(() {
        _latest = release;
        _checked = true;
        _message = release == null
            ? 'Стабильных релизов пока нет.'
            : release.version.compareTo(current) > 0
            ? 'Доступна новая версия: ${release.version}'
            : 'Установлена актуальная версия.';
      });
    } on UpdateLookupException catch (error) {
      if (mounted) setState(() => _message = error.message);
    } catch (_) {
      if (mounted) {
        setState(() => _message = 'Не удалось проверить обновления.');
      }
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<void> _open(Uri url) async {
    if (await widget.openUrl(url) || !mounted) return;
    await Clipboard.setData(ClipboardData(text: url.toString()));
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Ссылка скопирована: откройте её в браузере'),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = KiyoraColors.of(context);
    final textTheme = Theme.of(context).textTheme;
    final current = AppVersion.parse(_installed?.$1 ?? '');
    final updateAvailable =
        _checked &&
        current != null &&
        _latest != null &&
        _latest!.version.compareTo(current) > 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListTile(
          contentPadding: const EdgeInsets.symmetric(
            horizontal: KiyoraMetrics.space8,
          ),
          leading: const Icon(
            Icons.info_outline,
            size: KiyoraMetrics.iconNormal,
          ),
          title: const Text('Версия Kiyora'),
          subtitle: Text(
            _installed == null
                ? 'Определение версии…'
                : '${_installed!.$1} (${_installed!.$2})',
            style: textTheme.bodySmall,
          ),
          trailing: IconButton(
            tooltip: 'Проверить обновления',
            onPressed: _checking || _installed == null ? null : _check,
            constraints: const BoxConstraints(
              minWidth: KiyoraMetrics.interactiveTarget,
              minHeight: KiyoraMetrics.interactiveTarget,
            ),
            icon: _checking
                ? const SizedBox(
                    width: KiyoraMetrics.iconNormal,
                    height: KiyoraMetrics.iconNormal,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh, size: KiyoraMetrics.iconNormal),
          ),
        ),
        if (_message != null)
          Padding(
            padding: const EdgeInsets.only(bottom: KiyoraMetrics.space8),
            child: Semantics(
              liveRegion: true,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: colors.raised,
                  borderRadius: BorderRadius.circular(
                    KiyoraMetrics.surfaceRadius,
                  ),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(KiyoraMetrics.space12),
                  child: Row(
                    children: [
                      Icon(
                        updateAvailable
                            ? Icons.system_update_alt
                            : Icons.info_outline,
                        size: KiyoraMetrics.iconNormal,
                        color: updateAvailable
                            ? Theme.of(context).colorScheme.primary
                            : colors.secondary,
                      ),
                      const SizedBox(width: KiyoraMetrics.space12),
                      Expanded(
                        child: Text(
                          _message!,
                          key: const ValueKey('release-check-status'),
                          style: textTheme.bodySmall,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        if (updateAvailable)
          ListTile(
            contentPadding: const EdgeInsets.symmetric(
              horizontal: KiyoraMetrics.space8,
            ),
            leading: Icon(
              Icons.system_update_alt,
              size: KiyoraMetrics.iconNormal,
              color: Theme.of(context).colorScheme.primary,
            ),
            title: Text(
              _platform == UpdatePlatform.androidArm64
                  ? 'Скачать APK ${_latest!.version}'
                  : 'Скачать Linux ${_latest!.version}',
            ),
            subtitle: Text(
              _latest!.download == null
                  ? 'Файл для этой платформы не найден. Открыть страницу релиза.'
                  : 'Откроется браузер. Установка выполняется вручную.',
            ),
            trailing: const Icon(Icons.open_in_new),
            onTap: () => _open(_latest!.preferredUrl),
          ),
        ListTile(
          contentPadding: const EdgeInsets.symmetric(
            horizontal: KiyoraMetrics.space8,
          ),
          leading: const Icon(
            Icons.new_releases_outlined,
            size: KiyoraMetrics.iconNormal,
          ),
          title: const Text('Все релизы GitHub'),
          trailing: const Icon(Icons.open_in_new),
          onTap: () => _open(Uri.parse(kiyoraReleasesUrl)),
        ),
      ],
    );
  }
}
