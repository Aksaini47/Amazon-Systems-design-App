import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'rf_colors.dart';

/// Status/navigation bar styling for the dark-grey canvas: transparent status
/// bar with light icons, navigation bar in the app background colour.
const SystemUiOverlayStyle rfSystemUiStyle = SystemUiOverlayStyle(
  statusBarColor: Colors.transparent,
  statusBarIconBrightness: Brightness.light,
  statusBarBrightness: Brightness.dark,
  systemNavigationBarColor: RfColors.bg,
  systemNavigationBarIconBrightness: Brightness.light,
  systemNavigationBarDividerColor: Colors.transparent,
);

/// These replace the inherited style as a whole, so they must name the font too:
/// without it they fall back to the phone maker's own one.
const _font = 'Roboto';

/// The one app theme. Dark only (2026-10-10, Sir): a warm dark-grey canvas in
/// the style of the Claude desktop app, terracotta primary, and component
/// themes for every raw Material widget the screens still use (Switch,
/// SnackBar, TabBar, popup menu, pickers...) so those match without
/// per-call-site styling. Dialogs, fields and snackbars take their whole look
/// from here: do not restyle them on a screen.
ThemeData buildRfTheme() {
  const scheme = ColorScheme(
    brightness: Brightness.dark,
    primary: RfColors.action,
    onPrimary: Colors.white,
    primaryContainer: RfColors.actionDeep,
    onPrimaryContainer: Colors.white,
    secondary: RfColors.pkAccent,
    onSecondary: Colors.white,
    tertiary: RfColors.successLight,
    onTertiary: RfColors.bg,
    error: RfColors.error,
    onError: Colors.white,
    surface: RfColors.card,
    onSurface: RfColors.textPrimary,
    onSurfaceVariant: RfColors.textSecondary,
    outline: RfColors.border,
    outlineVariant: RfColors.borderSubtle,
    surfaceContainerHighest: RfColors.surface,
    surfaceTint: Colors.transparent,
    shadow: Colors.black,
  );

  const hairline = RfColors.hairline;

  OutlineInputBorder field(Color color, [double width = 1]) => OutlineInputBorder(
        borderRadius: BorderRadius.circular(RfRadius.card),
        borderSide: BorderSide(color: color, width: width),
      );

  return ThemeData(
    colorScheme: scheme,
    useMaterial3: true,
    brightness: Brightness.dark,
    scaffoldBackgroundColor: RfColors.bg,
    canvasColor: RfColors.bg,
    splashColor: Colors.white.withValues(alpha: 0.06),
    highlightColor: Colors.white.withValues(alpha: 0.04),
    textTheme: const TextTheme(
      titleLarge: RfType.title,
      titleMedium: RfType.heading,
      labelLarge: RfType.label,
      bodyMedium: RfType.body,
      bodySmall: RfType.caption,
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: RfColors.card,
      elevation: 0,
      barrierColor: Colors.black.withValues(alpha: 0.62),
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      actionsPadding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(RfRadius.sheet),
        side: const BorderSide(color: hairline),
      ),
      titleTextStyle: const TextStyle(fontFamily: _font, color: RfColors.textPrimary, fontSize: 18, fontWeight: FontWeight.w700, height: 1.25),
      contentTextStyle: const TextStyle(fontFamily: _font, color: RfColors.textSecondary, fontSize: 14, height: 1.45),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: RfColors.surface,
      behavior: SnackBarBehavior.floating,
      elevation: 2,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(RfRadius.card + 2),
        side: const BorderSide(color: hairline),
      ),
      contentTextStyle: const TextStyle(fontFamily: _font, color: RfColors.textPrimary, fontSize: 14, height: 1.35),
      actionTextColor: RfColors.action,
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: RfColors.card,
      modalBackgroundColor: RfColors.card,
      modalBarrierColor: Colors.black.withValues(alpha: 0.62),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(RfRadius.sheet)),
      ),
    ),
    cardTheme: CardThemeData(
      color: RfColors.card,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(RfRadius.card),
        side: const BorderSide(color: hairline),
      ),
    ),
    dividerTheme: DividerThemeData(color: Colors.white.withValues(alpha: 0.08), thickness: 1),
    appBarTheme: AppBarTheme(
      backgroundColor: Colors.transparent,
      foregroundColor: RfColors.textPrimary,
      elevation: 0,
      scrolledUnderElevation: 0,
      systemOverlayStyle: rfSystemUiStyle,
      shape: Border(bottom: BorderSide(color: Colors.white.withValues(alpha: 0.08))),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.all(Colors.white),
      trackColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected)
            ? RfColors.success
            : Colors.white.withValues(alpha: 0.16),
      ),
      trackOutlineColor: WidgetStateProperty.all(Colors.transparent),
    ),
    tabBarTheme: const TabBarThemeData(
      indicatorColor: RfColors.action,
      labelColor: RfColors.textPrimary,
      labelStyle: TextStyle(fontFamily: _font, fontSize: 14, fontWeight: FontWeight.w600),
      unselectedLabelColor: RfColors.textSecondary,
      unselectedLabelStyle: TextStyle(fontFamily: _font, fontSize: 14, fontWeight: FontWeight.w500),
      dividerColor: Colors.transparent,
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: RfColors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(RfRadius.card + 2),
        side: const BorderSide(color: hairline),
      ),
      textStyle: const TextStyle(fontFamily: _font, color: RfColors.textPrimary, fontSize: 14),
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(
      color: RfColors.action,
      linearTrackColor: Colors.white.withValues(alpha: 0.12),
    ),
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: RfColors.action,
      selectionColor: RfColors.action.withValues(alpha: 0.35),
      selectionHandleColor: RfColors.action,
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: Colors.black.withValues(alpha: 0.18),
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
      labelStyle: const TextStyle(color: RfColors.textSecondary),
      hintStyle: const TextStyle(color: RfColors.textMuted),
      errorStyle: const TextStyle(color: RfColors.errorText, fontSize: 12),
      errorMaxLines: 2,
      border: field(hairline),
      enabledBorder: field(hairline),
      disabledBorder: field(hairline),
      focusedBorder: field(RfColors.action, 1.5),
      errorBorder: field(RfColors.error),
      focusedErrorBorder: field(RfColors.error, 1.5),
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: RfColors.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: hairline),
      ),
      textStyle: const TextStyle(fontFamily: _font, color: RfColors.textPrimary, fontSize: 12),
    ),
    scrollbarTheme: ScrollbarThemeData(
      thumbColor: WidgetStateProperty.all(Colors.white.withValues(alpha: 0.25)),
    ),
    datePickerTheme: const DatePickerThemeData(backgroundColor: RfColors.surface),
    timePickerTheme: const TimePickerThemeData(backgroundColor: RfColors.surface),
  );
}
