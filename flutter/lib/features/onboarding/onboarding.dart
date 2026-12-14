import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:pinput/pinput.dart';

import '../../core/theme/kiyora_theme.dart';
import '../../core/theme/kiyora_motion.dart';
import '../../core/bridge/generated/api.dart' as api;
import '../../core/bridge/generated/api/auth.dart' as auth;
import '../../core/bridge/generated/api/vault.dart' as vault;
import '../../core/state/backend_controller.dart';
import '../settings/profile_menu.dart';
import '../../core/notifications/user_error.dart';

class Onboarding extends StatefulWidget {
  const Onboarding({super.key, required this.backend, this.onConnected});
  final BackendController backend;
  final VoidCallback? onConnected;
  @override
  State<Onboarding> createState() => _OnboardingState();
}

enum _DiscoveryState { idle, searching, found, empty, incomplete, error }

class _OnboardingState extends State<Onboarding> {
  final _profileName = TextEditingController();
  final _input = TextEditingController();
  List<vault.Candidate>? _candidates;
  _DiscoveryState _discovery = _DiscoveryState.idle;
  bool _discoveryComplete = false;
  bool _lastSearchExtended = false;
  Object? _discoveryError;
  Type? _lastAuth;
  bool _editingPhone = false;
  (String?, String?, String?, String?, bool)? _lastIdentity;
  int _discoveryEpoch = 0;
  BackendController get b => widget.backend;

  @override
  void initState() {
    super.initState();
    _observeBackend();
    b.addListener(_observeBackend);
  }

