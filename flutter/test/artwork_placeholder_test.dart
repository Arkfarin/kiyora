import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora/core/widgets/artwork.dart';
import 'package:kiyora_ui/kiyora_ui.dart';

void main() {
  test(
    'placeholder identity is deterministic and Cyrillic initials survive',
    () {
      expect(
        ObsidianArtworkPlaceholder.stableSeed('  АЛЬБОМ  '),
        ObsidianArtworkPlaceholder.stableSeed('альбом'),
      );
      expect(
        ObsidianArtworkPlaceholder.stableSeed('альбом'),
        isNot(ObsidianArtworkPlaceholder.stableSeed('другой альбом')),
      );
      expect(ObsidianArtworkPlaceholder.initials('Өмүр Үчүн'), 'ӨҮ');
      expect(ObsidianArtworkPlaceholder.initials('Ңур'), 'ҢУ');
    },
  );

  testWidgets('missing covers for one album share identity across tracks', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Row(
            children: [
              MusicArtwork(
                sessionId: 'test-session',
                trackId: 'track-1',
                album: 'Өмүр Үчүн',
                artist: 'First artist',
              ),
              MusicArtwork(
                sessionId: 'test-session',
                trackId: 'track-2',
                album: 'Өмүр Үчүн',
                artist: 'Second artist',
              ),
            ],
          ),
        ),
      ),
    );

    final placeholders = tester
        .widgetList<ObsidianArtworkPlaceholder>(
          find.byType(ObsidianArtworkPlaceholder),
        )
        .toList();
    expect(placeholders, hasLength(2));
    expect(placeholders.first.identity, placeholders.last.identity);
    expect(find.text('ӨҮ'), findsNWidgets(2));
    expect(find.byIcon(Icons.music_note_rounded), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
