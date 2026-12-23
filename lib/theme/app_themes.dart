/*
 *     Copyright (C) 2026 Valeri Gokadze
 *
 *     Musify is free software: you can redistribute it and/or modify
 *     it under the terms of the GNU General Public License as published by
 *     the Free Software Foundation, either version 3 of the License, or
 *     (at your option) any later version.
 *
 *     Musify is distributed in the hope that it will be useful,
 *     but WITHOUT ANY WARRANTY; without even the implied warranty of
 *     MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 *     GNU General Public License for more details.
 *
 *     You should have received a copy of the GNU General Public License
 *     along with this program.  If not, see <https://www.gnu.org/licenses/>.
 *
 *
 *     For more information about Musify, including how to contribute,
 *     please visit: https://github.com/gokadzev/Musify
 */

import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/theme/interface_style.dart';
import 'package:musify/theme/music_universe_tokens.dart';

ThemeMode themeMode = getThemeMode(themeModeSetting);
Brightness brightness = getBrightnessFromThemeMode(themeMode);

const _pureBlack = Color(0xFF000000);
const _pureBlackElevated = Color(0xFF0A0A0A);
const _pureBlackContainer = Color(0xFF121212);
const _pureBlackContainerHigh = Color(0xFF1A1A1A);

ColorScheme _withPureBlackSurfaces(ColorScheme scheme) => scheme.copyWith(
  surface: _pureBlack,
  surfaceDim: _pureBlack,
  surfaceContainerLowest: _pureBlack,
  surfaceContainerLow: _pureBlackElevated,
  surfaceContainer: _pureBlackContainer,
  surfaceContainerHigh: _pureBlackContainerHigh,
  surfaceContainerHighest: _pureBlackContainerHigh,
);

Brightness getBrightnessFromThemeMode(ThemeMode mode) => switch (mode) {
  ThemeMode.light => Brightness.light,
  ThemeMode.dark => Brightness.dark,
  ThemeMode.system =>
    SchedulerBinding.instance.platformDispatcher.platformBrightness,
};

ThemeMode getThemeMode(int themeModeIndex) {
  const themeModes = ThemeMode.values;
  if (themeModeIndex >= 0 && themeModeIndex < themeModes.length) {
    return themeModes[themeModeIndex];
  }
  return ThemeMode.system;
}

ThemeData getAppTheme(ColorScheme colorScheme, {InterfaceStyle? style}) {
  final effectiveStyle = style ?? interfaceStyleNotifier.value;
  if (effectiveStyle == InterfaceStyle.musicUniverse) {
    return _getMusicUniverseTheme(colorScheme);
  }
  if (effectiveStyle == InterfaceStyle.goldenHour) {
    return _getMusicUniverseTheme(colorScheme, isGoldenHour: true);
  }
  return _getOriginalTheme(colorScheme);
}

