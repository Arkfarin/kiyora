import 'package:material_ui/material_ui.dart';

import '../../core/bridge/generated/api/auth.dart' as auth;
import '../../core/state/backend_controller.dart';
import '../../core/state/enrichment_cache.dart';
import '../../core/state/music_data_scope.dart';
import '../../core/theme/kiyora_theme.dart';

/// A single place to find account switching, a new local profile and logout.
/// This also works before a Telegram library has been attached.
class ProfileMenuButton extends StatelessWidget {
  const ProfileMenuButton({
    super.key,
    required this.backend,
    this.showName = true,
    this.onSettings,
    this.onLogin,
  });

  final BackendController backend;
  final bool showName;
  final VoidCallback? onSettings;
  final VoidCallback? onLogin;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: backend,
    builder: (context, _) {
      final colors = KiyoraColors.of(context);
      final menuWidth =
          (MediaQuery.sizeOf(context).width - KiyoraMetrics.space32).clamp(
            240.0,
            328.0,
          );
      final selected = backend.session?.profileId;
      final current = [
        for (final profile in backend.profiles)
          if (profile.id == selected) profile.label,
      ];
      final name = current.isEmpty ? 'Профиль' : current.first;
      return PopupMenuButton<String>(
        enabled: !backend.busy,
        tooltip: 'Сменить профиль или выйти',
        position: PopupMenuPosition.under,
        constraints: BoxConstraints(minWidth: 224, maxWidth: menuWidth),
        onSelected: (value) async {
          if (value == 'create') {
            await showCreateProfileDialog(context, backend);
          } else if (value == 'rename' && selected != null) {
            await showRenameProfileDialog(context, backend, selected, name);
          } else if (value == 'delete' && selected != null) {
            await confirmDeleteProfile(context, backend, selected, name);
          } else if (value == 'logout') {
            await confirmTelegramLogout(context, backend);
          } else if (value == 'settings') {
            onSettings?.call();
          } else if (value == 'login') {
            onLogin?.call();
          } else if (value.startsWith('profile:')) {
            await backend.chooseProfile(value.substring('profile:'.length));
          }
        },
        itemBuilder: (context) => [
          PopupMenuItem<String>(
            enabled: false,
            height: KiyoraMetrics.interactiveTarget,
            child: Text(
              'Сменить профиль',
              style: Theme.of(context).textTheme.labelMedium,
            ),
          ),
          for (final profile in backend.profiles)
            PopupMenuItem<String>(
              value: 'profile:${profile.id}',
              height: KiyoraMetrics.interactiveTarget,
              enabled: !backend.busy && profile.id != selected,
              child: Semantics(
                selected: profile.id == selected,
                child: Row(
                  children: [
                    Icon(
                      profile.id == selected
                          ? Icons.check_circle
                          : Icons.account_circle_outlined,
                      color: profile.id == selected
                          ? Theme.of(context).colorScheme.primary
                          : colors.secondary,
                      size: KiyoraMetrics.iconNormal,
                    ),
                    const SizedBox(width: KiyoraMetrics.space12),
                    Expanded(
                      child: Text(
                        profile.label,
                        overflow: TextOverflow.ellipsis,
                        style: profile.id == selected
                            ? Theme.of(context).textTheme.bodyMedium
                                  ?.copyWith(fontWeight: FontWeight.w600)
                            : null,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          if (backend.profiles.isNotEmpty) const PopupMenuDivider(),
          const PopupMenuItem<String>(
            value: 'create',
            child: Row(
              children: [
                Icon(Icons.person_add_alt_1_outlined, size: 20),
                SizedBox(width: 12),
                Expanded(
                  child: Text(
                    'Добавить профиль',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
          if (selected != null) ...[
            const PopupMenuItem(
              value: 'rename',
              child: Text('Переименовать профиль'),
            ),
            const PopupMenuItem(
              value: 'delete',
              child: Text('Удалить профиль'),
            ),
          ],
          if (onSettings != null)
            const PopupMenuItem<String>(
              value: 'settings',
              child: Row(
                children: [
                  Icon(Icons.settings_outlined, size: 20),
                  SizedBox(width: 12),
                  Expanded(
                    child: Text('Настройки', overflow: TextOverflow.ellipsis),
                  ),
                ],
              ),
            ),
          if (onLogin != null &&
              backend.hasLibrary &&
              backend.authorization is! auth.Authorization_Ready)
            const PopupMenuItem<String>(
              value: 'login',
              child: Row(
                children: [
                  Icon(Icons.login, size: 20),
                  SizedBox(width: 12),
                  Expanded(child: Text('Войти в Telegram')),
                ],
              ),
            ),
          if (backend.session != null) ...[
            const PopupMenuDivider(),
            const PopupMenuItem<String>(
              value: 'logout',
              child: Row(
                children: [
                  Icon(Icons.logout, size: 20),
                  SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      'Выйти из Telegram',
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: colors.raised,
            borderRadius: BorderRadius.circular(KiyoraMetrics.controlRadius),
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              minHeight: KiyoraMetrics.interactiveTarget,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: KiyoraMetrics.space12,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.account_circle_outlined,
                    size: KiyoraMetrics.iconLarge,
                  ),
                  if (showName) ...[
                    const SizedBox(width: KiyoraMetrics.space8),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 120),
                      child: Text(
                        name,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                    ),
                  ],
                  const SizedBox(width: KiyoraMetrics.space4),
                  Icon(
                    Icons.arrow_drop_down,
                    color: colors.secondary,
                    size: KiyoraMetrics.iconNormal,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );
}

Future<void> showCreateProfileDialog(
  BuildContext context,
  BackendController backend,
) async {
  var label = '';
  final name = await showDialog<String>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, rebuild) => AlertDialog(
        backgroundColor: KiyoraColors.of(context).panel,
        title: const Text('Добавить профиль'),
        content: TextField(
          autofocus: true,
          maxLength: 80,
          textInputAction: TextInputAction.done,
          decoration: const InputDecoration(labelText: 'Название профиля'),
          onChanged: (value) => rebuild(() => label = value),
          onSubmitted: (value) {
            if (value.trim().isNotEmpty) Navigator.pop(context, value.trim());
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: label.trim().isEmpty
                ? null
                : () => Navigator.pop(context, label.trim()),
            child: const Text('Создать'),
          ),
        ],
      ),
    ),
  );
  if (name != null && name.isNotEmpty && !backend.busy) {
    await backend.createProfile(name);
  }
}

Future<void> confirmTelegramLogout(
  BuildContext context,
  BackendController backend,
) async {
  if (backend.busy || backend.session == null) return;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      backgroundColor: KiyoraColors.of(context).panel,
      title: const Text('Выйти из Telegram?'),
      content: const Text(
        'Вход в Telegram будет завершён для текущего профиля. '
        'Локальная медиатека и другие профили сохранятся. '
        'Для синхронизации потребуется войти снова.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Отмена'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Выйти'),
        ),
      ],
    ),
  );
  if (confirmed == true && !backend.busy) await backend.logoutTelegram();
}

Future<void> showRenameProfileDialog(
  BuildContext context,
  BackendController backend,
  String id,
  String name,
) async {
  var label = name;
  final result = await showDialog<String>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, rebuild) => AlertDialog(
        backgroundColor: KiyoraColors.of(context).panel,
        title: const Text('Переименовать профиль'),
        content: TextFormField(
          initialValue: name,
          maxLength: 80,
          decoration: const InputDecoration(labelText: 'Название профиля'),
          onChanged: (value) => rebuild(() => label = value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: label.trim().isEmpty
                ? null
                : () => Navigator.pop(context, label.trim()),
            child: const Text('Сохранить'),
          ),
        ],
      ),
    ),
  );
  if (result != null && !backend.busy) await backend.renameProfile(id, result);
}

Future<void> confirmDeleteProfile(
  BuildContext context,
  BackendController backend,
  String id,
  String name,
) async {
  final cacheDirectory = MusicDataScope.maybeOf(context)?.cacheDirectory;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      backgroundColor: KiyoraColors.of(context).panel,
      title: Text('Удалить профиль «$name»?'),
      content: const Text(
        'Локальные данные, скачанная музыка и вход на этом устройстве будут удалены. Хранилище и музыка в Telegram сохранятся.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Отмена'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Удалить'),
        ),
      ],
    ),
  );
  if (confirmed == true && !backend.busy) {
    await backend.deleteProfile(id);
    // BackendController.action catches API failures and refreshes the profile
    // list. Only a confirmed deletion may erase this profile's local public
    // metadata, which lives outside the Rust profile directory.
    if (cacheDirectory != null &&
        !backend.profiles.any((profile) => profile.id == id)) {
      try {
        await EnrichmentCacheStore(
          directory: cacheDirectory,
          profileId: id,
        ).clear();
      } catch (_) {
        // Failure to clear a disposable cache must not undo profile deletion.
      }
    }
  }
}
