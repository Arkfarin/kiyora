import '../bridge/generated/api/content.dart' as content;

/// Durable user-authored lyrics. Provider data is never sent to this store.
/// The native backend verifies the session and keeps the profile lease held
/// while SQLite transactions run.
class AuthoredLyricsRecord {
  const AuthoredLyricsRecord({
    required this.trackId,
    required this.format,
    required this.text,
    required this.source,
    required this.fetchedAt,
    required this.offsetMs,
    this.sourceUrl,
    this.attribution,
    this.license,
  });

  final String trackId, format, text, source;
  final DateTime fetchedAt;
  final int offsetMs;
  final String? sourceUrl, attribution, license;
}

abstract interface class AuthoredLyricsStorage {
  Future<AuthoredLyricsRecord?> read(String trackId);
  Future<void> save(AuthoredLyricsRecord value);
  Future<void> remove(String trackId);

  /// Retryable, atomic migration that never overwrites later edits.
  Future<void> importIfAbsent(List<AuthoredLyricsRecord> records);
}

class NativeAuthoredLyricsStorage implements AuthoredLyricsStorage {
  const NativeAuthoredLyricsStorage(this.sessionId);
  final String sessionId;

  static AuthoredLyricsRecord _fromNative(content.UserLyricsRecord value) =>
      AuthoredLyricsRecord(
        trackId: value.trackId,
        format: value.format,
        text: value.text,
        source: value.source,
        fetchedAt: DateTime.fromMillisecondsSinceEpoch(
          value.fetchedAtMs.toInt(),
          isUtc: true,
        ),
        offsetMs: value.offsetMs,
        sourceUrl: value.sourceUrl,
        attribution: value.attribution,
        license: value.license,
      );

  static content.UserLyricsRecord _toNative(AuthoredLyricsRecord value) =>
      content.UserLyricsRecord(
        trackId: value.trackId,
        format: value.format,
        text: value.text,
        source: value.source,
        fetchedAtMs: value.fetchedAt.millisecondsSinceEpoch,
        offsetMs: value.offsetMs,
        sourceUrl: value.sourceUrl,
        attribution: value.attribution,
        license: value.license,
      );

  @override
  Future<AuthoredLyricsRecord?> read(String trackId) async {
    final result = await content.readUserLyrics(
      sessionId: sessionId,
      trackId: trackId,
    );
    return result == null ? null : _fromNative(result);
  }

  @override
  Future<void> save(AuthoredLyricsRecord value) =>
      content.saveUserLyrics(sessionId: sessionId, record: _toNative(value));

  @override
  Future<void> remove(String trackId) =>
      content.removeUserLyrics(sessionId: sessionId, trackId: trackId);

  @override
  Future<void> importIfAbsent(List<AuthoredLyricsRecord> records) =>
      content.importUserLyrics(
        sessionId: sessionId,
        records: records.map(_toNative).toList(growable: false),
      );
}
