import '../bridge/generated/api/edits.dart' as edits;

/// User-facing local command state. Native protocol names stay out of the UI.
String commandMessage(edits.Command command) => switch (command.state) {
  edits.CommandState.applied => 'Изменения сохранены',
  edits.CommandState.created =>
    'Изменение сохранено локально. Ожидает синхронизации.',
  edits.CommandState.rejected =>
    'Изменение отклонено. Обновите данные и повторите действие.',
  edits.CommandState.telegramError => 'Telegram не подтвердил изменение.',
  edits.CommandState.unknown =>
    'Результат пока неизвестен. Дождитесь синхронизации.',
  _ => 'Изменения отправлены. Ожидаем подтверждения.',
};
