import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiyora/core/theme/kiyora_theme.dart';

void main() {
  test(
    'Midnight Blue tokens remain consistent across application surfaces',
    () {
      final theme = kiyoraTheme(Brightness.dark);
      final tokens = theme.extension<KiyoraColors>()!;
      expect(tokens.canvas, const Color(0xFF080D18));
      expect(tokens.panel, const Color(0xFF101827));
      expect(tokens.raised, const Color(0xFF19263B));
      expect(tokens.hover, const Color(0xFF22314A));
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
