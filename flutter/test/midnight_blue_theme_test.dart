import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora/core/theme/kiyora_theme.dart';

void main() {
  test(
    'Obsidian Blue tokens remain consistent across application surfaces',
    () {
      final theme = kiyoraTheme(Brightness.dark);
      final tokens = theme.extension<KiyoraColors>()!;
      expect(tokens.canvas, const Color(0xFF000000));
      expect(tokens.background, const Color(0xFF0D0D10));
      expect(tokens.panel, const Color(0xFF15151A));
      expect(tokens.raised, const Color(0xFF1B1C22));
      expect(tokens.card, const Color(0xFF22232A));
      expect(tokens.hover, const Color(0xFF2B2D35));
      expect(tokens.pressed, const Color(0xFF353741));
      expect(tokens.border, const Color(0xFF30323B));
      expect(tokens.secondary, const Color(0xFFB3B3BB));
      expect(tokens.muted, const Color(0xFF93939E));
      expect(KiyoraColors.accent, const Color(0xFF3B82F6));
      expect(theme.scaffoldBackgroundColor, tokens.canvas);
      expect(theme.colorScheme.surface, tokens.panel);
      expect(theme.colorScheme.primary, KiyoraColors.accent);
      expect(theme.colorScheme.error, KiyoraColors.danger);
      expect(theme.navigationBarTheme.backgroundColor, tokens.canvas);
      expect(theme.appBarTheme.backgroundColor, tokens.canvas);
    },
  );

  test('light appearance remains supported and legible', () {
    final light = kiyoraTheme(Brightness.light);
    final dark = kiyoraTheme(Brightness.dark);
    expect(light.brightness, Brightness.light);
    expect(light.colorScheme.primary, isNot(dark.colorScheme.primary));
    expect(light.colorScheme.onSurface, isNot(light.colorScheme.surface));
    expect(
      light.extension<KiyoraColors>()!.canvas,
      isNot(dark.extension<KiyoraColors>()!.canvas),
    );
  });
}
