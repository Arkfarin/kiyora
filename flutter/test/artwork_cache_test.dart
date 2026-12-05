import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api/auth.dart' as auth;
import 'package:kiyora/core/bridge/generated/api/content.dart' as content;
import 'package:kiyora/core/bridge/generated/frb_generated.dart';
import 'package:kiyora/core/widgets/artwork.dart';

import 'backend_controller_test.dart' show TestApi, TestOperation;

class ArtworkApi extends TestApi {
  final requests =
      <(String, String, auth.Operation, Completer<content.Artwork?>)>[];

  @override
  Future<auth.Operation> crateApiAuthOperationNew() async => TestOperation();

  @override
  Future<content.Artwork?> crateApiContentArtwork({
    required String sessionId,
    required String trackId,
    required auth.Operation operation,
  }) {
    final reply = Completer<content.Artwork?>();
    requests.add((sessionId, trackId, operation, reply));
    return reply.future;
  }
}

content.Artwork cover(String digest) => content.Artwork(
  mimeType: 'image/png',
  digest: digest,
  bytes: base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=',
  ),
);

void main() {
  late ArtworkApi native;
  setUp(() {
    native = ArtworkApi();
    RustLib.initMock(api: native);
  });
  tearDown(RustLib.dispose);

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
    expect((request.$3 as TestOperation).cancelled, isFalse);
    request.$4.complete(cover('digest'));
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
    native.requests.last.$4.complete(null);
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
    expect((old.$3 as TestOperation).cancelled, isTrue);
    old.$4.complete(cover('expected'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(
      view([art('abandon-session', 'track', 'expected')]),
    );
    await tester.pump();
    expect(native.requests, hasLength(2));
    native.requests.last.$4.complete(cover('unexpected'));
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsNothing);
    await tester.pumpWidget(view([]));
    await tester.pumpWidget(
      view([art('abandon-session', 'track', 'expected')]),
    );
    await tester.pump();
    expect(native.requests, hasLength(3));
    native.requests.last.$4.complete(null);
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
