import 'package:material_ui/material_ui.dart';

/// Density is selected by the host input/platform preference, while layout
/// decisions always use the actual available width.
@immutable
class ObsidianDensity extends ThemeExtension<ObsidianDensity> {
  const ObsidianDensity({
    required this.pageInset,
    required this.rowHeight,
    required this.controlHeight,
  });
  static const android = ObsidianDensity(
    pageInset: 16,
    rowHeight: 64,
    controlHeight: 48,
  );
  static const linux = ObsidianDensity(
    pageInset: 24,
    rowHeight: 56,
    controlHeight: 44,
  );
  final double pageInset, rowHeight, controlHeight;
  static ObsidianDensity of(BuildContext context) =>
      Theme.of(context).extension<ObsidianDensity>() ??
      (Theme.of(context).platform == TargetPlatform.linux ? linux : android);
  @override
  ObsidianDensity copyWith({
    double? pageInset,
    double? rowHeight,
    double? controlHeight,
  }) => ObsidianDensity(
    pageInset: pageInset ?? this.pageInset,
    rowHeight: rowHeight ?? this.rowHeight,
    controlHeight: controlHeight ?? this.controlHeight,
  );
  @override
  ObsidianDensity lerp(ObsidianDensity? other, double t) =>
      t < .5 || other == null ? this : other;
}
