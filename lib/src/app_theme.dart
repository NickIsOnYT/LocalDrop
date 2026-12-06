import 'package:material_ui/material_ui.dart';

ThemeData localDropTheme() {
  const background = Color(0xFF111315);
  const surface = Color(0xFF1A1D20);
  const accent = Color(0xFFB7E27A);

  return ThemeData(
    brightness: Brightness.dark,
    scaffoldBackgroundColor: background,
    colorScheme: const ColorScheme.dark(
      primary: accent,
      onPrimary: Color(0xFF17200F),
      surface: surface,
      onSurface: Color(0xFFE9ECE8),
      secondary: accent,
      error: Color(0xFFFF8B80),
    ),
    dividerColor: const Color(0xFF303438),
    useMaterial3: true,
    fontFamily: 'Segoe UI',
    appBarTheme: const AppBarTheme(
      backgroundColor: background,
      surfaceTintColor: Colors.transparent,
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: const Size(0, 48),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(0, 44),
        foregroundColor: const Color(0xFFE9ECE8),
        side: const BorderSide(color: Color(0xFF3B4146)),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
    ),
    cardTheme: CardThemeData(
      color: surface,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: const BorderSide(color: Color(0xFF303438)),
      ),
    ),
    snackBarTheme: const SnackBarThemeData(
      backgroundColor: Color(0xFF1A1D20),
      contentTextStyle: TextStyle(color: Color(0xFFFFFFFF)),
      actionTextColor: accent,
      behavior: SnackBarBehavior.floating,
      elevation: 4,
    ),
  );
}
