import 'package:material_ui/material_ui.dart';

import 'music_data_preferences.dart';

/// Read-only local preferences for optional enrichment panels/sheets.
class MusicDataScope extends InheritedWidget {
  const MusicDataScope({
    super.key,
    required this.preferences,
    this.cacheDirectory,
    required super.child,
  });

  final MusicDataPreferences preferences;
  final String? cacheDirectory;

  static MusicDataScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<MusicDataScope>();

  @override
  bool updateShouldNotify(covariant MusicDataScope oldWidget) =>
      !identical(preferences, oldWidget.preferences) ||
      cacheDirectory != oldWidget.cacheDirectory;
}
