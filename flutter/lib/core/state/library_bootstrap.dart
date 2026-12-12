import '../bridge/generated/api/vault.dart' as vault;

/// Initial-library decision. A zero-result local query alone does not prove
/// that the user's library is empty: connection/sync status must confirm it.
enum LibraryBootstrapStage {
  openingLocalDatabase,
  restoringProfile,
  connectingTelegram,
  checkingStorage,
  initialSync,
  restoringSnapshot,
  offline,
  syncError,
  confirmedEmpty,
  ready,
}

LibraryBootstrapStage chooseLibraryBootstrap({
  required bool? localTracksAvailable,
  required vault.Mode? mode,
  required bool syncing,
  bool switchingProfile = false,
  bool repairRequired = false,
  bool probeFailed = false,
}) {
  if (switchingProfile) return LibraryBootstrapStage.restoringProfile;
  if (localTracksAvailable == true) return LibraryBootstrapStage.ready;
  if (probeFailed && mode == vault.Mode.authRequired) {
    return LibraryBootstrapStage.connectingTelegram;
  }
  if (probeFailed) return LibraryBootstrapStage.syncError;
  if (localTracksAvailable == null) {
    return LibraryBootstrapStage.openingLocalDatabase;
  }
  return switch (mode) {
    vault.Mode.discovering => LibraryBootstrapStage.checkingStorage,
    vault.Mode.syncing =>
      repairRequired
          ? LibraryBootstrapStage.restoringSnapshot
          : LibraryBootstrapStage.initialSync,
    vault.Mode.onlineReady =>
      syncing
          ? LibraryBootstrapStage.initialSync
          : LibraryBootstrapStage.confirmedEmpty,
    vault.Mode.authRequired => LibraryBootstrapStage.connectingTelegram,
    vault.Mode.reconnecting ||
    vault.Mode.degradedReadonly => LibraryBootstrapStage.offline,
    null => LibraryBootstrapStage.checkingStorage,
  };
}

extension LibraryBootstrapMessage on LibraryBootstrapStage {
  String get title => switch (this) {
    LibraryBootstrapStage.openingLocalDatabase =>
      'Открываем локальную медиатеку',
    LibraryBootstrapStage.restoringProfile => 'Восстанавливаем профиль',
    LibraryBootstrapStage.connectingTelegram => 'Подключаем Telegram',
    LibraryBootstrapStage.checkingStorage => 'Проверяем музыкальное хранилище',
    LibraryBootstrapStage.initialSync => 'Синхронизируем вашу музыку',
    LibraryBootstrapStage.restoringSnapshot => 'Восстанавливаем медиатеку',
    LibraryBootstrapStage.offline => 'Нет подключения к Telegram',
    LibraryBootstrapStage.syncError => 'Не удалось загрузить медиатеку',
    LibraryBootstrapStage.confirmedEmpty => 'Медиатека пока пуста',
    LibraryBootstrapStage.ready => 'Медиатека готова',
  };

  String get description => switch (this) {
    LibraryBootstrapStage.openingLocalDatabase =>
      'Проверяем музыку, уже сохранённую на этом устройстве.',
    LibraryBootstrapStage.restoringProfile =>
      'Подключаем локальный профиль и его данные.',
    LibraryBootstrapStage.connectingTelegram =>
      'Войдите в Telegram, чтобы получить музыку впервые.',
    LibraryBootstrapStage.checkingStorage =>
      'Проверяем состояние хранилища перед синхронизацией.',
    LibraryBootstrapStage.initialSync =>
      'Загружаем сведения о композициях. Это может занять некоторое время.',
    LibraryBootstrapStage.restoringSnapshot =>
      'Восстанавливаем предыдущий снимок и проверяем целостность.',
    LibraryBootstrapStage.offline => 'Локальная музыка останется доступна после первого сохранения. Проверьте подключение.',
    LibraryBootstrapStage.syncError =>
      'Не удалось проверить локальную библиотеку. Попробуйте ещё раз.',
    LibraryBootstrapStage.confirmedEmpty =>
      'Синхронизация завершена. В хранилище пока нет композиций.',
    LibraryBootstrapStage.ready => 'Можно слушать музыку.',
  };

  bool get isWaiting => switch (this) {
    LibraryBootstrapStage.openingLocalDatabase ||
    LibraryBootstrapStage.restoringProfile ||
    LibraryBootstrapStage.checkingStorage ||
    LibraryBootstrapStage.initialSync ||
    LibraryBootstrapStage.restoringSnapshot => true,
    _ => false,
  };
}
