import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify/theme/interface_style.dart';
import 'package:musify/theme/music_universe_tokens.dart';

void main() {
  group('InterfaceStyle parsing', () {
    test('defaults to original for null or invalid values', () {
      expect(parseInterfaceStyle(null), InterfaceStyle.original);
      expect(parseInterfaceStyle(''), InterfaceStyle.original);
      expect(parseInterfaceStyle('unknown_preset'), InterfaceStyle.original);
      expect(parseInterfaceStyle(42), InterfaceStyle.original);
    });

    test('parses valid storage keys', () {
      expect(parseInterfaceStyle('original'), InterfaceStyle.original);
      expect(
        parseInterfaceStyle('musicUniverse'),
        InterfaceStyle.musicUniverse,
      );
      expect(parseInterfaceStyle('goldenHour'), InterfaceStyle.goldenHour);
    });
  });

  group('MusicUniverseTokens', () {
    test('light and dark tokens have distinct backgrounds and accents', () {
      expect(
        MusicUniverseTokens.light.background,
        isNot(equals(MusicUniverseTokens.dark.background)),
      );
      expect(
        MusicUniverseTokens.light.textPrimary,
        isNot(equals(MusicUniverseTokens.dark.textPrimary)),
      );
    });

    test('lerp interpolates between light and dark tokens', () {
      final mid = MusicUniverseTokens.light.lerp(MusicUniverseTokens.dark, 0.5);
      expect(mid.cardRadius, closeTo(20.0, 0.001));
      expect(
        mid.background,
        Color.lerp(
          MusicUniverseTokens.light.background,
          MusicUniverseTokens.dark.background,
          0.5,
        ),
      );
    });
  });
}
