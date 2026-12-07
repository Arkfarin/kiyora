import 'package:material_ui/material_ui.dart';
import 'package:kiyora_ui/kiyora_ui.dart';

import '../../core/state/music_data_preferences.dart';

/// Every external lookup is optional. Provider order and on/off switches are
/// persisted locally, never attached to the Telegram vault or its metadata.
class MusicDataSettings extends StatefulWidget {
  const MusicDataSettings({
    super.key,
    required this.preferences,
    required this.onChanged,
    this.onClearCache,
    this.onRefreshMissing,
  });

  final MusicDataPreferences preferences;
  final ValueChanged<MusicDataPreferences> onChanged;
  final VoidCallback? onClearCache;
  final VoidCallback? onRefreshMissing;

  @override
  State<MusicDataSettings> createState() => _MusicDataSettingsState();
}

class _MusicDataSettingsState extends State<MusicDataSettings> {
  late MusicDataPreferences _value = widget.preferences;

  @override
  void didUpdateWidget(covariant MusicDataSettings oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.preferences, widget.preferences)) {
      _value = widget.preferences;
    }
  }

  void _update(MusicDataPreferences value) {
    setState(() => _value = value);
    widget.onChanged(value);
  }

  void _move(int index, int offset) {
    final indexAfter = index + offset;
    final order = List<MusicDataProvider>.of(_value.providerPriority);
    if (indexAfter < 0 || indexAfter >= order.length) return;
    final moved = order.removeAt(index);
    order.insert(indexAfter, moved);
    _update(_value.copyWith(providerPriority: List.unmodifiable(order)));
  }

  void _setProvider(MusicDataProvider provider, bool enabled) {
    final disabled = Set<MusicDataProvider>.of(_value.disabledProviders);
    if (enabled) {
      disabled.remove(provider);
    } else {
      disabled.add(provider);
    }
    _update(_value.copyWith(disabledProviders: Set.unmodifiable(disabled)));
  }

  Widget _provider(int index) {
    final provider = _value.providerPriority[index];
    return Column(
      key: ValueKey(provider),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsSwitchTile(
          title: provider.label,
          icon: Icons.public_rounded,
          description: provider.purpose,
          value: _value.providerEnabled(provider),
          onChanged: (value) => _setProvider(provider, value),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(
            KiyoraMetrics.space12,
            0,
            KiyoraMetrics.space12,
            KiyoraMetrics.space12,
          ),
          child: ActionGroup(
            minActionWidth: 96,
            children: [
              Tooltip(
                message: '${provider.label}: повысить приоритет',
                child: ObsidianButton(
                  label: 'Выше',
                  icon: Icons.arrow_upward,
                  onPressed: index == 0 ? null : () => _move(index, -1),
                ),
              ),
              Tooltip(
                message: '${provider.label}: понизить приоритет',
                child: ObsidianButton(
                  label: 'Ниже',
                  icon: Icons.arrow_downward,
                  onPressed: index == _value.providerPriority.length - 1
                      ? null
                      : () => _move(index, 1),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: KiyoraMetrics.space24,
    children: [
      SettingsGroup(
        title: 'Музыкальные данные',
        description: 'KIYORA может находить отсутствующие сведения у открытых музыкальных каталогов. Внешние запросы отключены, пока вы не включите нужные функции.',
        children: [
          SettingsSwitchTile(
            icon: Icons.lyrics_outlined,
            title: 'Автоматически искать тексты',
            description: 'Только для открытой или играющей композиции',
            value: _value.autoLyrics,
            onChanged: (value) => _update(_value.copyWith(autoLyrics: value)),
          ),
          SettingsSwitchTile(
            icon: Icons.schedule_rounded,
            title: 'Искать синхронизированные тексты',
            description: 'Предпочитать LRC с проверенной длительностью',
            value: _value.syncedLyrics,
            onChanged: (value) => _update(_value.copyWith(syncedLyrics: value)),
          ),
          SettingsSwitchTile(
            icon: Icons.person_outline,
            title: 'Фотографии исполнителей',
            description: 'Wikidata и Wikimedia Commons, с атрибуцией',
            value: _value.artistPhotos,
            onChanged: (value) => _update(_value.copyWith(artistPhotos: value)),
          ),
          SettingsSwitchTile(
            icon: Icons.album_outlined,
            title: 'Обложки альбомов',
            description: 'Только по уверенно найденному релизу',
            value: _value.albumArt,
            onChanged: (value) => _update(_value.copyWith(albumArt: value)),
          ),
          SettingsSwitchTile(
            icon: Icons.info_outline,
            title: 'Дополнительная информация',
            description: 'Релизы, авторы, ссылки и краткая биография',
            value: _value.extraInfo,
            onChanged: (value) => _update(_value.copyWith(extraInfo: value)),
          ),
          SettingsSwitchTile(
            icon: Icons.network_cell_outlined,
            title: 'Использовать мобильный интернет',
            description:
                'По умолчанию внешние запросы разрешены только через Wi-Fi',
            value: _value.allowMobileData,
            onChanged: (value) =>
                _update(_value.copyWith(allowMobileData: value)),
          ),
        ],
      ),
      SettingsGroup(
        title: 'Источники и порядок',
        description: 'Источники проверяются сверху вниз. Включайте только нужные сервисы.',
        children: [
          for (var i = 0; i < _value.providerPriority.length; i++) _provider(i),
        ],
      ),
      SettingsGroup(
        title: 'Конфиденциальность',
        children: [
          const SettingsTile(
            icon: Icons.shield_outlined,
            title: 'Какие данные используются',
            description: 'Включённым сервисам могут передаваться название трека, исполнитель, альбом и длительность. Учетные данные Telegram, идентификаторы хранилища, локальные пути и аудиофайлы не передаются. Автоматические результаты сохраняются отдельно от исходной медиатеки.',
          ),
        ],
      ),
      if (widget.onClearCache != null || widget.onRefreshMissing != null)
        ActionGroup(
          minActionWidth: 220,
          children: [
            if (widget.onRefreshMissing != null)
              ObsidianButton(
                label: 'Сведения о текущем треке',
                icon: Icons.refresh,
                onPressed: widget.onRefreshMissing,
              ),
            if (widget.onClearCache != null)
              ObsidianButton(
                label: 'Очистить кеш внешних данных',
                icon: Icons.delete_outline,
                variant: ObsidianButtonVariant.destructive,
                onPressed: widget.onClearCache,
              ),
          ],
        ),
    ],
  );
}
