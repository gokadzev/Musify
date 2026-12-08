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

import 'dart:convert';
import 'dart:math';

/// Every SponsorBlock category that can be skipped, in the order the settings
/// list shows them. See https://wiki.sponsor.ajay.app/w/Types.
const sponsorBlockCategories = <String>[
  'music_offtopic',
  'sponsor',
  'selfpromo',
  'interaction',
  'preview',
  'intro',
  'outro',
  'hook',
  'filler',
];

/// The categories skipped before they could be chosen. Users who had
/// SponsorBlock turned on keep exactly these until they change them.
const legacySponsorBlockCategories = <String>[
  'sponsor',
  'selfpromo',
  'interaction',
  'intro',
  'outro',
  'music_offtopic',
];

/// The categories skipped by default for anyone else. `filler` and `hook` are
/// left out: SponsorBlock advises against enabling `filler` by default, and
/// both often cover parts of a song that people want to hear.
const defaultSponsorBlockCategories = <String>[
  'music_offtopic',
  'sponsor',
  'selfpromo',
  'interaction',
  'preview',
  'intro',
  'outro',
];

/// The categories to use, given what is stored (null when the user never chose
/// any) and whether SponsorBlock was already turned on.
List<String> resolveSponsorBlockCategories(
  Object? stored, {
  required bool sponsorBlockEnabled,
}) {
  if (stored is List) {
    return [
      for (final category in sponsorBlockCategories)
        if (stored.contains(category)) category,
    ];
  }
  return List.of(
    sponsorBlockEnabled
        ? legacySponsorBlockCategories
        : defaultSponsorBlockCategories,
  );
}

/// The skipSegments request for [videoId]. Every category is asked for, and
/// each segment keeps its category, so one stored answer serves any choice of
/// categories: changing them never needs a new lookup or reuses a stale one.
Uri buildSkipSegmentsUri(String videoId) => Uri(
  scheme: 'https',
  host: 'sponsor.ajay.app',
  path: '/api/skipSegments',
  queryParameters: {
    'videoID': videoId,
    'category': sponsorBlockCategories,
    'actionType': 'skip',
  },
);

/// Parses a skipSegments response body into `{start, end, category}` maps,
/// with whole seconds rounded outwards.
List<Map<String, dynamic>> parseSkipSegments(String body) {
  final data = jsonDecode(body) as List;
  return [
    for (final obj in data)
      if (obj is Map && obj['segment'] is List && obj['category'] is String)
        {
          'start': ((obj['segment'] as List).first as num).floor(),
          'end': ((obj['segment'] as List).last as num).ceil(),
          'category': obj['category'],
        },
  ];
}

/// Whether [stored] holds segments in the current format, with a category on
/// each one. Segments stored before categories could be chosen do not say
/// which category they belong to, so they must be looked up again.
bool hasCategorizedSegments(Object? stored) =>
    stored is List &&
    stored.every((segment) => segment is Map && segment['category'] is String);

/// The `{start, end}` ranges to skip: the segments of an [enabled] category,
/// sorted, with overlapping or touching ranges merged.
List<Map<String, int>> segmentsToSkip(
  Iterable<Object?> segments,
  Iterable<String> enabled,
) {
  final categories = enabled.toSet();
  final ranges = <Map<String, int>>[
    for (final segment in segments)
      if (segment is Map &&
          categories.contains(segment['category']) &&
          segment['start'] is int &&
          segment['end'] is int)
        {'start': segment['start'] as int, 'end': segment['end'] as int},
  ]..sort((a, b) => a['start']!.compareTo(b['start']!));

  final merged = <Map<String, int>>[];
  for (final range in ranges) {
    if (range['end']! <= range['start']!) continue;
    if (merged.isNotEmpty && range['start']! <= merged.last['end']!) {
      merged.last['end'] = max(merged.last['end']!, range['end']!);
    } else {
      merged.add(range);
    }
  }
  return merged;
}
