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

/// Presentation preset for Musify's UI.
///
/// Kept independent from ThemeMode (System / Light / Dark) so users can mix
/// either interface style with any brightness preference.
enum InterfaceStyle {
  original('original'),
  musicUniverse('musicUniverse'),
  goldenHour('goldenHour');

  const InterfaceStyle(this.storageKey);

  final String storageKey;

  bool get isThemed => this != original;
}

/// Parses a persisted Hive value into an [InterfaceStyle].
///
/// Missing, null, or unrecognised values safely fall back to
/// [InterfaceStyle.original] so existing installations are never disrupted.
InterfaceStyle parseInterfaceStyle(Object? raw) {
  if (raw is String) {
    for (final style in InterfaceStyle.values) {
      if (style.storageKey == raw) {
        return style;
      }
    }
  }
  return InterfaceStyle.original;
}
