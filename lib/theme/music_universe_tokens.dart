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
 *     along with this program.  If not, see <https://github.com/gokadzev/Musify
 */

import 'dart:ui' show lerpDouble;

import 'package:material_ui/material_ui.dart';

/// Design tokens for the Music Universe presentation preset.
///
/// Light and dark palettes are authored independently to preserve contrast and
/// surface hierarchy without inverting colours.
@immutable
class MusicUniverseTokens extends ThemeExtension<MusicUniverseTokens> {
  const MusicUniverseTokens({
    required this.background,
    required this.surface,
    required this.surfaceElevated,
    required this.cardSurface,
    required this.cardBorder,
    required this.primaryAccent,
    required this.secondaryAccent,
    required this.onAccent,
    required this.textPrimary,
    required this.textSecondary,
    required this.divider,
    required this.heroGradientStart,
    required this.heroGradientEnd,
    required this.accentGradientStart,
    required this.accentGradientEnd,
    required this.cardRadius,
    required this.controlRadius,
  });

  final Color background;
  final Color surface;
  final Color surfaceElevated;
  final Color cardSurface;
  final Color cardBorder;
  final Color primaryAccent;
  final Color secondaryAccent;
  final Color onAccent;
  final Color textPrimary;
  final Color textSecondary;
  final Color divider;
  final Color heroGradientStart;
  final Color heroGradientEnd;
  final Color accentGradientStart;
  final Color accentGradientEnd;
  final double cardRadius;
  final double controlRadius;

  static const light = MusicUniverseTokens(
    background: Color(0xFFFDF8FB),
    surface: Color(0xFFFFFFFF),
    surfaceElevated: Color(0xFFF6ECF8),
    cardSurface: Color(0xFFFFFFFF),
    cardBorder: Color(0xFFEADCF0),
    primaryAccent: Color(0xFF9333EA),
    secondaryAccent: Color(0xFFEC4899),
    onAccent: Color(0xFFFFFFFF),
    textPrimary: Color(0xFF181024),
    textSecondary: Color(0xFF5D5070),
    divider: Color(0xFFEADCEB),
    heroGradientStart: Color(0xFFF5D0FE),
    heroGradientEnd: Color(0xFFE0E7FF),
    accentGradientStart: Color(0xFF9333EA),
    accentGradientEnd: Color(0xFFEC4899),
    cardRadius: 20,
    controlRadius: 14,
  );

  static const dark = MusicUniverseTokens(
    background: Color(0xFF0B0A1A),
    surface: Color(0xFF15122B),
    surfaceElevated: Color(0xFF1E193B),
    cardSurface: Color(0xFF16132E),
    cardBorder: Color(0xFF2D2554),
    primaryAccent: Color(0xFFA855F7),
    secondaryAccent: Color(0xFFF472B6),
    onAccent: Color(0xFF120B24),
    textPrimary: Color(0xFFF8F5FF),
    textSecondary: Color(0xFFACA3C9),
    divider: Color(0xFF272048),
    heroGradientStart: Color(0xFF2E1065),
    heroGradientEnd: Color(0xFF1E1B4B),
    accentGradientStart: Color(0xFF9333EA),
    accentGradientEnd: Color(0xFFEC4899),
    cardRadius: 20,
    controlRadius: 14,
  );

  static const goldenHour = MusicUniverseTokens(
    background: Color(0xFF0A171A),
    surface: Color(0xFF0E2024),
    surfaceElevated: Color(0xFF142B30),
    cardSurface: Color(0xFF112328),
    cardBorder: Color(0xFF26454C),
    primaryAccent: Color(0xFFF27D32),
    secondaryAccent: Color(0xFFE85D22),
    onAccent: Color(0xFF140B06),
    textPrimary: Color(0xFFF5EFE6),
    textSecondary: Color(0xFF9DB2B5),
    divider: Color(0xFF1F383E),
    heroGradientStart: Color(0xFF1D353A),
    heroGradientEnd: Color(0xFF2B1D14),
    accentGradientStart: Color(0xFFF59E42),
    accentGradientEnd: Color(0xFFE05A1E),
    cardRadius: 20,
    controlRadius: 14,
  );

