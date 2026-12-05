import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// The single source of Kiyora's Midnight Blue visual language. Album artwork
/// is never tinted with these colours.
@immutable
class KiyoraColors extends ThemeExtension<KiyoraColors> {
  const KiyoraColors({
    required this.canvas,
    required this.panel,
    required this.raised,
    required this.hover,
    required this.border,
    required this.secondary,
    required this.muted,
    required this.success,
    required this.warning,
  });

  static const accent = Color(0xFF3B82F6);
  static const accentHover = Color(0xFF60A5FA);
  static const accentPressed = Color(0xFF2563EB);
  static const danger = Color(0xFFF87171);

  final Color canvas;
  final Color panel;
  final Color raised;
  final Color hover;
  final Color border;
  final Color secondary;
  final Color muted;
  final Color success;
  final Color warning;

  static const dark = KiyoraColors(
    canvas: Color(0xFF080D18),
    panel: Color(0xFF101827),
    raised: Color(0xFF19263B),
    hover: Color(0xFF22314A),
    border: Color(0xFF24334A),
    secondary: Color(0xFF82B1FF),
    muted: Color(0xFF64748B),
    success: Color(0xFF34D399),
    warning: Color(0xFFFBBF24),
  );

  static const light = KiyoraColors(
    canvas: Color(0xFFF2F6FF),
    panel: Color(0xFFFFFFFF),
    raised: Color(0xFFE6EDF9),
    hover: Color(0xFFDCE7F8),
    border: Color(0xFFCBD8EB),
    secondary: Color(0xFF1D4ED8),
    muted: Color(0xFF596B86),
    success: Color(0xFF047857),
    warning: Color(0xFF92400E),
  );

  @override
  KiyoraColors copyWith({
    Color? canvas,
    Color? panel,
    Color? raised,
    Color? hover,
    Color? border,
    Color? secondary,
    Color? muted,
    Color? success,
    Color? warning,
  }) => KiyoraColors(
    canvas: canvas ?? this.canvas,
    panel: panel ?? this.panel,
    raised: raised ?? this.raised,
    hover: hover ?? this.hover,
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
          panel: Color.lerp(panel, other.panel, t)!,
          raised: Color.lerp(raised, other.raised, t)!,
          hover: Color.lerp(hover, other.hover, t)!,
          border: Color.lerp(border, other.border, t)!,
          secondary: Color.lerp(secondary, other.secondary, t)!,
          muted: Color.lerp(muted, other.muted, t)!,
          success: Color.lerp(success, other.success, t)!,
          warning: Color.lerp(warning, other.warning, t)!,
        );
}

/// Spacing and shape are shared by the shell, onboarding and settings.
abstract final class KiyoraMetrics {
  static const spacing = 8.0;
  static const compact = 4.0;
  static const section = 24.0;
  static const controlRadius = 10.0;
  static const surfaceRadius = 14.0;
  static const overlayRadius = 18.0;
  static const fast = Duration(milliseconds: 120);
  static const transition = Duration(milliseconds: 200);
}

ThemeData kiyoraTheme(Brightness brightness) {
  final isDark = brightness == Brightness.dark;
  final tokens = isDark ? KiyoraColors.dark : KiyoraColors.light;
  final primary = isDark ? KiyoraColors.accent : const Color(0xFF1D4ED8);
  final onSurface = isDark ? const Color(0xFFF1F5FF) : const Color(0xFF142238);
  final secondaryText = isDark
      ? const Color(0xFF94A3B8)
      : const Color(0xFF4B607D);
  final scheme =
      ColorScheme.fromSeed(
        seedColor: KiyoraColors.accent,
        brightness: brightness,
      ).copyWith(
        primary: primary,
        onPrimary: Colors.white,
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
        surfaceContainerLow: tokens.panel,
        surfaceContainer: tokens.raised,
        surfaceContainerHigh: tokens.hover,
        surfaceContainerHighest: tokens.hover,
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
    extensions: [tokens],
    splashFactory: InkRipple.splashFactory,
    visualDensity: VisualDensity.standard,
    typography: Typography.material2021(platform: TargetPlatform.android),
    textTheme: TextTheme(
      headlineLarge: TextStyle(color: onSurface, fontWeight: FontWeight.w800),
      headlineMedium: TextStyle(color: onSurface, fontWeight: FontWeight.w700),
      headlineSmall: TextStyle(color: onSurface, fontWeight: FontWeight.w700),
      titleLarge: TextStyle(color: onSurface, fontWeight: FontWeight.w700),
      titleMedium: TextStyle(color: onSurface, fontWeight: FontWeight.w600),
      bodyLarge: TextStyle(color: onSurface),
      bodyMedium: TextStyle(color: onSurface),
      bodySmall: TextStyle(color: secondaryText),
      labelMedium: TextStyle(color: secondaryText),
    ),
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
      height: 72,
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
      color: tokens.panel,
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
        borderRadius: BorderRadius.circular(KiyoraMetrics.overlayRadius),
      ),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: tokens.raised,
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
      selectedColor: tokens.hover,
      side: BorderSide(color: tokens.border),
      shape: controlShape,
      labelStyle: TextStyle(color: onSurface),
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(
      color: primary,
      linearTrackColor: tokens.raised,
      circularTrackColor: tokens.raised,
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
        foregroundColor: Colors.white,
        disabledBackgroundColor: tokens.raised,
        disabledForegroundColor: secondaryText,
        shape: controlShape,
        minimumSize: const Size(48, 44),
        padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 13),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: onSurface,
        side: BorderSide(color: tokens.border),
        shape: controlShape,
        minimumSize: const Size(48, 44),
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
