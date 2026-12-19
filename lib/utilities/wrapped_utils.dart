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

import 'package:musify/utilities/listening_history_import.dart';
import 'package:musify/utilities/listening_stats_utils.dart';

const wrappedTopLimit = 5;

class WrappedSongStat {
  WrappedSongStat(this.song)
    : plays = _readInt(song['playCount']),
      seconds = _readInt(song['seconds']);

  final Map<String, dynamic> song;
  final int plays;
  final int seconds;
}

class WrappedArtistStat {
  WrappedArtistStat(this.name);

  final String name;
  int plays = 0;
  int seconds = 0;
}

enum WrappedRepeatLevel { takeover, clearFavorite, neckAndNeck, soloFavorite }

class WrappedSummary {
  const WrappedSummary({
    required this.year,
    required this.totalSeconds,
    required this.topSongs,
    required this.topArtists,
    required this.topSongByMonth,
    required this.topMonth,
  });

  final int year;
  final int totalSeconds;
  final List<WrappedSongStat> topSongs;
  final List<WrappedArtistStat> topArtists;

  /// Month number (1-12) to that month's most played song.
  final Map<int, WrappedSongStat> topSongByMonth;

  /// Month number (1-12) with the most listening time, or null.
  final int? topMonth;

  int get totalMinutes => totalSeconds ~/ Duration.secondsPerMinute;

  bool get isEmpty => topSongs.isEmpty;

  WrappedRepeatLevel get repeatLevel {
    if (topSongs.length < 2 || topSongs[1].plays <= 0) {
      return WrappedRepeatLevel.soloFavorite;
    }

    final topPlays = topSongs.first.plays;
    final runnerUpPlays = topSongs[1].plays;
    if (topPlays == runnerUpPlays) return WrappedRepeatLevel.neckAndNeck;
    if (topPlays >= runnerUpPlays * 2) return WrappedRepeatLevel.takeover;
    return WrappedRepeatLevel.clearFavorite;
  }

  int get topSongMonthCount {
    if (topSongs.isEmpty) return 0;
    // Songs imported from other services have no YouTube id.
    String idOf(WrappedSongStat stat) =>
        stat.song['ytid']?.toString() ??
        listeningMatchKey(
          stat.song['title']?.toString() ?? '',
          stat.song['artist']?.toString() ?? '',
        );

    final songId = idOf(topSongs.first);
    return topSongByMonth.values.where((song) => idOf(song) == songId).length;
  }
}

/// Builds the yearly Wrapped from the Time Machine months of [year]
/// (month key such as `2026-03` to that month's stats).
///
/// Finished months only keep their top songs, so artists are ranked from
/// those songs, which is what decides the top anyway.
WrappedSummary buildWrappedSummary(
  Map<String, dynamic> months,
  int year, {
  int limit = wrappedTopLimit,
}) {
  final artists = <String, WrappedArtistStat>{};
  final topSongByMonth = <int, WrappedSongStat>{};
  var totalSeconds = 0;
  int? topMonth;
  var topMonthSeconds = 0;
  final yearMonths = <String, dynamic>{};

  for (final entry in months.entries) {
    final parts = entry.key.split('-');
    final keyYear = parts.length == 2 ? int.tryParse(parts.first) : null;
    final month = parts.length == 2 ? int.tryParse(parts.last) : null;
    if (keyYear != year || month == null || month < 1 || month > 12) continue;

    final stats = entry.value is Map
        ? Map<String, dynamic>.from(entry.value as Map)
        : null;
    if (stats == null) continue;
    yearMonths[entry.key] = stats;

    final seconds = monthTotalSeconds(stats);
    totalSeconds += seconds;
    if (seconds > topMonthSeconds) {
      topMonth = month;
      topMonthSeconds = seconds;
    }

    final songs = sortedListeningSongs(
      stats['songs'] is Map
          ? Map<String, dynamic>.from(stats['songs'] as Map)
          : null,
    );
    if (songs.isNotEmpty) topSongByMonth[month] = WrappedSongStat(songs.first);

    for (final song in songs) {
      final artist = song['artist']?.toString().trim() ?? '';
      if (artist.isEmpty) continue;
      artists.putIfAbsent(artist.toLowerCase(), () => WrappedArtistStat(artist))
        ..plays += _readInt(song['playCount'])
        ..seconds += _readInt(song['seconds']);
    }
  }

  final rankedArtists = artists.values.toList()
    ..sort((a, b) {
      final byPlays = b.plays.compareTo(a.plays);
      return byPlays != 0 ? byPlays : b.seconds.compareTo(a.seconds);
    });

  return WrappedSummary(
    year: year,
    totalSeconds: totalSeconds,
    topSongs: annualListeningSongsFromMonths(
      yearMonths,
      limit: limit,
    ).map(WrappedSongStat.new).toList(),
    topArtists: rankedArtists.take(limit).toList(),
    topSongByMonth: topSongByMonth,
    topMonth: topMonth,
  );
}

