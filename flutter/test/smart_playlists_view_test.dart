import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora/core/theme/kiyora_theme.dart';
import 'package:kiyora/features/stats/smart_playlists_view.dart';
import 'package:kiyora/features/stats/smart_playlist_definitions_store.dart';
import 'package:material_ui/material_ui.dart';

const _song = SmartPlaylistTrackUi(
  id: 'song',
  title: 'Matched song',
  artist: 'Artist',
  album: 'Album',
  durationMs: 120000,
);

typedef _Request = (SmartPlaylistRulesUi, int, int);
typedef _Loader = Future<SmartPlaylistPageUi> Function(
  SmartPlaylistRulesUi,
  int,
  int,
);

Widget _app(
  _Loader load, {
  String session = 'a',
  ValueChanged<String>? onTap,
  Future<int> Function(
    SmartPlaylistRulesUi,
    bool,
    bool Function(),
    VoidCallback,
  )?
  onPlay,
  SmartPlaylistDefinitionsStore? definitions,
}) => MaterialApp(
  theme: kiyoraTheme(Brightness.dark),
  home: Scaffold(
    body: SmartPlaylistsView(
      sessionKey: session,
      load: load,
      onTrackTap: onTap,
      onPlayCollection: onPlay,
      definitions: definitions,
    ),
  ),
);

class _Definitions extends SmartPlaylistDefinitionsStore {
  _Definitions(String profileId)
    : super(directory: '/unused-test', profileId: profileId);
  final items = <SmartPlaylistDefinition>[];
  Completer<List<SmartPlaylistDefinition>>? gate;
  @override
  Future<List<SmartPlaylistDefinition>> read() async =>
      gate?.future ?? List.of(items);
  @override
  Future<List<SmartPlaylistDefinition>> create(
    SmartPlaylistDefinition definition,
  ) async {
    items.add(
      definition.withIdentity(
        '33333333-3333-4333-8333-333333333333',
        definition.name,
      ),
    );
    return List.of(items);
  }

  @override
  Future<List<SmartPlaylistDefinition>> update(
    String id,
    SmartPlaylistDefinition definition,
  ) async {
    items[items.indexWhere((item) => item.id == id)] = definition.withIdentity(
      id,
      definition.name,
    );
    return List.of(items);
  }

  @override
  Future<List<SmartPlaylistDefinition>> rename(String id, String name) async {
    final index = items.indexWhere((item) => item.id == id);
    items[index] = items[index].withIdentity(id, name);
    return List.of(items);
  }

  @override
  Future<List<SmartPlaylistDefinition>> delete(String id) async {
    items.removeWhere((item) => item.id == id);
    return List.of(items);
  }
}

Finder _field(String label) =>
    find.ancestor(of: find.text(label), matching: find.byType(TextFormField));

Future<void> _tap(WidgetTester tester, String label) async {
  final finder = find.text(label);
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pump();
}

Future<void> _enter(WidgetTester tester, String label, String value) async {
  final finder = _field(label);
  await tester.ensureVisible(finder);
  await tester.enterText(finder, value);
  await tester.pump();
}

