import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora/core/state/paged_query.dart';

void main() {
  test('one hundred thousand rows are reachable with bounded memory and reverse paging', () async {
    final query = PagedQuery<int>(
      (offset, limit) async => [
        for (var i = offset; i < offset + limit && i < 100000; i++) i,
      ],
    );
    addTearDown(query.dispose);
    final visited = <int>{};
    while (query.hasMore) {
      await query.next();
      visited.addAll(query.items);
      expect(query.items.length, lessThanOrEqualTo(640));
    }
    expect(visited.length, 100000);
    expect(query.items.last, 99999);
    while (query.firstOffset > 0) {
      await query.previous();
    }
    expect(query.items.first, 0);
    expect(query.hasMore, isTrue);
  });
  test('an old query response cannot overwrite a reset', () async {
    final first = Completer<List<int>>();
    var calls = 0;
    final query = PagedQuery<int>(
      (_, _) => ++calls == 1 ? first.future : Future.value([2]),
    );
    addTearDown(query.dispose);
    final old = query.next();
    await query.reset();
    first.complete([1]);
    await old;
    expect(query.items, [2]);
    expect(query.loading, isFalse);
  });
  test('a failed page can be retried without skipping its offset', () async {
    var fail = true;
    final offsets = <int>[];
    final query = PagedQuery<int>((offset, _) async {
      offsets.add(offset);
      if (fail) throw StateError('offline');
      return [42];
    });
    addTearDown(query.dispose);
    await query.next();
    expect(query.error, isStateError);
    fail = false;
    await query.next();
    expect(offsets, [0, 0]);
    expect(query.items, [42]);
    expect(query.error, isNull);
  });
  test(
    'refresh preserves the visible window until the new projection arrives',
    () async {
      final refresh = Completer<List<int>>();
      var pending = false;
      final query = PagedQuery<int>((offset, limit) {
        if (pending) return refresh.future;
        return Future.value([for (var i = offset; i < offset + limit; i++) i]);
      }, pageSize: 3);
      addTearDown(query.dispose);
      await query.next();
      await query.next();
      pending = true;
      final update = query.reset(preserveItems: true);
      expect(query.items, [0, 1, 2, 3, 4, 5]);
      expect(query.loading, true);
      refresh.complete([10, 11, 12, 13, 14, 15]);
      await update;
      expect(query.items, [10, 11, 12, 13, 14, 15]);
      expect(query.firstOffset, 0);
      expect(query.loading, false);
    },
  );
  test('refresh of a large window respects backend page limits', () async {
    var revision = 0;
    final sizes = <int>[];
    final query = PagedQuery<int>((offset, limit) async {
      sizes.add(limit);
      if (limit > 100) throw StateError('Backend maximum page size exceeded');
      return [
        for (var i = offset; i < offset + limit; i++) revision * 1000 + i,
      ];
    }, pageSize: 80);
    addTearDown(query.dispose);
    for (var i = 0; i < 8; i++) {
      await query.next();
    }
    expect(query.items.length, 640);
    revision++;
    await query.reset(preserveItems: true);
    expect(query.items.length, 640);
    expect(query.items.first, 1000);
    expect(query.items.last, 1639);
    expect(query.hasMore, true);
    expect(sizes.every((size) => size <= 100), true);
  });
}
