import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora/core/bridge/generated/api.dart' as api;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/state/backend_controller.dart';

import 'backend_controller_test.dart' show TestApi;

class _MembershipApi extends TestApi {
  bool persisted = false;
  int reads = 0;

  @override
  Future<List<bool>> crateApiEditsFavoriteMembership({
    required String sessionId,
    required String setName,
    required List<String> trackIds,
  }) async {
    reads++;
    expect(setName, 'liked');
    expect(trackIds, ['song']);
    return [persisted];
  }
}

void main() {
  test(
    'heart changes immediately and per-track writes remain ordered',
    () async {
      final native = _MembershipApi();
      RustLib.initMock(api: native);
      final backend = BackendController()
        ..session = const api.Session(profileId: 'p', sessionId: 's');
      addTearDown(() {
        backend.dispose();
        RustLib.dispose();
      });

      final first = Completer<bool>();
      final second = Completer<bool>();
      var secondStarted = false;
      final originalRevision = backend.favoriteRevision.value;
      final firstWrite = backend.updateFavoriteOptimistically(
        'song',
        true,
        () => first.future,
      );
      expect(backend.favoriteRevision.value, greaterThan(originalRevision));
      expect(await backend.isFavorite('song'), isTrue);
      expect(native.reads, 0);

      final secondWrite = backend.updateFavoriteOptimistically(
        'song',
        false,
        () {
          secondStarted = true;
          return second.future;
        },
      );
      expect(await backend.isFavorite('song'), isFalse);
      expect(secondStarted, isFalse);
      native.persisted = true;
      first.complete(true);
      await firstWrite;
      await Future<void>.delayed(Duration.zero);
      expect(secondStarted, isTrue);
      expect(await backend.isFavorite('song'), isFalse);
      native.persisted = false;
      second.complete(true);
      await secondWrite;
      expect(await backend.isFavorite('song'), isFalse);
      expect(
        native.reads,
        0,
        reason: 'a committed heart is cached immediately',
      );
    },
  );

  test(
    'failed heart write restores indexed membership and other profile is safe',
    () async {
      final native = _MembershipApi();
      RustLib.initMock(api: native);
      final backend = BackendController()
        ..session = const api.Session(profileId: 'p', sessionId: 's');
      addTearDown(() {
        backend.dispose();
        RustLib.dispose();
      });

      final failed = Completer<bool>();
      final attempt = backend.updateFavoriteOptimistically(
        'song',
        true,
        () => failed.future,
      );
      expect(await backend.isFavorite('song'), isTrue);
      failed.complete(false);
      await attempt;
      expect(await backend.isFavorite('song'), isFalse);
      expect(native.reads, 1);

      final slow = Completer<bool>();
      final old = backend.updateFavoriteOptimistically(
        'song',
        true,
        () => slow.future,
      );
      backend.session = const api.Session(profileId: 'other', sessionId: 'new');
      expect(await backend.isFavorite('song'), isFalse);
      slow.complete(true);
      await old;
      expect(await backend.isFavorite('song'), isFalse);
    },
  );
}
