import 'dart:async';
import 'dart:collection';

import 'package:material_ui/material_ui.dart';

import '../bridge/generated/api/edits.dart' as edits;
import 'diagnostics.dart';
import 'user_error.dart';

enum KiyoraNoticeLevel { info, warning, recoverable, critical, connectivity }

/// Intermediate and successful outbox states already have their own UI state.
/// Only results that need the user's attention warrant an app-wide notice.
bool commandNeedsAttention(edits.CommandState state) => switch (state) {
  edits.CommandState.rejected || edits.CommandState.telegramError => true,
  // An unknown server outcome is reconciled by Rust. While reconciliation is
  // pending, a global notification would repeatedly alarm the listener.
  edits.CommandState.unknown => false,
  _ => false,
};

class _PendingNotice {
  const _PendingNotice({
    required this.context,
    required this.code,
    required this.message,
    required this.level,
    this.onRetry,
  });

  final BuildContext context;
  final String code;
  final String message;
  final KiyoraNoticeLevel level;
  final VoidCallback? onRetry;
}

/// Non-blocking, top-anchored notifications never cover the mini-player or the
/// bottom navigation. The overlay is independent of the Scaffold layout.
class KiyoraNoticePresenter {
  OverlayEntry? _entry;
  Timer? _timer;
  final Map<String, DateTime> _recent = {};
  final Queue<_PendingNotice> _pending = Queue<_PendingNotice>();
  static const _maxPending = 8;
  _PendingNotice? _overflowNotice;

  bool showError(BuildContext context, Object error, {VoidCallback? onRetry}) {
    KiyoraDiagnostics.instance.recordError(error);
    if (isSilentError(error)) return false;
    final code = errorDiagnosticCode(error);
    return show(
      context,
      code: code,
      message: userErrorMessage(error),
      level: KiyoraNoticeLevel.recoverable,
      onRetry: onRetry,
    );
  }

  bool show(
    BuildContext context, {
    required String code,
    required String message,
    KiyoraNoticeLevel level = KiyoraNoticeLevel.info,
    VoidCallback? onRetry,
  }) {
    if (!context.mounted || Overlay.maybeOf(context) == null) return false;
    final now = DateTime.now();
    _recent.removeWhere(
      (_, previous) => now.difference(previous) > const Duration(seconds: 25),
    );
    if (_recent[code] case final previous?) {
      if (now.difference(previous) < const Duration(seconds: 8)) return false;
    }
    _recent[code] = now;
    final notice = _PendingNotice(
      context: context,
      code: code,
      message: message,
      level: level,
      onRetry: onRetry,
    );
    if (_entry != null && level != KiyoraNoticeLevel.critical) {
      // Distinct failures must not disappear merely because a prior notice is
      // still on screen. Bound the queue and show an aggregate overflow notice.
      if (_pending.length >= _maxPending) {
        _overflowNotice = _PendingNotice(
          context: context,
          code: 'notice.additionalErrors',
          message: 'Возникли и другие ошибки. Проверьте последние действия.',
          level: KiyoraNoticeLevel.warning,
        );
        return true;
      }
      _pending.add(notice);
      return true;
    }
    _dismissCurrent();
    _display(notice);
    return true;
  }

  void _display(_PendingNotice notice) {
    if (!notice.context.mounted) return;
    final overlay = Overlay.maybeOf(notice.context);
    if (overlay == null) return;
    _entry = OverlayEntry(
      builder: (context) {
        final scheme = Theme.of(context).colorScheme;
        return Positioned(
          top: 0,
          left: 12,
          right: 12,
          child: SafeArea(
            bottom: false,
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 620),
                child: Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Material(
                    color: scheme.surfaceContainerHigh,
                    elevation: 6,
                    borderRadius: BorderRadius.circular(12),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(14, 8, 6, 8),
                      child: Row(
                        children: [
                          Icon(
                            notice.level == KiyoraNoticeLevel.critical
                                ? Icons.error_outline
                                : notice.level == KiyoraNoticeLevel.info
                                ? Icons.info_outline
                                : Icons.warning_amber_rounded,
                            size: 20,
                            color: notice.level == KiyoraNoticeLevel.critical
                                ? scheme.error
                                : scheme.primary,
                          ),
                          const SizedBox(width: 10),
                          Expanded(child: Text(notice.message)),
                          if (notice.onRetry != null)
                            TextButton(
                              onPressed: () {
                                dismiss();
                                notice.onRetry!();
                              },
                              child: const Text('Повторить'),
                            ),
                          IconButton(
                            tooltip: 'Закрыть',
                            onPressed: dismiss,
                            icon: const Icon(Icons.close, size: 18),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
    overlay.insert(_entry!);
    _timer = Timer(
      notice.level == KiyoraNoticeLevel.critical
          ? const Duration(seconds: 9)
          : const Duration(seconds: 5),
      dismiss,
    );
  }

  void _dismissCurrent() {
    _timer?.cancel();
    _timer = null;
    _entry?.remove();
    _entry?.dispose();
    _entry = null;
  }

  void dismiss() {
    _dismissCurrent();
    while (_pending.isNotEmpty && _entry == null) {
      _display(_pending.removeFirst());
    }
    if (_entry == null && _overflowNotice != null) {
      final overflow = _overflowNotice!;
      _overflowNotice = null;
      _display(overflow);
    }
  }

  void dispose() {
    _pending.clear();
    _overflowNotice = null;
    _dismissCurrent();
    _recent.clear();
  }
}
