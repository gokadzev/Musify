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

enum PlaylistSortType { default_, title, artist, dateAdded }

enum OfflineSortType { default_, title, artist, dateAdded }

List<int> _songIndicesSortedByKey(List<dynamic> songs, String sortKey) {
  String keyOf(dynamic song) =>
      (song is Map ? song[sortKey] ?? '' : '').toString().toLowerCase();

  final indexed =
      [for (var i = 0; i < songs.length; i++) (index: i, key: keyOf(songs[i]))]
        ..sort((a, b) {
          final byKey = a.key.compareTo(b.key);
          return byKey != 0 ? byKey : a.index.compareTo(b.index);
        });
  return [for (final entry in indexed) entry.index];
}

/// Returns a new list sorted by [sortKey] (case-insensitive).
/// Stable: ties keep their input order (List.sort alone is not stable).
List<dynamic> sortSongsByKey(List<dynamic> songs, String sortKey) => [
  for (final index in _songIndicesSortedByKey(songs, sortKey)) songs[index],
];

/// Returns canonical song indexes in the playlist's display order.
List<int> sortPlaylistSongIndices(
  List<dynamic> songs,
  PlaylistSortType sortType,
) => switch (sortType) {
  PlaylistSortType.default_ => List.generate(songs.length, (index) => index),
  PlaylistSortType.title => _songIndicesSortedByKey(songs, 'title'),
  PlaylistSortType.artist => _songIndicesSortedByKey(songs, 'artist'),
  PlaylistSortType.dateAdded => List.generate(
    songs.length,
    (index) => songs.length - index - 1,
  ),
};

/// Returns a new list ordered by newest [dateKey], preserving ties.
List<dynamic> sortSongsByDateAdded(
  List<dynamic> songs, {
  String dateKey = 'dateAdded',
}) {
  int dateOf(dynamic song) {
    final value = song is Map ? song[dateKey] : null;
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '') ?? 0;
  }

  final indexed =
      [
        for (var i = 0; i < songs.length; i++)
          (index: i, date: dateOf(songs[i])),
      ]..sort((a, b) {
        final byDate = b.date.compareTo(a.date);
        return byDate != 0 ? byDate : a.index.compareTo(b.index);
      });
  return [for (final entry in indexed) songs[entry.index]];
}
