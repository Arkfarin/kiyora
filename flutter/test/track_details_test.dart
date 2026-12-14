import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:kiyora/core/bridge/generated/api/content.dart' as content;
import 'package:kiyora/core/state/backend_controller.dart';
import 'package:kiyora/core/theme/kiyora_theme.dart';
import 'package:kiyora/features/library/track_details.dart';

content.TrackDetail _detail({bool complete = true}) => content.TrackDetail(
  id: 'track-1',
  revision: 'rev-1',
  sources: [
    content.Source(
      id: 'source-1',
      sizeBytes: complete ? BigInt.from(7340032) : null,
    ),
  ],
  metadata: content.Metadata(
    title: 'Test Track',
    artist: 'Test Artist',
    album: complete ? 'Test Album' : '',
    albumArtist: '',
    durationMs: complete ? BigInt.from(220000) : BigInt.zero,
    year: complete ? 2024 : 0,
    genre: '',
    trackNumber: 0,
    trackTotal: complete ? 12 : 0,
    discNumber: 0,
    bitrate: complete ? 320 : 0,
    codec: complete ? 'MP3' : '',
    composer: '',
    comment: '',
    copyright: '',
    publisher: complete ? 'Independent' : '',
    language: complete ? 'ky' : '',
  ),
);

void main() {
  test('details expose only metadata that the projection actually knows', () {
    final values = Map.fromEntries(
      knownTrackFields(_detail(complete: false))
          .map((field) => MapEntry(field.$1, field.$2)),
    );
    expect(values['Исполнитель'], 'Test Artist');
    expect(values.keys, isNot(contains('Размер файла')));
    expect(values.keys, isNot(contains('Частота дискретизации')));
    expect(values.keys, isNot(contains('Год выпуска')));
    expect(values.keys, isNot(contains('Количество прослушиваний')));
  });

  test('track details expose release metadata when the backend has it', () {
    final values = Map.fromEntries(
      knownTrackFields(_detail()).map((field) => MapEntry(field.$1, field.$2)),
    );
    expect(values['Всего композиций на диске'], '12');
    expect(values['Издатель'], 'Independent');
    expect(values['Язык'], 'ky');
    expect(values.keys, isNot(contains('Кодировщик')));
  });

  testWidgets(
    'technical fields are shown with real values in a separate section',
    (tester) async {
      final backend = BackendController();
      await tester.pumpWidget(
        MaterialApp(
          theme: kiyoraTheme(Brightness.dark),
          home: Scaffold(
            body: SingleChildScrollView(
              child: TrackDetails(
                backend: backend,
                track: _detail(),
                showArtwork: false,
              ),
            ),
          ),
        ),
      );
      expect(find.text('Test Track'), findsOneWidget);
      expect(find.text('Аудиофайл'), findsOneWidget);
      expect(find.text('320 кбит/с'), findsOneWidget);
      expect(find.text('7.0 МиБ'), findsOneWidget);
      expect(find.text('3:40'), findsOneWidget);
      expect(find.text('Количество каналов'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      backend.dispose();
    },
  );
}