  @override
  void didUpdateWidget(covariant Onboarding oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.backend != b) {
      oldWidget.backend.removeListener(_observeBackend);
      _lastIdentity = null;
      _lastAuth = null;
      _observeBackend();
      b.addListener(_observeBackend);
    }
  }

  // Invalidate synchronously on notifications, including authorization changes
  // that happen and recover before Flutter draws the next frame.
  void _observeBackend() {
    final identity = (
      b.session?.profileId,
      b.session?.sessionId,
      b.session?.vaultId,
      b.details?.creation?.chatId,
      b.starting,
    );
    final authType = b.authorization.runtimeType;
    if (_lastIdentity != identity || _lastAuth != authType) {
      _lastIdentity = identity;
      _lastAuth = authType;
      _resetDiscovery();
      _editingPhone = false;
      _input.clear();
    }
  }

  @override
  void dispose() {
    b.removeListener(_observeBackend);
    for (final c in [_profileName, _input]) {
      c.clear();
      c.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: b,
    builder: (context, _) {
      return Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.symmetric(
              horizontal: KiyoraMetrics.space24,
              vertical: KiyoraMetrics.space16,
            ),
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'KIYORA',
                      style: Theme.of(context).textTheme.headlineLarge
                          ?.copyWith(fontWeight: FontWeight.w900),
                    ),
                  ),
                  ProfileMenuButton(backend: b, showName: false),
                ],
              ),
              const SizedBox(height: KiyoraMetrics.space24),
              if (b.starting) ...[
                const LinearProgressIndicator(),
                const SizedBox(height: KiyoraMetrics.space20),
                const Text('Открываем вашу музыку…'),
              ] else
                ..._step(context),
              if (b.busy && !b.starting) ...[
                const SizedBox(height: KiyoraMetrics.space20),
                const LinearProgressIndicator(),
                if (b.canCancel)
                  TextButton(
                    onPressed: b.cancel,
                    child: const Text('Отменить'),
                  ),
              ],
              if (b.error != null &&
                  !identical(b.error, _discoveryError) &&
                  !isSilentError(b.error)) ...[
                const SizedBox(height: KiyoraMetrics.space20),
                Semantics(
                  liveRegion: true,
                  child: Text(
                    userErrorMessage(b.error),
                    style: Theme.of(context).textTheme.bodyMedium
                        ?.copyWith(color: Theme.of(context).colorScheme.error),
                  ),
                ),
                if (b.session == null)
                  TextButton(
                    onPressed: b.busy ? null : () => b.start(),
                    child: const Text('Повторить'),
                  ),
              ],
            ],
          ),
        ),
      );
    },
  );

  void _resetDiscovery() {
    _discoveryEpoch++;
    _candidates = null;
    _discovery = _DiscoveryState.idle;
    _discoveryComplete = false;
    _lastSearchExtended = false;
    _discoveryError = null;
  }

  bool get _readyForDiscovery =>
      !b.starting &&
      b.session != null &&
      !b.hasLibrary &&
      b.details?.creation == null &&
      b.authorization is auth.Authorization_Ready;

  bool _currentDiscovery(BackendController controller, int epoch) =>
      mounted &&
      identical(b, controller) &&
      epoch == _discoveryEpoch &&
      _readyForDiscovery;

  Future<void> _operateVaultForEpoch(
    BackendController controller,
    int epoch,
    Future<vault.Status> Function(String, auth.Operation) command, {
    String? creationChatId,
  }) async {
    bool current() =>
        mounted &&
        identical(b, controller) &&
        epoch == _discoveryEpoch &&
        !b.starting &&
        b.session != null &&
        !b.hasLibrary &&
        b.details?.creation?.chatId == creationChatId &&
        b.authorization is auth.Authorization_Ready;
    if (!current() || b.busy) return;
    final session = controller.sessionId;
    await controller.operateVault((id, op) {
      // The operation handle is allocated asynchronously. Recheck the same
      // identity immediately before sending a potentially mutating request.
      if (!current() || id != session) {
        throw const api.BridgeError(
          code: 'Cancelled',
          message: 'Vault selection changed',
          retryable: false,
        );
      }
      return command(id, op);
    });
  }

  Future<void> _discover({bool extended = false}) async {
    if (!mounted ||
        b.busy ||
        !_readyForDiscovery ||
        _discovery == _DiscoveryState.searching) {
      return;
    }
    final controller = b;
    final session = controller.sessionId;
    final epoch = ++_discoveryEpoch;
    setState(() {
      _discovery = _DiscoveryState.searching;
      _discoveryError = null;
      _lastSearchExtended = extended;
    });
    vault.DiscoveryResult? result;
    await controller.operate((op) async {
      if (!_currentDiscovery(controller, epoch)) return;
      result = await vault.discoverAll(
        sessionId: session,
        extended: extended,
        operation: op,
      );
    });
    if (!_currentDiscovery(controller, epoch)) return;
    final response = result;
    setState(() {
      if (response == null || controller.error != null) {
        _discoveryComplete = false;
        _discoveryError = controller.error;
        _discovery = _DiscoveryState.error;
        return;
      }
      // Expanded searches may return only a subset of previously verified
      // chats. Keep known choices and deduplicate by Telegram chat ID.
      final candidates = <String, vault.Candidate>{
        for (final candidate in _candidates ?? <vault.Candidate>[])
          candidate.chatId: candidate,
        for (final candidate in response.candidates)
          candidate.chatId: candidate,
      };
      _candidates = candidates.values.toList();
      _discoveryComplete = response.complete;
      _discovery = candidates.isNotEmpty
          ? _DiscoveryState.found
          : response.complete
          ? _DiscoveryState.empty
          : _DiscoveryState.incomplete;
    });
  }

  Future<void> _confirmSeparateVault(
    BackendController controller,
    int epoch,
  ) async {
    if (!_currentDiscovery(controller, epoch) || b.busy) return;
    final complete = _discoveryComplete;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Создать отдельное хранилище?'),
        content: Text(
          '${complete ? 'У вас уже есть хранилище.' : 'Поиск не завершён. Возможно, у вас уже есть хранилище.'} '
          'Новое будет пустым, а существующая музыка останется в Telegram.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Создать новое'),
          ),
        ],
      ),
    );
    if (confirmed != true || !_currentDiscovery(controller, epoch) || b.busy) {
      return;
    }
    await _operateVaultForEpoch(
      controller,
      epoch,
      (id, op) => vault.create(sessionId: id, operation: op),
    );
  }

  Future<void> _attachByChatId(BackendController controller, int epoch) async {
    if (!_currentDiscovery(controller, epoch) || b.busy) return;
    var enteredId = '';
    String? validation;
    final chatId = await showDialog<String>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, redraw) => AlertDialog(
          title: const Text('Подключить по ID чата'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Укажите числовой ID Telegram-чата, в котором хранится ваша медиатека.',
              ),
              const SizedBox(height: KiyoraMetrics.space16),
              TextField(
                keyboardType: const TextInputType.numberWithOptions(
                  signed: true,
                ),
                maxLength: 21,
                decoration: InputDecoration(
                  labelText: 'ID чата',
                  hintText: '-1001234567890',
                  errorText: validation,
                ),
                onChanged: (value) {
                  enteredId = value;
                  if (validation != null) redraw(() => validation = null);
                },
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Отмена'),
            ),
            FilledButton(
              onPressed: () {
                final id = enteredId.trim();
                final numeric = BigInt.tryParse(id);
                if (numeric == null ||
                    numeric == BigInt.zero ||
                    numeric < BigInt.parse('-9223372036854775808') ||
                    numeric > BigInt.parse('9223372036854775807')) {
                  redraw(
                    () => validation = 'Введите корректный числовой ID чата',
                  );
                  return;
                }
                Navigator.pop(context, id);
              },
              child: const Text('Подключить'),
            ),
          ],
        ),
      ),
    );
    if (chatId == null || !_currentDiscovery(controller, epoch) || b.busy) {
      return;
    }
    await _operateVaultForEpoch(
      controller,
      epoch,
      (id, op) => vault.attach(sessionId: id, chatId: chatId, operation: op),
    );
  }

  List<Widget> _step(BuildContext context) {
    if (b.session == null)
      return [
        _heading('Ваша музыка. Всегда рядом.'),
        const Text('Создайте профиль или откройте существующую коллекцию.'),
        const SizedBox(height: KiyoraMetrics.space24),
        for (final profile in b.profiles)
          ListTile(
            leading: const Icon(Icons.person_outline),
            title: Text(profile.label),
            onTap: b.busy ? null : () => b.chooseProfile(profile.id),
          ),
        TextField(
          controller: _profileName,
          decoration: const InputDecoration(labelText: 'Название профиля'),
          onSubmitted: (_) => _createProfile(),
        ),
        const SizedBox(height: KiyoraMetrics.space16),
        FilledButton(
          onPressed: b.busy ? null : _createProfile,
          child: const Text('Создать профиль'),
        ),
      ];
    final actualAuthorization = b.authorization;
    final authorization = _editingPhone
        ? const auth.Authorization.phoneRequired()
        : actualAuthorization;
    if (authorization == null ||
        authorization is auth.Authorization_ParametersRequired ||
        authorization is auth.Authorization_Closed) {
      return [
        _heading('Ваша музыка в Telegram'),
        const Text('Войдите в свой аккаунт, чтобы открыть коллекцию.'),
        const SizedBox(height: KiyoraMetrics.space20),
        FilledButton(
          onPressed: b.busy ? null : b.connect,
          child: const Text('Войти в Telegram'),
        ),
      ];
    }
    if (authorization is auth.Authorization_Ready && b.hasLibrary) {
      return [
        _heading('Telegram подключён'),
        const Text('Ваш профиль снова готов к синхронизации.'),
        const SizedBox(height: KiyoraMetrics.space24),
        if (widget.onConnected != null)
          FilledButton(
            onPressed: widget.onConnected,
            child: const Text('Вернуться к медиатеке'),
          ),
      ];
    }
    if (authorization is auth.Authorization_Ready) {
      final controller = b;
      final epoch = _discoveryEpoch;
      bool current() => _currentDiscovery(controller, epoch) && !b.busy;
      void search({bool extended = false}) {
        if (current()) unawaited(_discover(extended: extended));
      }

      if (_discovery == _DiscoveryState.idle && !b.busy && _readyForDiscovery) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (current() && _discovery == _DiscoveryState.idle) {
            search();
          }
        });
      }
      final pending =
          _discovery == _DiscoveryState.idle ||
          _discovery == _DiscoveryState.searching;
      final found = _candidates?.isNotEmpty == true;
      final noneFound = _discovery == _DiscoveryState.empty;
      final failed = _discovery == _DiscoveryState.error;
      final incomplete =
          _discovery == _DiscoveryState.incomplete ||
          (_discovery == _DiscoveryState.found && !_discoveryComplete);
      return [
        if (b.details?.creation != null)
          _heading('Продолжим создание хранилища')
        else if (found)
          _heading('Мы нашли ваши хранилища')
        else if (pending)
          _heading('Ищем ваши хранилища')
        else if (noneFound)
          _heading('Не удалось найти существующее хранилище')
        else
          _heading('Не удалось завершить поиск'),
        if (b.details?.creation != null)
          const Text('Продолжим с того места, где остановились.')
        else if (found)
          const Text('Выберите хранилище, которое хотите подключить.')
        else if (pending)
          const Text('Проверяем ваш аккаунт Telegram')
        else if (noneFound)
          const Text('Создать новое хранилище для вашей музыки?')
        else if (incomplete)
          const Text(
            'Поиск завершён не полностью. Попробуйте расширенный поиск.',
          )
        else
          const Text('Повторите поиск, чтобы проверить ваш аккаунт Telegram.'),
        if (found && b.details?.creation == null && incomplete)
          const Text(
            'Могут существовать другие хранилища. Можно расширить поиск.',
          ),
        if (failed && b.details?.creation == null) ...[
          if (found) const Text('Не удалось завершить дополнительный поиск.'),
          if (_discoveryError != null && !isSilentError(_discoveryError))
            Semantics(
              liveRegion: true,
              child: Text(
                userErrorMessage(_discoveryError),
                style: Theme.of(context).textTheme.bodyMedium
                    ?.copyWith(color: Theme.of(context).colorScheme.error),
              ),
            ),
        ],
        const SizedBox(height: KiyoraMetrics.space24),
        if (b.details?.creation?.chatId case final String chatId)
          FilledButton(
            onPressed: b.busy
                ? null
                : () => _operateVaultForEpoch(
                    controller,
                    epoch,
                    (id, op) => vault.resumeCreation(
                      sessionId: id,
                      chatId: chatId,
                      operation: op,
                    ),
                    creationChatId: chatId,
                  ),
            child: const Text('Продолжить создание хранилища'),
          ),
        if (found && b.details?.creation == null)
          for (final candidate in _candidates!)
            Padding(
              padding: const EdgeInsets.only(bottom: KiyoraMetrics.space12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ListTile(
                    leading: const Icon(Icons.library_music_outlined),
                    title: Text(candidate.title),
                    contentPadding: EdgeInsets.zero,
                    minTileHeight: KiyoraMetrics.interactiveTarget,
                  ),
                  FilledButton(
                    onPressed: b.busy || pending
                        ? null
                        : () => _operateVaultForEpoch(
                            controller,
                            epoch,
                            (id, op) => vault.attach(
                              sessionId: id,
                              chatId: candidate.chatId,
                              operation: op,
                            ),
                          ),
                    child: const Text('Подключить хранилище'),
                  ),
                ],
              ),
            ),
        if (b.details?.creation == null && noneFound) ...[
          FilledButton(
            onPressed: b.busy
                ? null
                : () => _operateVaultForEpoch(
                    controller,
                    epoch,
                    (id, op) => vault.create(sessionId: id, operation: op),
                  ),
            child: const Text('Создать хранилище'),
          ),
        ],
        if (b.details?.creation == null &&
            !pending &&
            (noneFound || incomplete || failed)) ...[
          const SizedBox(height: KiyoraMetrics.space12),
          OutlinedButton(
            onPressed: b.busy
                ? null
                : () => search(extended: _lastSearchExtended),
            child: const Text('Повторить поиск'),
          ),
        ],
        if (b.details?.creation == null &&
            !pending &&
            (incomplete || found || failed || noneFound)) ...[
          const SizedBox(height: KiyoraMetrics.space12),
          OutlinedButton(
            onPressed: b.busy ? null : () => search(extended: true),
            child: Text(found ? 'Найти другие хранилища' : 'Расширенный поиск'),
          ),
          if (!failed && (incomplete || found)) ...[
            const SizedBox(height: KiyoraMetrics.space12),
            TextButton(
              onPressed: b.busy
                  ? null
                  : () => _confirmSeparateVault(controller, epoch),
              child: Text(
                found ? 'Или создать новое' : 'Создать отдельное хранилище',
              ),
            ),
          ],
        ],
        if (b.details?.creation == null && !pending) ...[
          const SizedBox(height: KiyoraMetrics.space12),
          TextButton.icon(
            onPressed: b.busy ? null : () => _attachByChatId(controller, epoch),
            icon: const Icon(Icons.link),
            label: const Text('Подключить по ID чата'),
          ),
        ],
      ];
    }
    if (authorization is auth.Authorization_QrConfirmation)
      return [
        _heading('Подтвердите вход'),
        const Text(
          'В Telegram откройте Настройки → Устройства → Подключить устройство.',
        ),
        const SizedBox(height: KiyoraMetrics.space24),
        Center(
          child: ColoredBox(
            color: Colors.white,
            child: LayoutBuilder(
              builder: (context, constraints) => QrImageView(
                data: authorization.link,
                size: math.min(
                  240,
                  math.min(
                    constraints.maxWidth,
                    MediaQuery.sizeOf(context).height * .3,
                  ),
                ),
                padding: const EdgeInsets.all(KiyoraMetrics.space16),
              ),
            ),
          ),
        ),
        const SizedBox(height: KiyoraMetrics.space20),
        const Text(
          'QR-код обновляется автоматически.',
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: KiyoraMetrics.space16),
        OutlinedButton.icon(
          onPressed: b.busy ? null : b.restartLogin,
          icon: const Icon(Icons.phone_outlined),
          label: const Text('Войти по номеру телефона'),
        ),
      ];
    final (title, label, secret, keyboard) = switch (authorization) {
      auth.Authorization_PhoneRequired() => (
        'Вход в Telegram',
        'Номер телефона',
        false,
        TextInputType.phone,
      ),
      auth.Authorization_CodeRequired() => (
        _codeTitle(authorization.delivery),
        'Код подтверждения',
        false,
        authorization.delivery == 'SmsWord' ||
                authorization.delivery == 'SmsPhrase'
            ? TextInputType.text
            : TextInputType.number,
      ),
      auth.Authorization_PasswordRequired() => (
        'Двухэтапная защита',
        'Пароль Telegram',
        true,
        TextInputType.visiblePassword,
      ),
      auth.Authorization_EmailRequired() => (
        'Подтвердите почту',
        'Электронная почта',
        false,
        TextInputType.emailAddress,
      ),
      auth.Authorization_EmailCodeRequired() => (
        'Проверьте почту',
        'Код из письма',
        false,
        TextInputType.number,
      ),
      _ => ('Вход пока недоступен', '', false, TextInputType.text),
    };
    if (label.isEmpty)
      return [
        _heading(title),
        Text(switch (authorization) {
          auth.Authorization_RegistrationRequired() =>
            'Сначала завершите регистрацию в официальном приложении Telegram.',
          auth.Authorization_PremiumRequired() => 'Telegram требует Premium для этого способа входа. Завершите вход в официальном приложении.',
          auth.Authorization_LoggingOut() ||
          auth.Authorization_Closing() => 'Завершаем сеанс…',
          _ => 'Этот шаг авторизации пока не поддерживается. Попробуйте подключиться снова.',
        }),
        TextButton(
          onPressed: b.busy ? null : b.reconnect,
          child: const Text('Подключиться снова'),
        ),
      ];
    final pinLength = switch (authorization) {
      auth.Authorization_CodeRequired(:final expectedLength)
          when keyboard == TextInputType.number =>
        expectedLength,
      auth.Authorization_EmailCodeRequired(:final expectedLength) =>
        expectedLength,
      _ => null,
    };
    return [
      _heading(title),
      if (authorization is auth.Authorization_CodeRequired)
        Text(_codeHelp(authorization.delivery)),
      const SizedBox(height: KiyoraMetrics.space20),
      if (pinLength != null && pinLength > 0 && pinLength <= 8)
        LayoutBuilder(
          builder: (context, constraints) {
            final theme = Theme.of(context);
            final gap = (constraints.maxWidth / (pinLength * 6))
                .clamp(2.0, 8.0)
                .toDouble();
            final width =
                ((constraints.maxWidth - (pinLength - 1) * gap) / pinLength)
                    .clamp(0.0, 48.0)
                    .toDouble();
            final motion = KiyoraMotion.of(context)
                .duration(context, KiyoraMotionRole.textChange);
            final pinTheme = PinTheme(
              width: width,
              height: 56,
              textStyle: theme.textTheme.titleLarge,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: theme.colorScheme.outline),
              ),
            );
            return Semantics(
              label: label,
              child: Pinput(
                length: pinLength,
                controller: _input,
                defaultPinTheme: pinTheme,
                focusedPinTheme: pinTheme.copyWith(
                  decoration: pinTheme.decoration!.copyWith(
                    border: Border.all(color: theme.colorScheme.primary),
                  ),
                ),
                enabled: !b.busy,
                separatorBuilder: (_) => SizedBox(width: gap),
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                textInputAction: TextInputAction.done,
                animationDuration: motion,
                pinAnimationType: motion == Duration.zero
                    ? PinAnimationType.none
                    : PinAnimationType.scale,
                isCursorAnimationEnabled: motion != Duration.zero,
                onSubmitted: (_) => _submit(authorization),
              ),
            );
          },
        )
      else
        TextField(
          controller: _input,
          obscureText: secret,
          keyboardType: keyboard,
          enableSuggestions: !secret,
          autocorrect: false,
          textInputAction: TextInputAction.done,
          decoration: InputDecoration(
            labelText: label,
            helperText: authorization is auth.Authorization_PhoneRequired
                ? 'С кодом страны, например +996…'
                : null,
          ),
          onSubmitted: (_) => _submit(authorization),
        ),
      const SizedBox(height: KiyoraMetrics.space20),
      FilledButton(
        onPressed: b.busy ? null : () => _submit(authorization),
        child: const Text('Продолжить'),
      ),
      if (authorization is auth.Authorization_PhoneRequired ||
          authorization is auth.Authorization_CodeRequired ||
          authorization is auth.Authorization_PasswordRequired ||
          authorization is auth.Authorization_EmailRequired ||
          authorization is auth.Authorization_EmailCodeRequired) ...[
        const SizedBox(height: KiyoraMetrics.space12),
        OutlinedButton.icon(
          onPressed: b.busy ? null : () => b.login(const auth.Login.qr()),
          icon: const Icon(Icons.qr_code),
          label: const Text('Войти по QR-коду'),
        ),
      ],
      if (authorization is auth.Authorization_CodeRequired)
        _ResendCodeButton(backend: b, authorization: authorization),
      if (authorization is auth.Authorization_EmailCodeRequired) ...[
        const SizedBox(height: KiyoraMetrics.space12),
        TextButton(
          onPressed: b.busy
              ? null
              : () => b.login(const auth.Login.resendCode()),
          child: const Text('Отправить письмо повторно'),
        ),
      ],
      if (authorization is auth.Authorization_CodeRequired ||
          authorization is auth.Authorization_PasswordRequired ||
          authorization is auth.Authorization_EmailRequired ||
          authorization is auth.Authorization_EmailCodeRequired) ...[
        const SizedBox(height: KiyoraMetrics.space8),
        TextButton(
          onPressed: b.busy
              ? null
              : () => setState(() {
                  _input.clear();
                  _editingPhone = true;
                }),
          child: const Text('Изменить номер телефона'),
        ),
      ],
      if (_editingPhone) ...[
        const SizedBox(height: KiyoraMetrics.space8),
        TextButton(
          onPressed: b.busy
              ? null
              : () => setState(() {
                  _input.clear();
                  _editingPhone = false;
                }),
          child: const Text('Вернуться к подтверждению'),
        ),
      ],
    ];
  }

  Widget _heading(String text) => Padding(
    padding: const EdgeInsets.only(bottom: KiyoraMetrics.space16),
    child: Text(text, style: Theme.of(context).textTheme.headlineSmall),
  );
  void _createProfile() {
    if (_profileName.text.trim().isNotEmpty) b.createProfile(_profileName.text);
  }

  Future<void> _submit(auth.Authorization state) async {
    if (b.busy || _input.text.trim().isEmpty) return;
    final input = switch (state) {
      auth.Authorization_PhoneRequired() => auth.Login.phone(
        _input.text.trim(),
      ),
      auth.Authorization_CodeRequired() => auth.Login.code(_input.text.trim()),
      auth.Authorization_PasswordRequired() => auth.Login.password(_input.text),
      auth.Authorization_EmailRequired() => auth.Login.email(
        _input.text.trim(),
      ),
      auth.Authorization_EmailCodeRequired() => auth.Login.emailCode(
        _input.text.trim(),
      ),
      _ => null,
    };
    if (input == null) return;
    await b.login(input);
    if (!mounted) return;
    if (b.error == null)
      setState(() {
        _input.clear();
        _editingPhone = false;
      });
  }
}

