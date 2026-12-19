import 'package:material_ui/material_ui.dart';

/// Burrow's palette: a slate header bar, light panels and a moss-green
/// "connected" accent. Flat, desktop-style controls in Segoe UI.
abstract final class BurrowColors {
  static const slate = Color(0xFF262B33);
  static const slateLight = Color(0xFF353B45);
  static const moss = Color(0xFF3F9B63);
  static const mossDark = Color(0xFF2F7A4C);
  static const panel = Color(0xFFF3F4F6);
  static const card = Colors.white;
  static const line = Color(0xFFE2E5E9);
  static const text = Color(0xFF1F2329);
  static const muted = Color(0xFF6B7380);
  static const danger = Color(0xFFC6352B);
  static const amber = Color(0xFFD08A10);
}

ThemeData buildTheme(Brightness brightness) {
  final scheme = ColorScheme.fromSeed(
    seedColor: BurrowColors.moss,
    brightness: Brightness.light,
    primary: BurrowColors.moss,
    onPrimary: Colors.white,
    surface: BurrowColors.panel,
    onSurface: BurrowColors.text,
    outline: BurrowColors.muted,
    outlineVariant: BurrowColors.line,
    error: BurrowColors.danger,
  );
  final radius = BorderRadius.circular(6);
  final base = ThemeData(
    colorScheme: scheme,
    useMaterial3: true,
    fontFamily: 'Segoe UI',
    fontFamilyFallback: const ['Segoe UI Variable', 'Arial'],
    scaffoldBackgroundColor: BurrowColors.panel,
    splashFactory: NoSplash.splashFactory,
    highlightColor: Colors.black.withValues(alpha: 0.04),
    hoverColor: Colors.black.withValues(alpha: 0.03),
    visualDensity: VisualDensity.compact,
  );
  return base.copyWith(
    textTheme: base.textTheme.apply(
      bodyColor: BurrowColors.text,
      displayColor: BurrowColors.text,
    ),
    appBarTheme: const AppBarTheme(
      backgroundColor: BurrowColors.slate,
      foregroundColor: Colors.white,
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: true,
      titleTextStyle: TextStyle(
        fontFamily: 'Segoe UI',
        fontSize: 16,
        fontWeight: FontWeight.w600,
        color: Colors.white,
      ),
      toolbarHeight: 52,
    ),
    cardTheme: CardThemeData(
      elevation: 0,
      margin: EdgeInsets.zero,
      color: BurrowColors.card,
      shape: RoundedRectangleBorder(
        borderRadius: radius,
        side: const BorderSide(color: BurrowColors.line),
      ),
    ),
    dividerTheme: const DividerThemeData(
      color: BurrowColors.line,
      thickness: 1,
      space: 1,
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: Colors.white,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      titleTextStyle: const TextStyle(
        fontFamily: 'Segoe UI',
        fontSize: 18,
        fontWeight: FontWeight.w600,
        color: BurrowColors.text,
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      isDense: true,
      filled: true,
      fillColor: Colors.white,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
      border: OutlineInputBorder(
        borderRadius: radius,
        borderSide: const BorderSide(color: BurrowColors.line),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: radius,
        borderSide: const BorderSide(color: BurrowColors.line),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: radius,
        borderSide: const BorderSide(color: BurrowColors.moss, width: 1.5),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: BurrowColors.moss,
        foregroundColor: Colors.white,
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
        shape: RoundedRectangleBorder(borderRadius: radius),
        textStyle: const TextStyle(
          fontFamily: 'Segoe UI',
          fontWeight: FontWeight.w600,
          fontSize: 14,
        ),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: BurrowColors.text,
        side: const BorderSide(color: BurrowColors.line),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        shape: RoundedRectangleBorder(borderRadius: radius),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: BurrowColors.mossDark,
        shape: RoundedRectangleBorder(borderRadius: radius),
      ),
    ),
    checkboxTheme: CheckboxThemeData(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(3)),
    ),
    snackBarTheme: const SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: BurrowColors.slate,
    ),
  );
}