void main() {
  test(
    'collection scans all raw pages including empty matching pages',
    () async {
      final offsets = <int>[];
      final ids = await collectSmartPlaylistIds((offset, limit) async {
        offsets.add(offset);
        expect(limit, 256);
        if (offset == 0)
          return const SmartPlaylistPageUi(tracks: [_song], nextOffset: 256);
        if (offset == 256)
          return const SmartPlaylistPageUi(tracks: [], nextOffset: 512);
        return const SmartPlaylistPageUi(
          tracks: [
            SmartPlaylistTrackUi(
              id: 'later',
              title: 'Later',
              artist: '',
              album: '',
              durationMs: 1,
            ),
          ],
        );
      }, () => true);
      expect(offsets, [0, 256, 512]);
      expect(ids, ['song', 'later']);
    },
  );

  test('100k rows accepted only after an exhausted boundary probe', () async {
    var calls = 0;
    final ids = await collectSmartPlaylistIds((offset, limit) async {
      calls++;
      if (offset == 100000) {
        expect(limit, 1);
        return const SmartPlaylistPageUi(tracks: []);
      }
      return SmartPlaylistPageUi(
        tracks: [
          for (var i = 0; i < limit; i++)
            SmartPlaylistTrackUi(
              id: '${offset + i}',
              title: '',
              artist: '',
              album: '',
              durationMs: 1,
            ),
        ],
        nextOffset: offset + limit,
      );
    }, () => true);
    expect(ids.length, 100000);
    expect(ids.last, '99999');
    expect(calls, 392);
    await expectLater(
      collectSmartPlaylistIds(
        (offset, limit) async => SmartPlaylistPageUi(
          tracks: const [],
          nextOffset: offset == 100000 ? null : offset + limit,
          scanLimitReached: offset == 100000,
        ),
        () => true,
      ),
      throwsA(isA<SmartPlaylistPlaybackException>()),
    );
  });

  test('failed or invalidated scan cannot return partial IDs', () async {
    var current = true;
    final pending = Completer<SmartPlaylistPageUi>();
    final future = collectSmartPlaylistIds(
      (_, _) => pending.future,
      () => current,
    );
    current = false;
    pending.complete(const SmartPlaylistPageUi(tracks: [_song]));
    await expectLater(future, throwsA(isA<SmartPlaylistPlaybackException>()));
    await expectLater(
      collectSmartPlaylistIds((offset, limit) async {
        if (offset != 0) throw StateError('read failed');
        return SmartPlaylistPageUi(tracks: const [_song], nextOffset: limit);
      }, () => true),
      throwsStateError,
    );
  });

  testWidgets(
    'play and shuffle use applied collection rules and cancel stale preparation',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1100, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final flags = <bool>[];
      final guards = <bool Function()>[];
      final pending = <Completer<int>>[];
      final store = _Definitions('11111111-1111-4111-8111-111111111111');
      store.items.add(
        const SmartPlaylistDefinition(
          id: 'a',
          name: 'Rock collection',
          genre: 'Rock',
        ),
      );
      Future<SmartPlaylistPageUi> load(
        SmartPlaylistRulesUi rules,
        int offset,
        int limit,
      ) async => const SmartPlaylistPageUi(tracks: [_song]);
      Future<int> play(
        SmartPlaylistRulesUi rules,
        bool shuffle,
        bool Function() current,
        VoidCallback installing,
      ) {
        expect(rules.genre, 'Rock');
        flags.add(shuffle);
        guards.add(current);
        final result = Completer<int>();
        pending.add(result);
        return result.future;
      }

      await tester.pumpWidget(_app(load, definitions: store, onPlay: play));
      await tester.pumpAndSettle();
      await _tap(tester, 'Rock collection');
      await tester.pumpAndSettle();
      await _tap(tester, 'Слушать всё');
      expect(flags, [false]);
      expect(guards.first(), isTrue);
      await _tap(tester, 'Отмена');
      expect(guards.first(), isFalse);
      pending.first.complete(999);
      await tester.pumpAndSettle();
      expect(find.textContaining('999'), findsNothing);
      await _tap(tester, 'Перемешать');
      expect(flags, [false, true]);
      await tester.pumpWidget(_app(load, session: 'b', onPlay: play));
      expect(guards.last(), isFalse);
      pending.last.complete(1000);
      await tester.pumpAndSettle();
      expect(find.textContaining('Запущена коллекция:'), findsNothing);
    },
  );
  testWidgets(
    'save reopen update rename and confirm deletion of automatic collection',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1100, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final store = _Definitions('11111111-1111-4111-8111-111111111111');
      final requests = <_Request>[];
      await tester.pumpWidget(
        _app((rules, offset, limit) async {
          requests.add((rules, offset, limit));
          return const SmartPlaylistPageUi(tracks: []);
        }, definitions: store),
      );
      await tester.pumpAndSettle();
      await _enter(tester, 'Жанр', 'Rock');
      await _tap(tester, 'Сохранить текущие правила');
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField).last, 'My rock');
      await _tap(tester, 'Сохранить');
      await tester.pumpAndSettle();
      expect(store.items.single.genre, 'Rock');
      expect(
        requests,
        hasLength(1),
        reason: 'saving rules does not query library',
      );
      await _tap(tester, 'My rock');
      await tester.pumpAndSettle();
      expect(requests.last.$1.genre, 'Rock');
      expect(requests.last.$2, 0);
      expect(requests.last.$3, 128);
      await _enter(tester, 'Жанр', 'Jazz');
      await _tap(tester, 'Обновить правила коллекции');
      await tester.pumpAndSettle();
      expect(store.items.single.genre, 'Jazz');
      final id = store.items.single.id;
      await tester.ensureVisible(find.byTooltip('Действия: My rock'));
      await tester.tap(find.byTooltip('Действия: My rock'));
      await tester.pumpAndSettle();
      await _tap(tester, 'Переименовать');
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField).last, 'My jazz');
      await _tap(tester, 'Сохранить');
      await tester.pumpAndSettle();
      expect(store.items.single.name, 'My jazz');
      expect(store.items.single.id, id);
      await tester.ensureVisible(find.byTooltip('Действия: My jazz'));
      await tester.tap(find.byTooltip('Действия: My jazz'));
      await tester.pumpAndSettle();
      await _tap(tester, 'Удалить');
      await tester.pumpAndSettle();
      expect(store.items, hasLength(1));
      await _tap(tester, 'Удалить');
      await tester.pumpAndSettle();
      expect(store.items, isEmpty);
    },
  );

  testWidgets(
    'late profile definition read never exposes previous profile collections',
    (tester) async {
      final first = _Definitions('11111111-1111-4111-8111-111111111111');
      final second = _Definitions('22222222-2222-4222-8222-222222222222');
      first.gate = Completer<List<SmartPlaylistDefinition>>();
      second.items.add(
        const SmartPlaylistDefinition(id: 'b', name: 'New profile'),
      );
      Future<SmartPlaylistPageUi> load(
        SmartPlaylistRulesUi _,
        int __,
        int ___,
      ) async => const SmartPlaylistPageUi(tracks: []);
      await tester.pumpWidget(_app(load, definitions: first));
      await tester.pumpWidget(_app(load, definitions: second, session: 'b'));
      await tester.pumpAndSettle();
      first.gate!.complete([
        const SmartPlaylistDefinition(id: 'a', name: 'Old profile'),
      ]);
      await tester.pumpAndSettle();
      expect(find.text('Old profile'), findsNothing);
      expect(find.text('New profile'), findsOneWidget);
    },
  );
  testWidgets(
    'rules are typed, empty raw page continues and tracks are tappable',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1100, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final requests = <_Request>[];
      String? tapped;
      await tester.pumpWidget(
        _app((rules, offset, limit) async {
          requests.add((rules, offset, limit));
          if (offset == 128) return const SmartPlaylistPageUi(tracks: [_song]);
          return const SmartPlaylistPageUi(
            tracks: [],
            nextOffset: 128,
            playHistoryBounded: true,
          );
        }, onTap: (id) => tapped = id),
      );
      await tester.pumpAndSettle();
      await _enter(tester, 'Жанр', ' Rock ');
      await _enter(tester, 'Исполнитель', 'Artist');
      await _enter(tester, 'Длительность от (сек)', '60');
      await _enter(tester, 'Длительность до (сек)', '180');
      await _enter(tester, 'Минимум прослушиваний', '3');
      await _enter(tester, 'Название списка избранного', 'Liked');
      await _tap(tester, 'Только скачанные');
      await _tap(tester, 'Любое время');
      await tester.pumpAndSettle();
      await _tap(tester, 'За 7 дней');
      await tester.pumpAndSettle();
      await _tap(tester, 'Применить');
      await tester.pumpAndSettle();
      final (rules, offset, limit) = requests.last;
      expect(offset, 0);
      expect(limit, 128);
      expect(rules.genre, 'Rock');
      expect(rules.artist, 'Artist');
      expect(rules.minDurationMs, 60000);
      expect(rules.maxDurationMs, 180000);
      expect(rules.minPlays, 3);
      expect(rules.favoriteSet, 'Liked');
      expect(rules.offlineOnly, isTrue);
      expect(rules.lastListenedSinceMs, isNotNull);
      expect(find.textContaining('совпадений нет'), findsOneWidget);
      await _tap(tester, 'Продолжить поиск');
      await tester.pumpAndSettle();
      expect(requests.last.$2, 128);
      expect(identical(requests.last.$1, rules), isTrue);
      await _tap(tester, 'Matched song');
      expect(tapped, 'song');
      expect(find.text('Продолжить поиск'), findsNothing);
    },
  );

  testWidgets('invalid duration range never dispatches a request', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(900, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    var calls = 0;
    await tester.pumpWidget(
      _app((_, _, _) async {
        calls++;
        return const SmartPlaylistPageUi(tracks: []);
      }),
    );
    await tester.pumpAndSettle();
    await _enter(tester, 'Длительность от (сек)', '90');
    await _enter(tester, 'Длительность до (сек)', '30');
    await _tap(tester, 'Применить');
    expect(calls, 1);
    expect(find.text('Максимум меньше минимума'), findsOneWidget);
  });

  testWidgets('rapid filter and session changes discard stale responses', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1000, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final pending = <Completer<SmartPlaylistPageUi>>[];
    Future<SmartPlaylistPageUi> loader(
      SmartPlaylistRulesUi _,
      int __,
      int ___,
    ) {
      final result = Completer<SmartPlaylistPageUi>();
      pending.add(result);
      return result.future;
    }

    await tester.pumpWidget(_app(loader));
    await _enter(tester, 'Жанр', 'Rock');
    await _tap(tester, 'Применить');
    await _enter(tester, 'Жанр', 'Jazz');
    await _tap(tester, 'Применить');
    expect(pending, hasLength(3));
    pending[1].complete(const SmartPlaylistPageUi(tracks: [_song]));
    await tester.pump();
    expect(find.text('Matched song'), findsNothing);
    await tester.pumpWidget(_app(loader, session: 'b'));
    expect(pending, hasLength(4));
    pending[2].complete(const SmartPlaylistPageUi(tracks: [_song]));
    pending[0].completeError(StateError('stale'));
    pending[3].complete(const SmartPlaylistPageUi(tracks: []));
    await tester.pumpAndSettle();
    expect(find.text('Matched song'), findsNothing);
    expect(find.text('Не удалось загрузить треки.'), findsNothing);
    expect(find.text('Подходящих треков нет.'), findsOneWidget);
  });

  testWidgets('compact layout remains usable at large text scale', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(360, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    var calls = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: kiyoraTheme(Brightness.dark),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(2)),
          child: child!,
        ),
        home: Scaffold(
          body: SmartPlaylistsView(
            sessionKey: 'compact',
            load: (_, _, _) async {
              calls++;
              return const SmartPlaylistPageUi(tracks: []);
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -700));
    await tester.pumpAndSettle();
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -700));
    await tester.pumpAndSettle();
    await _tap(tester, 'Применить');
    await tester.pumpAndSettle();
    expect(calls, 2);
    expect(tester.takeException(), isNull);
    expect(find.text('Подходящих треков нет.'), findsOneWidget);
  });

  testWidgets('scan cap is explicit; error retry preserves raw cursor', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1000, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final offsets = <int>[];
    await tester.pumpWidget(
      _app((_, offset, _) async {
        offsets.add(offset);
        if (offset == 0)
          return const SmartPlaylistPageUi(tracks: [], nextOffset: 128);
        if (offsets.length == 2) throw StateError('test failure');
        return const SmartPlaylistPageUi(tracks: [], scanLimitReached: true);
      }),
    );
    await tester.pumpAndSettle();
    await _tap(tester, 'Продолжить поиск');
    await tester.pumpAndSettle();
    await _tap(tester, 'Повторить');
    await tester.pumpAndSettle();
    expect(offsets, [0, 128, 128]);
    expect(
      find.textContaining('Достигнут предел сканирования'),
      findsOneWidget,
    );
    expect(find.text('Подходящих треков нет.'), findsNothing);
    expect(find.text('Продолжить поиск'), findsNothing);
  });
}