ThemeData _getMusicUniverseTheme(
  ColorScheme colorScheme, {
  bool isGoldenHour = false,
}) {
  final isLight = !isGoldenHour && colorScheme.brightness == Brightness.light;
  final isPureBlack = !isLight && usePureBlackColor.value;
  final base = isLight ? ThemeData.light() : ThemeData.dark();
  final baseTokens = isGoldenHour
      ? MusicUniverseTokens.goldenHour
      : (isLight ? MusicUniverseTokens.light : MusicUniverseTokens.dark);
  final tokens = isPureBlack
      ? baseTokens.copyWith(
          background: _pureBlack,
          surface: _pureBlackElevated,
          surfaceElevated: _pureBlackContainer,
          cardSurface: _pureBlackElevated,
          cardBorder: _pureBlackContainerHigh,
        )
      : baseTokens;

  final effectiveScheme = colorScheme.copyWith(
    primary: tokens.primaryAccent,
    onPrimary: tokens.onAccent,
    secondary: tokens.secondaryAccent,
    surface: tokens.background,
    onSurface: tokens.textPrimary,
    onSurfaceVariant: tokens.textSecondary,
    surfaceContainerLow: tokens.surface,
    surfaceContainer: tokens.cardSurface,
    surfaceContainerHigh: tokens.surfaceElevated,
    surfaceContainerHighest: tokens.surfaceElevated,
    outlineVariant: tokens.divider,
    primaryContainer: tokens.primaryAccent.withValues(alpha: isLight ? 0.14 : 0.22),
    onPrimaryContainer: isLight ? tokens.primaryAccent : tokens.textPrimary,
  );

  return ThemeData(
    useMaterial3: true,
    fontFamily: 'PlusJakartaSans',
    visualDensity: VisualDensity.adaptivePlatformDensity,
    scaffoldBackgroundColor: tokens.background,
    colorScheme: effectiveScheme,
    cardColor: tokens.cardSurface,
    extensions: [tokens],
    cardTheme: base.cardTheme.copyWith(
      elevation: 0,
      color: tokens.cardSurface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(tokens.cardRadius),
        side: BorderSide(color: tokens.cardBorder),
      ),
    ),
      appBarTheme: base.appBarTheme.copyWith(
      backgroundColor: tokens.background,
      foregroundColor: tokens.textPrimary,
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: false,
      titleTextStyle: TextStyle(
        fontFamily: isGoldenHour ? 'PlayfairDisplay' : 'PlusJakartaSans',
        fontSize: isGoldenHour ? 28 : 26,
        fontWeight: FontWeight.w800,
        color: tokens.textPrimary,
        letterSpacing: -0.5,
      ),
      toolbarHeight: 64,
      iconTheme: IconThemeData(color: tokens.textPrimary, size: 24),
      actionsIconTheme: IconThemeData(color: tokens.textSecondary, size: 24),
    ),
    sliderTheme: base.sliderTheme.copyWith(
      trackHeight: 4,
      activeTrackColor: tokens.primaryAccent,
      inactiveTrackColor: tokens.divider,
      thumbColor: tokens.secondaryAccent,
      overlayColor: tokens.primaryAccent.withValues(alpha: 0.16),
      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
    ),
    listTileTheme: base.listTileTheme.copyWith(
      textColor: tokens.textPrimary,
      iconColor: tokens.primaryAccent,
    ),
    bottomSheetTheme: base.bottomSheetTheme.copyWith(
      backgroundColor: tokens.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(tokens.cardRadius + 4),
        ),
      ),
    ),
    inputDecorationTheme: base.inputDecorationTheme.copyWith(
      filled: true,
      isDense: true,
      fillColor: tokens.surfaceElevated,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(tokens.controlRadius),
        borderSide: BorderSide(color: tokens.cardBorder),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(tokens.controlRadius),
        borderSide: BorderSide(color: tokens.cardBorder),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(tokens.controlRadius),
        borderSide: BorderSide(color: tokens.primaryAccent, width: 1.5),
      ),
      contentPadding: const EdgeInsets.fromLTRB(18, 14, 20, 14),
    ),
    navigationBarTheme: base.navigationBarTheme.copyWith(
      backgroundColor: tokens.surface,
      elevation: 0,
      height: 70,
      indicatorColor: effectiveScheme.primaryContainer,
      iconTheme: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) {
          return IconThemeData(color: tokens.primaryAccent, size: 24);
        }
        return IconThemeData(color: tokens.textSecondary, size: 24);
      }),
      labelTextStyle: WidgetStateProperty.resolveWith((states) {
        final selected = states.contains(WidgetState.selected);
        return TextStyle(
          color: selected ? tokens.textPrimary : tokens.textSecondary,
          fontSize: 12,
          fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
        );
      }),
    ),
    navigationRailTheme: base.navigationRailTheme.copyWith(
      backgroundColor: tokens.surface,
      elevation: 0,
      indicatorColor: effectiveScheme.primaryContainer,
      selectedIconTheme: IconThemeData(color: tokens.primaryAccent, size: 24),
      unselectedIconTheme: IconThemeData(color: tokens.textSecondary, size: 24),
      selectedLabelTextStyle: TextStyle(
        color: tokens.textPrimary,
        fontSize: 12,
        fontWeight: FontWeight.w600,
      ),
      unselectedLabelTextStyle: TextStyle(
        color: tokens.textSecondary,
        fontSize: 12,
        fontWeight: FontWeight.w500,
      ),
    ),
    dividerTheme: base.dividerTheme.copyWith(
      color: tokens.divider,
      thickness: 1,
    ),
    dialogTheme: base.dialogTheme.copyWith(
      backgroundColor: tokens.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(tokens.cardRadius + 4),
        side: BorderSide(color: tokens.cardBorder),
      ),
    ),
    popupMenuTheme: base.popupMenuTheme.copyWith(
      color: tokens.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: tokens.cardBorder),
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: tokens.surfaceElevated,
      closeIconColor: tokens.textPrimary,
      contentTextStyle: TextStyle(
        fontFamily: 'PlusJakartaSans',
        color: tokens.textPrimary,
        fontWeight: FontWeight.w500,
      ),
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: tokens.cardBorder),
      ),
      elevation: 0,
      actionTextColor: tokens.primaryAccent,
    ),
  );
}

