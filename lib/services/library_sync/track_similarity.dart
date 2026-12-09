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

import 'package:musify/services/library_sync/sync_models.dart';

/// Words of [input] for loose comparison: lower case, common accents
/// folded, punctuation dropped. Non-Latin letters are kept.
Set<String> matchWords(String input) {
  final folded = StringBuffer();
  for (final rune in input.toLowerCase().runes) {
    final char = String.fromCharCode(rune);
    folded.write(_diacriticFold[char] ?? char);
  }
  return folded
      .toString()
      .replaceAll(RegExp(r'[^\p{L}\p{N}\s]', unicode: true), ' ')
      .split(RegExp(r'\s+'))
      .where((word) => word.isNotEmpty)
      .toSet();
}

/// Whether every word of the shorter text appears in the longer one, so
/// "Song" matches "Song - Remastered 2011" and word order does not matter.
bool looselyMatches(String a, String b) {
  final wordsA = matchWords(a);
  final wordsB = matchWords(b);
  if (wordsA.isEmpty || wordsB.isEmpty) return false;
  final shorter = wordsA.length <= wordsB.length ? wordsA : wordsB;
  final longer = identical(shorter, wordsA) ? wordsB : wordsA;
  return shorter.every(longer.contains);
}

/// The largest gap between two durations still treated as the same
/// recording.
const maxDurationGap = Duration(seconds: 15);

/// Picks the candidate that is the same song as [local]: the title and one
/// of the artists must match, and the durations must be close when both are
/// known. Among several, the closest duration wins.
RemoteTrack? pickBestRemoteMatch(
  LocalTrack local,
  Iterable<RemoteTrack> candidates,
) {
  RemoteTrack? best;
  var bestGap = 1 << 30;

  for (final candidate in candidates) {
    if (!looselyMatches(candidate.title, local.title)) continue;
    final artistMatches =
        local.artist.isEmpty ||
        candidate.artists.any((artist) => looselyMatches(artist, local.artist));
    if (!artistMatches) continue;

    var gap = 0;
    final localSeconds = local.durationSeconds;
    final remoteMs = candidate.durationMs;
    if (localSeconds != null && localSeconds > 0 && remoteMs != null) {
      gap = (remoteMs - localSeconds * 1000).abs();
      if (gap > maxDurationGap.inMilliseconds) continue;
    }
    if (best == null || gap < bestGap) {
      best = candidate;
      bestGap = gap;
    }
  }
  return best;
}

const _diacriticFold = {
  'á': 'a', 'à': 'a', 'â': 'a', 'ã': 'a', 'ä': 'a', 'å': 'a', //
  'é': 'e', 'è': 'e', 'ê': 'e', 'ë': 'e', //
  'í': 'i', 'ì': 'i', 'î': 'i', 'ï': 'i', //
  'ó': 'o', 'ò': 'o', 'ô': 'o', 'õ': 'o', 'ö': 'o', //
  'ú': 'u', 'ù': 'u', 'û': 'u', 'ü': 'u', //
  'ý': 'y', 'ÿ': 'y', 'ç': 'c', 'ñ': 'n', 'ß': 'ss', 'ø': 'o', 'æ': 'ae',
};