/// Adds [imported] months (see `importedListeningMonths`) to the Time
/// Machine [months]. An imported song without a YouTube id is counted with
/// the Time Machine song of the same title and artist when there is one, so
/// a song played on Spotify and in Musify is one song.
Map<String, dynamic> combineListeningMonths(
  Map<String, dynamic> months,
  Iterable<Map<String, dynamic>> imported,
) {
  Map<String, dynamic> asMap(dynamic value) => value is Map
      ? value.map((key, value) => MapEntry(key.toString(), value))
      : <String, dynamic>{};

  final youtubeSongs = <String, ({String id, Map<String, dynamic> song})>{};
  for (final month in [months, ...imported].expand((m) => m.values)) {
    for (final MapEntry(key: id, value: song) in asMap(
      asMap(month)['songs'],
    ).entries) {
      if (id.startsWith('n:')) continue;
      final map = asMap(song);
      youtubeSongs.putIfAbsent(
        listeningMatchKey(
          map['title']?.toString() ?? '',
          map['artist']?.toString() ?? '',
        ),
        () => (id: id, song: map),
      );
    }
  }

  Map<String, dynamic> copyMonth(dynamic month) => <String, dynamic>{
    'totalSeconds': _readInt(asMap(month)['totalSeconds']),
    'songs': <String, dynamic>{
      for (final song in asMap(asMap(month)['songs']).entries)
        song.key: Map<String, dynamic>.from(asMap(song.value)),
    },
  };

  final combined = <String, Map<String, dynamic>>{
    for (final entry in months.entries) entry.key: copyMonth(entry.value),
  };
  for (final source in imported) {
    for (final MapEntry(key: monthKey, value: month) in source.entries) {
      final target = combined.putIfAbsent(monthKey, () => copyMonth(null));
      target['totalSeconds'] =
          _readInt(target['totalSeconds']) +
          _readInt(asMap(month)['totalSeconds']);
      final songs = target['songs'] as Map<String, dynamic>;
      for (final MapEntry(key: id, value: raw) in asMap(
        asMap(month)['songs'],
      ).entries) {
        final song = asMap(raw);
        final youtube = id.startsWith('n:')
            ? youtubeSongs[id.substring(2)]
            : null;
        final key = youtube?.id ?? id;
        final existing = songs[key];
        if (existing is! Map<String, dynamic>) {
          // Keep the YouTube song's id and artwork.
          songs[key] = {
            ...song,
            ...?youtube?.song,
            'seconds': song['seconds'],
            'playCount': song['playCount'],
            'listeningCount': song['playCount'],
            'lastPlayed': song['lastPlayed'],
          };
          continue;
        }
        existing['seconds'] =
            _readInt(existing['seconds']) + _readInt(song['seconds']);
        existing['playCount'] =
            _readInt(existing['playCount']) + _readInt(song['playCount']);
        existing['listeningCount'] = existing['playCount'];
      }
    }
  }
  return combined;
}

int _readInt(dynamic value) =>
    value is int ? value : int.tryParse(value?.toString() ?? '') ?? 0;