ThemeData _getOriginalTheme(ColorScheme colorScheme) {
  final base = colorScheme.brightness == Brightness.light
      ? ThemeData.light()
      : ThemeData.dark();

  final isLight = colorScheme.brightness == Brightness.light;
  final isPureBlack =
      colorScheme.brightness == Brightness.dark && usePureBlackColor.value;

  final bgColor = isLight
      ? colorScheme.surface
      : (isPureBlack ? _pureBlack : null);

  final cardBgColor = isLight
      ? colorScheme.surfaceContainerLow
      : (isPureBlack ? _pureBlackElevated : null);

  // modified color scheme for pure black theme
  final effectiveColorScheme = isPureBlack
      ? _withPureBlackSurfaces(colorScheme)
      : colorScheme;

  return ThemeData(
    scaffoldBackgroundColor: bgColor,
    colorScheme: effectiveColorScheme,
    cardColor: cardBgColor,
    cardTheme: base.cardTheme.copyWith(
      elevation: 0,
      color: cardBgColor,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
    ),
    appBarTheme: base.appBarTheme.copyWith(
      backgroundColor: bgColor,
      foregroundColor: effectiveColorScheme.primary,
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: true,
      titleTextStyle: TextStyle(
        fontSize: 30,
        fontFamily: 'paytoneOne',
        fontWeight: FontWeight.w500,
        color: effectiveColorScheme.primary,
        letterSpacing: -0.5,
      ),
      toolbarHeight: 64,
      iconTheme: IconThemeData(
        color: effectiveColorScheme.onSurfaceVariant,
        size: 24,
      ),
      actionsIconTheme: IconThemeData(
        color: effectiveColorScheme.onSurfaceVariant,
        size: 24,
      ),
    ),
    listTileTheme: base.listTileTheme.copyWith(
      textColor: effectiveColorScheme.primary,
      iconColor: effectiveColorScheme.primary,
    ),
    sliderTheme: base.sliderTheme.copyWith(
      year2023: false,
      trackHeight: 12,
      thumbSize: WidgetStateProperty.all(const Size(6, 30)),
    ),
    bottomSheetTheme: base.bottomSheetTheme.copyWith(
      backgroundColor: isLight
          ? colorScheme.surfaceContainerLow
          : (isPureBlack ? _pureBlackElevated : null),
    ),
    inputDecorationTheme: base.inputDecorationTheme.copyWith(
      filled: true,
      isDense: true,
      fillColor: isLight
          ? colorScheme.surfaceContainerHighest
          : (isPureBlack
                ? _pureBlackContainerHigh
                : colorScheme.surfaceContainerHigh),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide.none,
      ),
      contentPadding: const EdgeInsets.fromLTRB(18, 14, 20, 14),
    ),
    dialogTheme: base.dialogTheme.copyWith(
      backgroundColor: isLight
          ? colorScheme.surfaceContainerLow
          : (isPureBlack ? _pureBlackContainer : null),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
    ),
    navigationBarTheme: base.navigationBarTheme.copyWith(
      backgroundColor: bgColor,
      elevation: 0,
      height: 70,
      indicatorColor: effectiveColorScheme.primaryContainer,
      iconTheme: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) {
          return IconThemeData(
            color: effectiveColorScheme.onPrimaryContainer,
            size: 24,
          );
        }
        return IconThemeData(
          color: effectiveColorScheme.onSurfaceVariant,
          size: 24,
        );
      }),
      labelTextStyle: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) {
          return TextStyle(
            color: effectiveColorScheme.onSurface,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          );
        }
        return TextStyle(
          color: effectiveColorScheme.onSurfaceVariant,
          fontSize: 12,
          fontWeight: FontWeight.w500,
        );
      }),
    ),
    navigationRailTheme: base.navigationRailTheme.copyWith(
      backgroundColor: bgColor,
      elevation: 0,
      indicatorColor: effectiveColorScheme.primaryContainer,
      selectedIconTheme: IconThemeData(
        color: effectiveColorScheme.onPrimaryContainer,
        size: 24,
      ),
      unselectedIconTheme: IconThemeData(
        color: effectiveColorScheme.onSurfaceVariant,
        size: 24,
      ),
      selectedLabelTextStyle: TextStyle(
        color: effectiveColorScheme.onSurface,
        fontSize: 12,
        fontWeight: FontWeight.w600,
      ),
      unselectedLabelTextStyle: TextStyle(
        color: effectiveColorScheme.onSurfaceVariant,
        fontSize: 12,
        fontWeight: FontWeight.w500,
      ),
    ),
    popupMenuTheme: base.popupMenuTheme.copyWith(
      color: isLight
          ? colorScheme.surfaceContainerLow
          : (isPureBlack ? _pureBlackContainer : null),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    ),
    dividerTheme: base.dividerTheme.copyWith(
      color: effectiveColorScheme.outlineVariant,
      thickness: 1,
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: effectiveColorScheme.secondaryContainer,
      closeIconColor: effectiveColorScheme.onSecondaryContainer,
      contentTextStyle: TextStyle(
        color: effectiveColorScheme.onSecondaryContainer,
        fontWeight: FontWeight.w500,
      ),
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: effectiveColorScheme.outlineVariant,
          width: 0.2,
        ),
      ),
      elevation: 0,
      actionTextColor: effectiveColorScheme.secondary,
    ),
    visualDensity: VisualDensity.adaptivePlatformDensity,
    useMaterial3: true,
  );
}