String _deliveryName(String delivery) => switch (delivery) {
  'TelegramMessage' => 'Telegram',
  'Sms' || 'FirebaseAndroid' || 'FirebaseIos' => 'СМС',
  'SmsWord' => 'слово в СМС',
  'SmsPhrase' => 'фраза в СМС',
  'Call' => 'звонок',
  'FlashCall' || 'MissedCall' => 'номер входящего звонка',
  'Fragment' => 'Fragment',
  _ => 'способ, выбранный Telegram',
};
String _codeTitle(String delivery) => switch (delivery) {
  'TelegramMessage' => 'Проверьте Telegram',
  'Sms' ||
  'SmsWord' ||
  'SmsPhrase' ||
  'FirebaseAndroid' ||
  'FirebaseIos' => 'Проверьте СМС',
  'Call' || 'FlashCall' || 'MissedCall' => 'Ожидайте звонок',
  _ => 'Введите код подтверждения',
};
String _codeHelp(String delivery) => switch (delivery) {
  'TelegramMessage' =>
    'Код отправлен в Telegram на устройстве, где вы уже вошли в аккаунт.',
  'SmsWord' => 'Введите слово из сообщения СМС.',
  'SmsPhrase' => 'Введите фразу из сообщения СМС.',
  'Call' => 'Введите код, который продиктуют во время звонка.',
  'FlashCall' || 'MissedCall' =>
    'Введите цифры номера входящего звонка, которые запрашивает Telegram.',
  'Fragment' => 'Посмотрите код для своего номера на Fragment.',
  _ => 'Способ доставки: ${_deliveryName(delivery)}.',
};

