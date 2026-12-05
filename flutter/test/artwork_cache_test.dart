import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api/auth.dart' as auth;
import 'package:kiyora/core/bridge/generated/api/content.dart' as content;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/widgets/artwork.dart';

import 'backend_controller_test.dart' show TestApi, TestOperation;

class ArtworkApi extends TestApi {
  final requests =
      <
        (String, String, int, auth.Operation, Completer<content.ArtworkPath?>)
      >[];

  @override
  Future<auth.Operation> crateApiAuthOperationNew() async => TestOperation();

  @override
  Future<content.ArtworkPath?> crateApiContentArtworkPath({
    required String sessionId,
    required String trackId,
    required int side,
    required auth.Operation operation,
  }) {
    final reply = Completer<content.ArtworkPath?>();
    requests.add((sessionId, trackId, side, operation, reply));
    return reply.future;
  }
}

late Directory imageDirectory;

content.ArtworkPath cover(String digest, {int side = 64}) {
  final file = File('${imageDirectory.path}/$digest-$side.png');
  file.writeAsBytesSync(
    base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=',
    ),
  );
  return content.ArtworkPath(
    path: file.path,
    mimeType: 'image/png',
    digest: digest,
    side: side,
  );
}

void main() {
  late ArtworkApi native;
  setUp(() {
    imageDirectory = Directory.systemTemp.createTempSync(
      'kiyora-ui-cover-test-',
    );
    native = ArtworkApi();
    RustLib.initMock(api: native);
  });
  tearDown(() {
    RustLib.dispose();
    imageDirectory.deleteSync(recursive: true);
  });

  Widget art(String session, String track, String digest) => MusicArtwork(
    key: ValueKey(track),
    sessionId: session,
    trackId: track,
    digest: digest,
  );
  Widget view(List<Widget> children) => MaterialApp(
    home: Scaffold(body: Row(children: children)),
  );

  testWidgets('shared cover read survives one surface leaving and is reused', (
    tester,
  ) async {
    await tester.pumpWidget(
      view([
        art('cache-session', 'track-1', 'digest'),
        art('cache-session', 'track-2', 'digest'),
      ]),
    );
    await tester.pump();
    expect(native.requests, hasLength(1));
    final request = native.requests.single;
    await tester.pumpWidget(view([art('cache-session', 'track-2', 'digest')]));
    expect((request.$4 as TestOperation).cancelled, isFalse);
    request.$5.complete(cover('digest', side: request.$3));
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget);
    final provider = tester.widget<Image>(find.byType(Image)).image;
    await tester.pumpWidget(view([]));
    await tester.pumpWidget(view([art('cache-session', 'track-3', 'digest')]));
    await tester.pumpAndSettle();
    expect(native.requests, hasLength(1));
    expect(tester.widget<Image>(find.byType(Image)).image, provider);
    await tester.pumpWidget(view([art('other-session', 'track-3', 'digest')]));
    await tester.pump();
    expect(native.requests, hasLength(2));
    native.requests.last.$5.complete(null);
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('abandoned and mismatched cover replies are not cached', (
    tester,
  ) async {
    await tester.pumpWidget(
      view([art('abandon-session', 'track', 'expected')]),
    );
    await tester.pump();
    final old = native.requests.single;
    await tester.pumpWidget(view([]));
    await tester.pump();
    expect((old.$4 as TestOperation).cancelled, isTrue);
    old.$5.complete(cover('expected', side: old.$3));
    await tester.pumpAndSettle();
    await tester.pumpWidget(
      view([art('abandon-session', 'track', 'expected')]),
    );
    await tester.pump();
    expect(native.requests, hasLength(2));
    native.requests.last.$5.complete(
      cover('unexpected', side: native.requests.last.$3),
    );
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsNothing);
    await tester.pumpWidget(view([]));
    await tester.pumpWidget(
      view([art('abandon-session', 'track', 'expected')]),
    );
    await tester.pump();
    expect(native.requests, hasLength(3));
    native.requests.last.$5.complete(null);
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets(
    'artwork requests are bounded and queued invisible covers cancel',
    (tester) async {
      Widget covers(int count) => view([
        for (var i = 0; i < count; i++)
          art('limit-session', 'track-$i', 'digest-$i'),
      ]);

      await tester.pumpWidget(covers(6));
      await tester.pump();
      expect(native.requests, hasLength(4));
      native.requests.first.$5.complete(
        cover('digest-0', side: native.requests.first.$3),
      );
      await tester.pump();
      await tester.pump();
      expect(native.requests, hasLength(5));

      // Track 5 is still queued; once its row disappears it must never launch
      // a bridge request even when another in-flight cover finishes.
      await tester.pumpWidget(covers(5));
      for (final request in native.requests.skip(1)) {
        request.$5.complete(null);
      }
      await tester.pumpAndSettle();
      expect(native.requests, hasLength(5));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
