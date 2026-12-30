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

import 'package:just_audio/just_audio.dart';

List<Map<String, int>> normalizeSponsorBlockSegments(
  List<Map<String, int>> segments,
) {
  final sortedSegments = [
    for (final segment in segments)
      if ((segment['end'] ?? 0) > (segment['start'] ?? 0))
        <String, int>{
          'start': segment['start'] ?? 0,
          'end': segment['end'] ?? 0,
        },
  ]..sort((a, b) => a['start']!.compareTo(b['start']!));

  final mergedSegments = <Map<String, int>>[];
  for (final segment in sortedSegments) {
    if (mergedSegments.isEmpty ||
        segment['start']! > mergedSegments.last['end']!) {
      mergedSegments.add(segment);
    } else if (segment['end']! > mergedSegments.last['end']!) {
      mergedSegments.last['end'] = segment['end']!;
    }
  }
  return mergedSegments;
}

AudioSource? buildSkippedAudioSource(
  UriAudioSource source,
  List<Map<String, int>> segments, {
  Duration? songDuration,
}) {
  final mergedSegments = normalizeSponsorBlockSegments(segments);
  if (mergedSegments.isEmpty) return null;

  final children = <AudioSource>[];
  final listedSeconds = songDuration?.inSeconds;
  var lastEnd = 0;
  for (final segment in mergedSegments) {
    final start = segment['start'] ?? 0;
    final end = segment['end'] ?? 0;
    if (start > lastEnd && (listedSeconds == null || lastEnd < listedSeconds)) {
      children.add(
        ClippingAudioSource(
          child: source,
          start: Duration(seconds: lastEnd),
          end: Duration(
            seconds: listedSeconds != null && start > listedSeconds
                ? listedSeconds
                : start,
          ),
          tag: source.tag,
        ),
      );
    }
    if (end > lastEnd) lastEnd = end;
  }

  final lastCut = mergedSegments.last;
  final reachesListedEnd =
      listedSeconds != null &&
      lastEnd == listedSeconds &&
      (lastCut['start'] == 0 || lastCut['start']! >= (listedSeconds * 3) ~/ 4);

  if (!reachesListedEnd) {
    children.add(
      ClippingAudioSource(
        child: source,
        start: Duration(seconds: lastEnd),
        tag: source.tag,
      ),
    );
  }
  if (children.isEmpty) return null;
  if (children.length == 1) return children.first;
  // ignore: deprecated_member_use
  return ConcatenatingAudioSource(children: children);
}
