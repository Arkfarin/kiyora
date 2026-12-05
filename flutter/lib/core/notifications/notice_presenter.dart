import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'diagnostics.dart';
import 'user_error.dart';

enum KiyoraNoticeLevel { info, warning, recoverable, critical, connectivity }

/// Non-blocking, top-anchored notifications never cover the mini-player or the
/// bottom navigation. The overlay is independent of the Scaffold layout.
class KiyoraNoticePresenter {
  OverlayEntry? _entry;
  Timer? _timer;
  final Map<String, DateTime> _recent = {};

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
    final now = DateTime.now();
    _recent.removeWhere(
      (_, previous) => now.difference(previous) > const Duration(seconds: 25),
    );
    if (_recent[code] case final previous?) {
      if (now.difference(previous) < const Duration(seconds: 8)) return false;
    }
    _recent[code] = now;
    if (_entry != null && level != KiyoraNoticeLevel.critical) {
      return false;
    }
    dismiss();
    final overlay = Overlay.maybeOf(context);
    if (overlay == null) return false;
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
                            level == KiyoraNoticeLevel.critical
                                ? Icons.error_outline
                                : level == KiyoraNoticeLevel.info
                                ? Icons.info_outline
                                : Icons.warning_amber_rounded,
                            size: 20,
                            color: level == KiyoraNoticeLevel.critical
                                ? scheme.error
                                : scheme.primary,
                          ),
                          const SizedBox(width: 10),
                          Expanded(child: Text(message)),
                          if (onRetry != null)
                            TextButton(
                              onPressed: () {
                                dismiss();
                                onRetry();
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
      level == KiyoraNoticeLevel.critical
          ? const Duration(seconds: 9)
          : const Duration(seconds: 5),
      dismiss,
    );
    return true;
  }

  void dismiss() {
    _timer?.cancel();
    _timer = null;
    _entry?.remove();
    _entry?.dispose();
    _entry = null;
  }

  void dispose() {
    dismiss();
    _recent.clear();
  }
}