  static MusicUniverseTokens of(BuildContext context) {
    final ext = Theme.of(context).extension<MusicUniverseTokens>();
    if (ext != null) return ext;
    return Theme.of(context).brightness == Brightness.dark ? dark : light;
  }

  @override
  MusicUniverseTokens copyWith({
    Color? background,
    Color? surface,
    Color? surfaceElevated,
    Color? cardSurface,
    Color? cardBorder,
    Color? primaryAccent,
    Color? secondaryAccent,
    Color? onAccent,
    Color? textPrimary,
    Color? textSecondary,
    Color? divider,
    Color? heroGradientStart,
    Color? heroGradientEnd,
    Color? accentGradientStart,
    Color? accentGradientEnd,
    double? cardRadius,
    double? controlRadius,
  }) {
    return MusicUniverseTokens(
      background: background ?? this.background,
      surface: surface ?? this.surface,
      surfaceElevated: surfaceElevated ?? this.surfaceElevated,
      cardSurface: cardSurface ?? this.cardSurface,
      cardBorder: cardBorder ?? this.cardBorder,
      primaryAccent: primaryAccent ?? this.primaryAccent,
      secondaryAccent: secondaryAccent ?? this.secondaryAccent,
      onAccent: onAccent ?? this.onAccent,
      textPrimary: textPrimary ?? this.textPrimary,
      textSecondary: textSecondary ?? this.textSecondary,
      divider: divider ?? this.divider,
      heroGradientStart: heroGradientStart ?? this.heroGradientStart,
      heroGradientEnd: heroGradientEnd ?? this.heroGradientEnd,
      accentGradientStart: accentGradientStart ?? this.accentGradientStart,
      accentGradientEnd: accentGradientEnd ?? this.accentGradientEnd,
      cardRadius: cardRadius ?? this.cardRadius,
      controlRadius: controlRadius ?? this.controlRadius,
    );
  }

  @override
  MusicUniverseTokens lerp(
    covariant ThemeExtension<MusicUniverseTokens>? other,
    double t,
  ) {
    if (other is! MusicUniverseTokens) return this;
    return MusicUniverseTokens(
      background: Color.lerp(background, other.background, t)!,
      surface: Color.lerp(surface, other.surface, t)!,
      surfaceElevated: Color.lerp(surfaceElevated, other.surfaceElevated, t)!,
      cardSurface: Color.lerp(cardSurface, other.cardSurface, t)!,
      cardBorder: Color.lerp(cardBorder, other.cardBorder, t)!,
      primaryAccent: Color.lerp(primaryAccent, other.primaryAccent, t)!,
      secondaryAccent: Color.lerp(secondaryAccent, other.secondaryAccent, t)!,
      onAccent: Color.lerp(onAccent, other.onAccent, t)!,
      textPrimary: Color.lerp(textPrimary, other.textPrimary, t)!,
      textSecondary: Color.lerp(textSecondary, other.textSecondary, t)!,
      divider: Color.lerp(divider, other.divider, t)!,
      heroGradientStart: Color.lerp(
        heroGradientStart,
        other.heroGradientStart,
        t,
      )!,
      heroGradientEnd: Color.lerp(heroGradientEnd, other.heroGradientEnd, t)!,
      accentGradientStart: Color.lerp(
        accentGradientStart,
        other.accentGradientStart,
        t,
      )!,
      accentGradientEnd: Color.lerp(
        accentGradientEnd,
        other.accentGradientEnd,
        t,
      )!,
      cardRadius: lerpDouble(cardRadius, other.cardRadius, t) ?? cardRadius,
      controlRadius:
          lerpDouble(controlRadius, other.controlRadius, t) ?? controlRadius,
    );
  }
}
