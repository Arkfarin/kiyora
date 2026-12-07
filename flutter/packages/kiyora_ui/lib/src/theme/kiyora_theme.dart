import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'kiyora_motion.dart';
import 'obsidian_density.dart';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;

/// Obsidian Blue surfaces. Album artwork retains its original colours.
@immutable
class KiyoraColors extends ThemeExtension<KiyoraColors> {
  /// Component tests may supply a plain Material theme. Keep a deterministic
  /// fallback while the app itself installs the extension in [kiyoraTheme].
  static KiyoraColors of(BuildContext context) =>
      Theme.of(context).extension<KiyoraColors>() ??
      (Theme.of(context).brightness == Brightness.dark ? dark : light);

  const KiyoraColors({
    required this.canvas,
    required this.background,
    required this.panel,
    required this.raised,
    required this.card,
    required this.hover,
    required this.pressed,
    required this.border,
    required this.secondary,
    required this.muted,
    required this.success,
    required this.warning,
  });

  static const accent = Color(0xFF3B82F6);
  static const accentHover = Color(0xFF82AFFF);
  static const accentPressed = Color(0xFF2563EB);
  static const danger = Color(0xFFF87171);

  final Color background;
  final Color canvas;
  final Color panel;
  final Color raised;
  final Color card;
  final Color hover;
  final Color pressed;
  final Color border;
  final Color secondary;
  final Color muted;
  final Color success;
  final Color warning;

  static const dark = KiyoraColors(
    canvas: Color(0xFF000000),
    background: Color(0xFF0D0D10),
    panel: Color(0xFF15151A),
    raised: Color(0xFF1B1C22),
    card: Color(0xFF22232A),
    hover: Color(0xFF2B2D35),
    pressed: Color(0xFF353741),
    border: Color(0xFF30323B),
    secondary: Color(0xFFB3B3BB),
    muted: Color(0xFF93939E),
    success: Color(0xFF34D399),
    warning: Color(0xFFFBBF24),
  );

  static const light = KiyoraColors(
    canvas: Color(0xFFF5F5F7),
    background: Color(0xFFF0F0F3),
    panel: Color(0xFFFFFFFF),
    raised: Color(0xFFEBEBEF),
    card: Color(0xFFE4E5EA),
    hover: Color(0xFFDADCE3),
    pressed: Color(0xFFD0D2DA),
    border: Color(0xFFC4C6CF),
    secondary: Color(0xFF535561),
    muted: Color(0xFF555763),
    success: Color(0xFF047857),
    warning: Color(0xFF92400E),
  );

  @override
  KiyoraColors copyWith({
    Color? canvas,
    Color? background,
    Color? panel,
    Color? raised,
    Color? card,
    Color? hover,
    Color? pressed,
    Color? border,
    Color? secondary,
    Color? muted,
    Color? success,
    Color? warning,
  }) => KiyoraColors(
    canvas: canvas ?? this.canvas,
    background: background ?? this.background,
    panel: panel ?? this.panel,
    raised: raised ?? this.raised,
    card: card ?? this.card,
    hover: hover ?? this.hover,
    pressed: pressed ?? this.pressed,
    border: border ?? this.border,
    secondary: secondary ?? this.secondary,
    muted: muted ?? this.muted,
    success: success ?? this.success,
    warning: warning ?? this.warning,
  );

  @override
  KiyoraColors lerp(KiyoraColors? other, double t) => other == null
      ? this
      : KiyoraColors(
          canvas: Color.lerp(canvas, other.canvas, t)!,
          background: Color.lerp(background, other.background, t)!,
          panel: Color.lerp(panel, other.panel, t)!,
          raised: Color.lerp(raised, other.raised, t)!,
          card: Color.lerp(card, other.card, t)!,
          hover: Color.lerp(hover, other.hover, t)!,
          pressed: Color.lerp(pressed, other.pressed, t)!,
          border: Color.lerp(border, other.border, t)!,
          secondary: Color.lerp(secondary, other.secondary, t)!,
          muted: Color.lerp(muted, other.muted, t)!,
          success: Color.lerp(success, other.success, t)!,
          warning: Color.lerp(warning, other.warning, t)!,
        );
}