class _ResendCodeButton extends StatefulWidget {
  const _ResendCodeButton({required this.backend, required this.authorization});
  final BackendController backend;
  final auth.Authorization_CodeRequired authorization;
  @override
  State<_ResendCodeButton> createState() => _ResendCodeButtonState();
}

class _ResendCodeButtonState extends State<_ResendCodeButton> {
  Timer? _timer;
  int? _remaining;
  @override
  void initState() {
    super.initState();
    _reset();
  }

  @override
  void didUpdateWidget(covariant _ResendCodeButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.authorization, widget.authorization)) _reset();
  }

  void _reset() {
    _timer?.cancel();
    _remaining = widget.authorization.timeoutSeconds;
    if ((_remaining ?? 0) > 0) {
      _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
        setState(() => _remaining = _remaining! - 1);
        if (_remaining == 0) timer.cancel();
      });
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final next = widget.authorization.nextDelivery;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: next == null
          ? const Text(
              'Telegram пока не предлагает другой способ доставки кода.',
            )
          : TextButton(
              onPressed: widget.backend.busy || _remaining != 0
                  ? null
                  : () => widget.backend.login(const auth.Login.resendCode()),
              child: Text(
                (_remaining ?? 0) > 0
                    ? 'Получить код: ${_deliveryName(next)} через $_remaining с'
                    : _remaining == null
                    ? 'Повторная отправка пока недоступна'
                    : 'Получить код: ${_deliveryName(next)}',
              ),
            ),
    );
  }
}
