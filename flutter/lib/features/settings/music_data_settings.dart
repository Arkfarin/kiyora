import 'package:material_ui/material_ui.dart';

import '../../core/state/music_data_preferences.dart';
import '../../core/theme/kiyora_theme.dart';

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

  @override
  Widget build(BuildContext context) {
    final tokens = KiyoraColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Музыкальные данные',
          style: Theme.of(context).textTheme.titleLarge,
        ),
        const SizedBox(height: KiyoraMetrics.space8),
        Text(
          'KIYORA может находить отсутствующие сведения у открытых музыкальных каталогов. '
          'Внешние запросы отключены, пока вы не включите нужные функции.',
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: tokens.secondary),
        ),
        const SizedBox(height: KiyoraMetrics.space12),
        SwitchListTile.adaptive(
          title: const Text('Автоматически искать тексты'),
          subtitle: const Text('Только для открытой или играющей композиции'),
          value: _value.autoLyrics,
          onChanged: (value) => _update(_value.copyWith(autoLyrics: value)),
        ),
        SwitchListTile.adaptive(
          title: const Text('Искать синхронизированные тексты'),
          subtitle: const Text('Предпочитать LRC с проверенной длительностью'),
          value: _value.syncedLyrics,
          onChanged: (value) => _update(_value.copyWith(syncedLyrics: value)),
        ),
        SwitchListTile.adaptive(
          title: const Text('Фотографии исполнителей'),
          subtitle: const Text('Wikidata и Wikimedia Commons, с атрибуцией'),
          value: _value.artistPhotos,
          onChanged: (value) => _update(_value.copyWith(artistPhotos: value)),
        ),
        SwitchListTile.adaptive(
          title: const Text('Обложки альбомов'),
          subtitle: const Text('Только по уверенно найденному релизу'),
          value: _value.albumArt,
          onChanged: (value) => _update(_value.copyWith(albumArt: value)),
        ),
        SwitchListTile.adaptive(
          title: const Text('Дополнительная информация'),
          subtitle: const Text('Релизы, авторы, ссылки и краткая биография'),
          value: _value.extraInfo,
          onChanged: (value) => _update(_value.copyWith(extraInfo: value)),
        ),
        SwitchListTile.adaptive(
          title: const Text('Использовать мобильный интернет'),
          subtitle: const Text(
            'По умолчанию внешние запросы разрешены только через Wi-Fi',
          ),
          value: _value.allowMobileData,
          onChanged: (value) =>
              _update(_value.copyWith(allowMobileData: value)),
        ),
        const SizedBox(height: KiyoraMetrics.space12),
        Text(
          'Источники и порядок',
          style: Theme.of(context).textTheme.titleMedium,
        ),
        const SizedBox(height: KiyoraMetrics.space4),
        for (var i = 0; i < _value.providerPriority.length; i++)
          ListTile(
            dense: true,
            title: Text(_value.providerPriority[i].label),
            subtitle: Text(_value.providerPriority[i].purpose),
            leading: Switch.adaptive(
              value: _value.providerEnabled(_value.providerPriority[i]),
              onChanged: (enabled) {
                final disabled = Set<MusicDataProvider>.of(
                  _value.disabledProviders,
                );
                if (enabled) {
                  disabled.remove(_value.providerPriority[i]);
                } else {
                  disabled.add(_value.providerPriority[i]);
                }
                _update(
                  _value.copyWith(
                    disabledProviders: Set.unmodifiable(disabled),
                  ),
                );
              },
            ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  tooltip:
                      '${_value.providerPriority[i].label}: повысить приоритет',
                  icon: const Icon(Icons.arrow_upward, size: 18),
                  onPressed: i == 0 ? null : () => _move(i, -1),
                ),
                IconButton(
                  tooltip:
                      '${_value.providerPriority[i].label}: понизить приоритет',
                  icon: const Icon(Icons.arrow_downward, size: 18),
                  onPressed: i == _value.providerPriority.length - 1
                      ? null
                      : () => _move(i, 1),
                ),
              ],
            ),
          ),
        const SizedBox(height: KiyoraMetrics.space12),
        Text(
          'Включённым сервисам могут передаваться название трека, исполнитель, '
          'альбом и длительность. Учетные данные Telegram, идентификаторы '
          'хранилища, локальные пути и аудиофайлы не передаются. '
          'Автоматические результаты сохраняются отдельно от исходной медиатеки.',
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: tokens.secondary),
        ),
        if (widget.onClearCache != null || widget.onRefreshMissing != null) ...[
          const SizedBox(height: KiyoraMetrics.space16),
          Wrap(
            spacing: KiyoraMetrics.space8,
            children: [
              if (widget.onRefreshMissing != null)
                OutlinedButton.icon(
                  onPressed: widget.onRefreshMissing,
                  icon: const Icon(Icons.refresh),
                  label: const Text('Сведения о текущем треке'),
                ),
              if (widget.onClearCache != null)
                OutlinedButton.icon(
                  onPressed: widget.onClearCache,
                  icon: const Icon(Icons.delete_outline),
                  label: const Text('Очистить кеш внешних текстов'),
                ),
            ],
          ),
        ],
      ],
    );
  }
}