/// Shared geometry for Obsidian Android and Linux layouts.
abstract final class KiyoraMetrics {
  static const space4 = 4.0;
  static const space8 = 8.0;
  static const space12 = 12.0;
  static const space16 = 16.0;
  static const space20 = 20.0;
  static const space24 = 24.0;
  static const space32 = 32.0;
  static const space40 = 40.0;
  static const space48 = 48.0;
  static const spacing = space8;
  static const compact = space4;
  static const section = space24;
  static const controlRadius = 12.0;
  static const surfaceRadius = 16.0;
  static const overlayRadius = 24.0;
  static const smallRadius = 8.0;
  static const sheetRadius = 28.0;
  static const iconSmall = 16.0;
  static const iconNormal = 20.0;
  static const iconLarge = 24.0;
  static const trackRowHeight = 56.0;
  static const playlistRowHeight = 64.0;
  static const artworkSmall = 40.0;
  static const artworkRow = 48.0;
  static const artworkGridMobile = 128.0;
  static const artworkGridDesktop = 160.0;
  static const interactiveTarget = 48.0;
  static const compactControlHeight = 36.0;
  static const inputHeight = 48.0;
  static const desktopTopBarHeight = 64.0;
  static const desktopPlayerHeight = 80.0;
  static const mobileMiniPlayerHeight = 64.0;
  static const sidebarCompactWidth = 72.0;
  static const sidebarDefaultWidth = 280.0;
  static const contextDefaultWidth = 320.0;
  static const mobileBreakpoint = 700.0;
  static const compactDesktopBreakpoint = 1040.0;
  static const contextPanelBreakpoint = 1184.0;
  static const press = Duration(milliseconds: 90);
  static const fast = Duration(milliseconds: 120);
  static const transition = Duration(milliseconds: 200);
  static const motionCurve = Curves.easeOutCubic;
}

/// Semantic text scale. Do not guess typography separately in each screen:
/// use Theme.of(context).textTheme and the role-specific sizes below.
abstract final class KiyoraTypography {
  static const headlineLarge = 32.0;
  static const headlineMedium = 28.0;
  static const headlineSmall = 24.0;
  static const titleLarge = 22.0;
  static const titleMedium = 16.0;
  static const bodyLarge = 16.0;
  static const bodyMedium = 14.0;
  static const bodySmall = 12.0;
  static const labelMedium = 12.0;
  static const headingLineHeight = 1.2;
  static const bodyLineHeight = 1.4;
}

