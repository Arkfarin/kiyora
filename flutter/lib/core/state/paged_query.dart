import 'package:flutter/foundation.dart';

/// A bounded window over backend pagination. A generation fences outstanding
/// reads after a query, profile or projection change.
class PagedQuery<T> extends ChangeNotifier {
  PagedQuery(this.fetch, {this.pageSize = 80, this.maxPages = 8});
  final Future<List<T>> Function(int offset, int limit) fetch;
  final int pageSize;
  final int maxPages;
  List<T> items = [];
  int firstOffset = 0;
  bool loading = false;
  bool hasMore = true;
  Object? error;
  int _generation = 0;
  bool _disposed = false;

  /// Refresh an existing projection without flashing an empty list while the
  /// new snapshot is loading. Call with the default for a different query or
  /// profile: keeping an old profile's rows would be incorrect.
  Future<void> reset({bool preserveItems = false}) async {
    _generation++;
    final canPreserve = preserveItems && items.isNotEmpty;
    final offset = canPreserve ? firstOffset : 0;
    // An incomplete final page must be reloaded with a full pageSize so
    // hasMore does not become true merely because a one-item refresh returned
    // that same one item. This also detects rows appended after the revision.
    final count = canPreserve && items.length > pageSize
        ? items.length
        : pageSize;
    if (!canPreserve) {
      firstOffset = 0;
      items = [];
    }
    hasMore = true;
    loading = false;
    error = null;
    await load(offset, replace: true, count: count);
  }

  Future<void> next() => load(firstOffset + items.length);

  Future<void> previous() async {
    if (loading || firstOffset == 0) return;
    final offset = (firstOffset - pageSize).clamp(0, firstOffset);
    await load(offset, prepend: true);
  }

  Future<void> load(
    int offset, {
    bool prepend = false,
    bool replace = false,
    int? count,
  }) async {
    if (_disposed || loading || (!prepend && !hasMore)) return;
    final generation = _generation;
    loading = true;
    error = null;
    notifyListeners();
    try {
      final limit = count ?? pageSize;
      final page = <T>[];
      // Backend endpoints cap maximum page size. Refreshing a full visible
      // window must not ask for more than one backend page at a time.
      while (page.length < limit) {
        final remaining = limit - page.length;
        final requestSize = remaining < pageSize ? remaining : pageSize;
        final chunk = await fetch(offset + page.length, requestSize);
        if (_disposed || generation != _generation) return;
        page.addAll(chunk);
        if (chunk.length < requestSize) break;
      }
      if (_disposed || generation != _generation) return;
      if (replace) {
        items = page;
        firstOffset = offset;
        hasMore = page.length == limit;
      } else if (prepend) {
        items = [...page, ...items];
        firstOffset = offset;
        if (items.length > pageSize * maxPages) {
          items = items.take(pageSize * maxPages).toList();
          hasMore = true;
        }
      } else {
        items = [...items, ...page];
        hasMore = page.length == limit;
        final excess = items.length - pageSize * maxPages;
        if (excess > 0) {
          items = items.sublist(excess);
          firstOffset += excess;
        }
      }
    } catch (e) {
      if (!_disposed && generation == _generation) error = e;
    } finally {
      if (!_disposed && generation == _generation) {
        loading = false;
        notifyListeners();
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    super.dispose();
  }
}
