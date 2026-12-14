import 'dart:io';

const importAudioExtensions = [
  'mp3',
  'flac',
  'm4a',
  'ogg',
  'opus',
  'wav',
  'aac',
  'aiff',
  'aif',
  'mp4',
];

/// Expand a Linux desktop drop to local, supported files only. Do not follow
/// symlinks or scan an unbounded directory tree on behalf of a single gesture.
Future<List<String>> importDropPaths(Iterable<String> paths) async {
  const maxEntries = 20000;
  const maxFiles = 1000;
  final files = <String>{};
  var visited = 0;

  void count() {
    if (++visited > maxEntries) {
      throw const FormatException('Слишком большая папка для одного импорта.');
    }
  }

  void add(String path) {
    final name = path.substring(path.lastIndexOf('/') + 1);
    final dot = name.lastIndexOf('.');
    if (dot < 0 ||
        !importAudioExtensions.contains(
          name.substring(dot + 1).toLowerCase(),
        )) {
      return;
    }
    files.add(path);
    if (files.length > maxFiles) {
      throw const FormatException(
        'За раз можно перетащить до 1000 аудиофайлов.',
      );
    }
  }

  for (final path in paths) {
    count();
    if (!path.startsWith('/') || path.contains('\x00')) continue;
    switch (await FileSystemEntity.type(path, followLinks: false)) {
      case FileSystemEntityType.file:
        add(path);
      case FileSystemEntityType.directory:
        await for (final entry in Directory(
          path,
        ).list(recursive: true, followLinks: false)) {
          count();
          if (entry is File) add(entry.path);
        }
    }
  }
  return files.toList();
}
