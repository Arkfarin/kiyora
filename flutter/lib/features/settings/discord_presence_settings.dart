import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../../core/bridge/generated/api/discord.dart' as discord;
import '../../core/state/backend_controller.dart';
import '../../core/theme/kiyora_theme.dart';

/// Device-local Linux Rich Presence settings. The Rust worker owns the Discord
/// IPC connection and follows playback even when the Flutter UI is hidden.
class DiscordPresenceSettings extends StatefulWidget {
  const DiscordPresenceSettings({super.key, required this.backend});

  final BackendController backend;

  @override
  State<DiscordPresenceSettings> createState() =>
      _DiscordPresenceSettingsState();
}

class _DiscordPresenceSettingsState extends State<DiscordPresenceSettings> {
  final _id = TextEditingController();
  final _asset = TextEditingController();
  discord.DiscordSettings? _config;
  discord.DiscordStatus? _status;
  Object? _error;
  bool _busy = false;
  bool _loading = false;
  String? _session;
  int _generation = 0;
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    widget.backend.addListener(_sessionChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _sessionChanged();
    });
    if (Platform.isLinux) {
      _poll = Timer.periodic(const Duration(seconds: 4), (_) {
        if (mounted && _config?.enabled == true) unawaited(_refreshStatus());
      });
    }
  }

  @override
  void didUpdateWidget(covariant DiscordPresenceSettings oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.backend != widget.backend) {
      oldWidget.backend.removeListener(_sessionChanged);
      widget.backend.addListener(_sessionChanged);
      _session = null;
      _sessionChanged();
    }
  }

  void _sessionChanged() {
    if (!mounted) return;
    final session = widget.backend.session?.sessionId;
    if (session == _session) return;
    _session = session;
    _generation++;
    setState(() {
      _config = null;
      _status = null;
      _error = null;
      _loading = session != null;
    });
    if (session != null && Platform.isLinux) unawaited(_load(session));
  }

  Future<void> _load(String session) async {
    final generation = _generation;
    try {
      final config = await discord.getDiscordSettings(sessionId: session);
      if (!mounted || generation != _generation || _session != session) return;
      setState(() {
        _config = config;
        _id.text = config.applicationId;
        _asset.text = config.artworkAssetKey ?? '';
        _error = null;
      });
      await _refreshStatus();
    } catch (error) {
      if (mounted && generation == _generation) setState(() => _error = error);
    } finally {
      if (mounted && generation == _generation)
        setState(() => _loading = false);
    }
  }

  Future<void> _refreshStatus() async {
    final session = _session;
    if (session == null || !mounted || _busy) return;
    final generation = _generation;
    try {
      final status = await discord.getDiscordStatus(sessionId: session);
      if (mounted &&
          generation == _generation &&
          _session == session &&
          status != _status) {
        setState(() => _status = status);
      }
    } catch (_) {
      // A disconnected Discord client must not interrupt any UI controls.
    }
  }

  discord.DiscordSettings _copy(
    discord.DiscordSettings source, {
    bool? enabled,
    bool? showAlbum,
    bool? showPaused,
    bool? showProgress,
    bool? showArtwork,
    String? applicationId,
    String? artworkAssetKey,
  }) => discord.DiscordSettings(
    enabled: enabled ?? source.enabled,
    applicationId: applicationId ?? source.applicationId,
    showAlbum: showAlbum ?? source.showAlbum,
    showPaused: showPaused ?? source.showPaused,
    showProgress: showProgress ?? source.showProgress,
    showArtwork: showArtwork ?? source.showArtwork,
    artworkAssetKey: artworkAssetKey ?? source.artworkAssetKey,
  );

  Future<void> _save(discord.DiscordSettings next) async {
    final session = _session;
    if (session == null || _busy || widget.backend.switchingProfile) return;
    final generation = _generation;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await discord.setDiscordSettings(sessionId: session, settings: next);
      if (!mounted || generation != _generation || _session != session) return;
      setState(() => _config = next);
      await _refreshStatus();
    } catch (error) {
      if (mounted && generation == _generation) setState(() => _error = error);
    } finally {
      if (mounted && generation == _generation) setState(() => _busy = false);
    }
  }

  void _saveIdentity() {
    final config = _config;
    if (config == null) return;
    final applicationId = _id.text.trim();
    if (applicationId.isNotEmpty &&
        !RegExp(r'^[0-9]{8,20}$').hasMatch(applicationId)) {
      setState(
        () => _error = StateError(
          'Application ID должен содержать только цифры.',
        ),
      );
      return;
    }
    final asset = _asset.text.trim();
    if (asset.isNotEmpty &&
        !RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(asset)) {
      setState(
        () => _error = StateError('Имя asset содержит недопустимые символы.'),
      );
      return;
    }
    unawaited(
      _save(
        _copy(
          config,
          applicationId: applicationId,
          artworkAssetKey: asset.isEmpty ? null : asset,
        ),
      ),
    );
  }

  @override
  void dispose() {
    _generation++;
    _poll?.cancel();
    widget.backend.removeListener(_sessionChanged);
    _id.dispose();
    _asset.dispose();
    super.dispose();
  }

  static String _connection(String raw) => switch (raw) {
    'connected' => 'Discord подключён',
    'connecting' => 'Подключение к Discord',
    'reconnecting' => 'Переподключаемся',
    'idle' => 'Ожидание Discord',
    'disabled' => 'Интеграция выключена',
    'unsupported' => 'Поддерживается только на Linux',
    _ => 'Состояние неизвестно',
  };

  @override
  Widget build(BuildContext context) {
    if (!Platform.isLinux) return const SizedBox.shrink();
    final config = _config;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Discord Rich Presence',
          style: Theme.of(context).textTheme.titleLarge,
        ),
        const SizedBox(height: KiyoraMetrics.space8),
        Text(
          'KIYORA публикует активность Listening через локальный Discord IPC. '
          'Интеграция остаётся работающей при свёрнутом окне.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        if (_loading) const LinearProgressIndicator(),
        if (_error != null) ...[
          const SizedBox(height: KiyoraMetrics.space12),
          Text(
            'Не удалось сохранить настройки Discord. Проверьте Application ID и доступ к настройкам.',
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        ],
        if (config == null) ...[
          if (!_loading)
            TextButton.icon(
              onPressed: _session == null ? null : () => _load(_session!),
              icon: const Icon(Icons.refresh),
              label: const Text('Повторить'),
            ),
        ] else ...[
          SwitchListTile.adaptive(
            title: const Text('Discord Rich Presence'),
            value: config.enabled,
            onChanged: _busy
                ? null
                : (enabled) => _save(_copy(config, enabled: enabled)),
          ),
          TextField(
            controller: _id,
            decoration: const InputDecoration(
              labelText: 'Discord Application ID',
              helperText: 'Создаётся в официальном Discord Developer Portal',
            ),
            keyboardType: TextInputType.number,
            maxLength: 20,
          ),
          TextField(
            controller: _asset,
            decoration: const InputDecoration(
              labelText: 'Ключ зарегистрированного изображения (необязательно)',
              helperText: 'Только asset, уже зарегистрированный в вашем Discord приложении',
            ),
            maxLength: 128,
          ),
          Align(
            alignment: Alignment.centerRight,
            child: OutlinedButton.icon(
              onPressed: _busy ? null : _saveIdentity,
              icon: const Icon(Icons.save_outlined),
              label: const Text('Сохранить ID и изображение'),
            ),
          ),
          SwitchListTile.adaptive(
            title: const Text('Показывать альбом'),
            value: config.showAlbum,
            onChanged: _busy
                ? null
                : (value) => _save(_copy(config, showAlbum: value)),
          ),
          SwitchListTile.adaptive(
            title: const Text('Показывать обложку'),
            subtitle: const Text(
              'Только заранее зарегистрированные assets Discord',
            ),
            value: config.showArtwork,
            onChanged: _busy
                ? null
                : (value) => _save(_copy(config, showArtwork: value)),
          ),
          SwitchListTile.adaptive(
            title: const Text('Показывать прогресс'),
            value: config.showProgress,
            onChanged: _busy
                ? null
                : (value) => _save(_copy(config, showProgress: value)),
          ),
          SwitchListTile.adaptive(
            title: const Text('Оставлять статус на паузе'),
            subtitle: const Text(
              'На паузе таймер скрывается; при отключении статус очищается',
            ),
            value: config.showPaused,
            onChanged: _busy
                ? null
                : (value) => _save(_copy(config, showPaused: value)),
          ),
          const SizedBox(height: KiyoraMetrics.space12),
          Row(
            children: [
              Expanded(child: Text(_connection(_status?.connection ?? 'idle'))),
              IconButton(
                tooltip: 'Обновить состояние Discord',
                onPressed: _refreshStatus,
                icon: const Icon(Icons.refresh),
              ),
            ],
          ),
          if (_status?.preview case final preview?) ...[
            const SizedBox(height: KiyoraMetrics.space8),
            Text(
              'Предпросмотр активности',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const Text('Listening to KIYORA'),
            Text(
              preview.details,
              style: Theme.of(context).textTheme.titleLarge,
            ),
            Text(preview.state),
            if (preview.paused) const Text('Приостановлено'),
            if (preview.startMs != null && preview.endMs != null)
              const Text('Прогресс отображается Discord по временным меткам'),
            Text(
              'Кнопка: официальный GitHub KIYORA',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
          const SizedBox(height: KiyoraMetrics.space8),
          Text(
            'Discord получает только название, исполнителя и разрешённые параметры композиции. '
            'Приватные ссылки Telegram, аудиофайлы, токены и локальные пути не передаются.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ],
    );
  }
}
