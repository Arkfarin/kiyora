import 'dart:async';
import 'dart:io';

import '../bridge/generated/api.dart' as api;

/// Human-facing descriptions are selected from stable bridge error codes. The
/// backend's diagnostic message and any unstructured exception stay out of UI.
String userErrorMessage(Object? error) {
  if (error is api.BridgeError) {
    return switch (error.code) {
      'Readonly' => 'Дождитесь подключения к хранилищу',
      'AuthRequired' ||
      'AuthStateMismatch' => 'Войдите в Telegram для синхронизации',
      'InvalidCode' => 'Неверный код Telegram. Проверьте код и повторите вход',
      'CodeExpired' => 'Срок действия кода истёк. Запросите новый',
      'InvalidPassword' => 'Неверный пароль двухэтапной проверки',
      'ResendTooEarly' => 'Повторный код пока недоступен. Попробуйте позже',
      'ResendUnavailable' => 'Другой способ получения кода недоступен',
      'TelegramRejected' => 'Telegram отклонил запрос. Попробуйте ещё раз',
      'NoProfile' => 'Выберите профиль',
      'NoVault' => 'Подключите хранилище, чтобы продолжить',
      'ProfileBusy' => 'Профиль занят другой операцией',
      'SecureStorageUnavailable' =>
        'Не удалось получить доступ к защищённому хранилищу устройства',
      'NativeUnavailable' => 'Не удалось загрузить компонент Telegram',
      'AppConfigurationUnavailable' =>
        'Установите настроенную сборку приложения.',
      'InvalidInput' => 'Проверьте введённые данные',
      'Conflict' || 'EditNotSent' =>
        'Данные изменились. Обновите страницу и повторите действие',
      'Integrity' ||
      'UnsafeVault' => 'Хранилище не прошло проверку безопасности',
      'ProtocolUnsupported' => 'Версия хранилища несовместима. Обновите Kiyora',
      'SnapshotUnavailable' =>
        'Не удалось восстановить медиатеку из доступных копий',
      'Backpressure' => 'Слишком много операций. Повторите попытку позже',
      'Timeout' => 'Сервер не ответил. Попробуйте ещё раз',
      'RateLimited' => 'Telegram ограничил запросы. Попробуйте позже',
      'Network' => 'Нет подключения к интернету',
      'Storage' => 'Не удалось сохранить данные на устройстве',
      'DatabaseCorrupt' =>
        'Локальная медиатека повреждена. Требуется восстановление',
      'MediaUnavailable' ||
      'MediaSourceMissing' => 'Композиция сейчас недоступна',
      'PlaybackUnavailable' => 'Не удалось запустить воспроизведение',
      'Closed' => 'Подключение закрыто. Подключитесь снова',
      _ => 'Не удалось выполнить действие',
    };
  }
  if (error is TimeoutException) {
    return 'Сервер не ответил. Попробуйте ещё раз';
  }
  if (error is SocketException) {
    return 'Нет подключения к интернету';
  }
  return 'Не удалось выполнить действие';
}

bool isSilentError(Object? error) =>
    error is api.BridgeError && error.code == 'Cancelled';

/// A connection problem already represented by the shell's typed runtime
/// indicator. Callers still show an explicit operation failure when online.
bool isTransientConnectivityError(Object? error) => switch (error) {
  api.BridgeError(:final code) => const {
    'Network',
    'Timeout',
    'RateLimited',
    'Readonly',
    'Closed',
    'NotConnected',
  }.contains(code),
  TimeoutException() || SocketException() => true,
  _ => false,
};

/// Safe diagnostic identity for local logs and deduplication. In particular,
/// never serialize error.toString(), its StackTrace or TDLib payloads.
String errorDiagnosticCode(Object? error) => switch (error) {
  api.BridgeError(:final code) => 'bridge.$code',
  TimeoutException() => 'transport.timeout',
  SocketException() => 'transport.network',
  null => 'unknown.null',
  _ => 'client.${error.runtimeType}',
};