ThemeData kiyoraTheme(
  Brightness brightness, {
  KiyoraMotionIntensity motion = KiyoraMotionIntensity.standard,
  TargetPlatform? platform,
}) {
  final isDark = brightness == Brightness.dark;
  final target = platform ?? defaultTargetPlatform;
  final tokens = isDark ? KiyoraColors.dark : KiyoraColors.light;
  final primary = isDark ? KiyoraColors.accent : const Color(0xFF1D4ED8);
  final onSurface = isDark ? const Color(0xFFF5F5F7) : const Color(0xFF171820);
  final secondaryText = isDark
      ? const Color(0xFFB3B3BB)
      : const Color(0xFF535561);
  final scheme =
      ColorScheme.fromSeed(
        seedColor: KiyoraColors.accent,
        brightness: brightness,
      ).copyWith(
        primary: primary,
        onPrimary: isDark ? const Color(0xFF080D18) : Colors.white,
        primaryContainer: tokens.raised,
        onPrimaryContainer: onSurface,
        secondary: tokens.secondary,
        onSecondary: tokens.canvas,
        surface: tokens.panel,
        onSurface: onSurface,
        onSurfaceVariant: secondaryText,
        outline: tokens.border,
        outlineVariant: tokens.border,
        surfaceContainerLowest: tokens.canvas,
        surfaceContainerLow: tokens.background,
        surfaceContainer: tokens.raised,
        surfaceContainerHigh: tokens.hover,
        surfaceContainerHighest: tokens.card,
        error: isDark ? KiyoraColors.danger : const Color(0xFFB42336),
        onError: Colors.white,
      );
  final controlShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(KiyoraMetrics.controlRadius),
  );
  final overlayShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(KiyoraMetrics.overlayRadius),
    side: BorderSide(color: tokens.border),
  );
  return ThemeData(
    useMaterial3: true,
    brightness: brightness,
    colorScheme: scheme,
    scaffoldBackgroundColor: tokens.canvas,
    canvasColor: tokens.canvas,
    dividerColor: tokens.border,
    disabledColor: secondaryText.withValues(alpha: 0.42),
    extensions: [
      tokens,
      KiyoraMotion(motion),
      target == TargetPlatform.linux
          ? ObsidianDensity.linux
          : ObsidianDensity.android,
    ],
    platform: target,
    splashFactory: NoSplash.splashFactory,
    visualDensity: VisualDensity.standard,
    fontFamily: 'packages/kiyora_ui/Noto Sans',
    typography: Typography.material2021(platform: target),
    textTheme: TextTheme(
      headlineLarge: TextStyle(
        color: onSurface,
        fontWeight: FontWeight.w800,
        fontSize: KiyoraTypography.headlineLarge,
        height: KiyoraTypography.headingLineHeight,
      ),
      headlineMedium: TextStyle(
        color: onSurface,
        fontWeight: FontWeight.w700,
        fontSize: KiyoraTypography.headlineMedium,
        height: KiyoraTypography.headingLineHeight,
      ),
      headlineSmall: TextStyle(
        color: onSurface,
        fontWeight: FontWeight.w700,
        fontSize: KiyoraTypography.headlineSmall,
        height: KiyoraTypography.headingLineHeight,
      ),
      titleLarge: TextStyle(
        color: onSurface,
        fontWeight: FontWeight.w700,
        fontSize: KiyoraTypography.titleLarge,
        height: KiyoraTypography.headingLineHeight,
      ),
      titleMedium: TextStyle(
        color: onSurface,
        fontWeight: FontWeight.w600,
        fontSize: KiyoraTypography.titleMedium,
        height: KiyoraTypography.headingLineHeight,
      ),
      bodyLarge: TextStyle(
        color: onSurface,
        fontSize: KiyoraTypography.bodyLarge,
        height: KiyoraTypography.bodyLineHeight,
      ),
      bodyMedium: TextStyle(
        color: onSurface,
        fontSize: KiyoraTypography.bodyMedium,
        height: KiyoraTypography.bodyLineHeight,
      ),
      bodySmall: TextStyle(
        color: secondaryText,
        fontSize: KiyoraTypography.bodySmall,
        height: KiyoraTypography.bodyLineHeight,
      ),
      labelMedium: TextStyle(
        color: secondaryText,
        fontSize: KiyoraTypography.labelMedium,
        height: KiyoraTypography.bodyLineHeight,
      ),
    ).apply(fontFamily: 'packages/kiyora_ui/Noto Sans'),
    appBarTheme: AppBarTheme(
      backgroundColor: tokens.canvas,
      foregroundColor: onSurface,
      scrolledUnderElevation: 0,
      elevation: 0,
      systemOverlayStyle: SystemUiOverlayStyle(
        statusBarColor: tokens.canvas,
        statusBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
        statusBarBrightness: brightness,
        systemNavigationBarColor: tokens.canvas,
        systemNavigationBarIconBrightness: isDark
            ? Brightness.light
            : Brightness.dark,
      ),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: tokens.canvas,
      indicatorColor: tokens.raised,
      height: 64,
      labelTextStyle: WidgetStatePropertyAll(
        TextStyle(color: onSurface, fontSize: 12, fontWeight: FontWeight.w600),
      ),
    ),
    navigationRailTheme: NavigationRailThemeData(
      backgroundColor: tokens.canvas,
      indicatorColor: tokens.raised,
      selectedIconTheme: IconThemeData(color: primary),
    ),
    cardTheme: CardThemeData(
      color: tokens.card,
      elevation: 0,
      shape: overlayShape,
      margin: EdgeInsets.zero,
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: tokens.panel,
      surfaceTintColor: Colors.transparent,
      shape: overlayShape,
      elevation: 12,
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: tokens.panel,
      modalBackgroundColor: tokens.panel,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(KiyoraMetrics.sheetRadius),
      ),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: tokens.card,
      surfaceTintColor: Colors.transparent,
      shape: overlayShape,
      elevation: 8,
    ),
    listTileTheme: ListTileThemeData(
      iconColor: secondaryText,
      textColor: onSurface,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16),
    ),
    chipTheme: ChipThemeData(
      backgroundColor: tokens.raised,
      selectedColor: tokens.pressed,
      side: BorderSide(color: tokens.border),
      shape: controlShape,
      labelStyle: TextStyle(color: onSurface),
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(
      color: primary,
      linearTrackColor: tokens.card,
      circularTrackColor: tokens.card,
    ),
    sliderTheme: SliderThemeData(
      activeTrackColor: primary,
      inactiveTrackColor: tokens.hover,
      trackHeight: 3,
      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: tokens.raised,
      hintStyle: TextStyle(color: secondaryText),
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
      floatingLabelStyle: TextStyle(color: primary),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(KiyoraMetrics.controlRadius),
        borderSide: BorderSide.none,
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(KiyoraMetrics.controlRadius),
        borderSide: BorderSide(color: primary, width: 1.5),
      ),
      errorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(KiyoraMetrics.controlRadius),
        borderSide: BorderSide(color: scheme.error),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: primary,
        foregroundColor: scheme.onPrimary,
        disabledBackgroundColor: tokens.raised,
        disabledForegroundColor: secondaryText,
        shape: controlShape,
        minimumSize: const Size(48, KiyoraMetrics.interactiveTarget),
        padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 13),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: onSurface,
        side: BorderSide(color: tokens.border),
        shape: controlShape,
        minimumSize: const Size(48, KiyoraMetrics.interactiveTarget),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(foregroundColor: tokens.secondary),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: ButtonStyle(
        foregroundColor: WidgetStatePropertyAll(onSurface),
        overlayColor: WidgetStatePropertyAll(primary.withValues(alpha: .12)),
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: tokens.raised,
      contentTextStyle: TextStyle(color: onSurface),
      behavior: SnackBarBehavior.floating,
      shape: controlShape,
      elevation: 4,
    ),
    tooltipTheme: const TooltipThemeData(
      waitDuration: Duration(milliseconds: 500),
    ),
  );
}
