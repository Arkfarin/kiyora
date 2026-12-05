import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'user_error.dart';

/// Bounded, privacy-preserving diagnostic trail. Only event codes, timestamps
/// and repetitions are kept: no Telegram credentials, raw exceptions or paths.
class KiyoraDiagnostics extends ChangeNotifier {
  KiyoraDiagnostics._();
  static final instance = KiyoraDiagnostics._();
  static const maxEntries = 200;
  static const maxBytes = 48 * 1024;

  final List<DiagnosticEntry> _entries = [];
  List<DiagnosticEntry> get entries => List.unmodifiable(_entries);
  File? _file;
  Future<void> _writes = Future.value();

  Future<void> configure(File file) async {
    _file = file;
    try {
      if (!await file.exists()) return;
      if (await file.length() > maxBytes) return;
      final data = await file.readAsLines();
      final restored = <DiagnosticEntry>[];
      for (final line in data.take(maxEntries)) {
        try {
          final parsed = jsonDecode(line);
          if (parsed is! Map<String, dynamic>) continue;
          final code = parsed['code'];
          final date = parsed['at'];
          final count = parsed['count'];
          if (code is! String ||
              !RegExp(r'^[A-Za-z0-9_.]{1,80}$').hasMatch(code) ||
              date is! String ||
              count is! int ||
              count < 1) {
            continue;
          }
          final timestamp = DateTime.tryParse(date);
          if (timestamp != null) {
            restored.add(DiagnosticEntry(timestamp, code, count));
          }
        } catch (_) {
          // Corrupt diagnostic records must not affect application startup.
        }
      }
      if (_entries.isEmpty) {
        _entries.addAll(restored.take(maxEntries));
        notifyListeners();
      }
    } catch (_) {
      // Diagnostics are optional and never allowed to block playback.
    }
  }

  void recordError(Object? error) => recordCode(errorDiagnosticCode(error));

  /// Only call with application-owned identifiers, never arbitrary user data.
  void recordCode(String code) {
    if (!RegExp(r'^[A-Za-z0-9_.]{1,80}$').hasMatch(code)) return;
    final now = DateTime.now().toUtc();
    if (_entries.isNotEmpty &&
        _entries.last.code == code &&
        now.difference(_entries.last.timestamp) < const Duration(seconds: 20)) {
      final previous = _entries.removeLast();
      _entries.add(DiagnosticEntry(now, code, previous.count + 1));
    } else {
      _entries.add(DiagnosticEntry(now, code, 1));
      if (_entries.length > maxEntries) _entries.removeAt(0);
    }
    notifyListeners();
    _save();
  }

  String exportText() => _entries
      .map((e) => '${e.timestamp.toIso8601String()}  ${e.code}  x${e.count}')
      .join('\n');

  Future<void> clear() async {
    _entries.clear();
    notifyListeners();
    _save();
    await _writes;
  }

  Future<void> flush() => _writes;

  void _save() {
    final file = _file;
    if (file == null) return;
    final text = _entries.map((entry) => jsonEncode(entry.toJson())).join('\n');
    final snapshot = text.length > maxBytes
        ? text.substring(text.length - maxBytes)
        : text;
    _writes = _writes.then((_) async {
      try {
        await file.parent.create(recursive: true);
        final temp = File('${file.path}.tmp');
        await temp.writeAsString(snapshot, flush: true);
        await temp.rename(file.path);
      } catch (_) {
        // Diagnostics persistence must never affect core operations.
      }
    });
  }
}

@immutable
class DiagnosticEntry {
  const DiagnosticEntry(this.timestamp, this.code, this.count);
  final DateTime timestamp;
  final String code;
  final int count;
  Map<String, Object> toJson() => {
    'at': timestamp.toIso8601String(),
    'code': code,
    'count': count,
  };
}
