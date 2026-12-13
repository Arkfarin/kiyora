import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

String _encodeDraftSnapshot(Map<String, Object?> snapshot) =>
    jsonEncode(snapshot);

Object? _freezeDraftValue(Object? value) {
  if (value is Map) {
    return value.map((key, item) => MapEntry(key, _freezeDraftValue(item)));
  }
  if (value is List) {
    return value.map(_freezeDraftValue).toList(growable: false);
  }
  // Scalar values are immutable. Serialized cover data is already a string.
  return value;
}

/// A UI recovery file, scoped to both profile and Vault. No audio or backend
/// job state is copied here. A failed write must prevent the first submission.
class ImportDraftStore {
  ImportDraftStore(this.file);
  final File file;

  /// Set from the same platform directory used by UI preferences. Android has
  /// no reliable HOME/XDG path, so keep recovery data inside private app files.
  static String? applicationDataDirectory;
  // Session teardown can flush a draft while a new session opens this store.
  // Share the queue by path so neither instance reads stale data or races the
  // other's temporary-file rename. Entries disappear once the queue drains.
  static final Map<String, Future<void>> _pending = {};
  String get _key => file.absolute.uri.normalizePath().toFilePath();

  factory ImportDraftStore.forProfile(String profile, String? vault) {
    final env = Platform.environment;
    final isolated = env['KIYORA_DATA_DIR'];
    final home = env['HOME'];
    final stateHome = env['XDG_STATE_HOME'];
    final root = isolated != null && isolated.isNotEmpty
        ? isolated
        : (Platform.isAndroid ? applicationDataDirectory : null) ??
              (stateHome != null && stateHome.startsWith('/')
                  ? '$stateHome/kiyora'
                  : home != null && home.startsWith('/')
                  ? '$home/.local/state/kiyora'
                  : throw const FileSystemException(
                      'Import draft recovery directory unavailable',
                    ));
    String key(String value) =>
        base64Url.encode(utf8.encode(value)).replaceAll('=', '');
    return ImportDraftStore(
      File(
        '$root/flutter-import-drafts/${key(profile)}-${key(vault ?? '')}.json',
      ),
    );
  }

  Future<List<Map<String, dynamic>>> read() async {
    await _pending[_key];
    if (!await file.exists()) return [];
    final json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    if (json['version'] != 1)
      throw const FormatException('Неизвестный формат черновиков импорта');
    return (json['drafts'] as List).cast<Map<String, dynamic>>();
  }

  Future<void> write(List<Map<String, Object?>> drafts) {
    // Drafts are snapshotted by their owner before this call. Encode large
    // collections in a worker so saving artwork and text cannot pause playback
    // controls or the Android keyboard on the UI isolate.
    final snapshot = <String, Object?>{
      'version': 1,
      'drafts': _freezeDraftValue(drafts),
    };
    final key = _key;
    final next = (_pending[key] ?? Future<void>.value()).then((_) async {
      final bytes = await compute(_encodeDraftSnapshot, snapshot);
      await file.parent.create(recursive: true);
      final temporary = File('${file.path}.tmp');
      await temporary.writeAsString(bytes, flush: true);
      await temporary.rename(file.path);
    });
    // A failed save must be retryable, but the caller still observes the error.
    final settled = next.catchError((Object _) {});
    _pending[key] = settled;
    settled.then((_) {
      if (identical(_pending[key], settled)) _pending.remove(key);
    });
    return next;
  }
}
