import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora/features/imports/import_drop_paths.dart';

void main() {
  test('desktop drop accepts supported files in nested folders once', () async {
    final root = await Directory.systemTemp.createTemp('kiyora-drop-');
    addTearDown(() => root.delete(recursive: true));
    final nested = await Directory('${root.path}/nested').create();
    final track = await File('${nested.path}/My track.OPUS').create();
    await File('${root.path}/skip.txt').create();
    await Link('${root.path}/alias.flac').create(track.path);
    await Link('${nested.path}/back').create(root.path);
    expect(
      await importDropPaths([
        root.path,
        track.path,
        'https://example.com/song.mp3',
        '${root.path}/missing.mp3',
      ]),
      [track.path],
    );
  }, skip: !Platform.isLinux);

  test(
    'an oversized drop is rejected instead of partially importing it',
    () async {
      final paths = List.filled(20001, 'relative.mp3');
      await expectLater(importDropPaths(paths), throwsFormatException);
    },
  );
}
