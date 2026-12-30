import 'package:flutter_test/flutter_test.dart';
import 'package:musify/utilities/song_filtering.dart';
import 'package:musify/utilities/sort_utils.dart';

void main() {
  group('sortSongsByKey', () {
    test('sorts case-insensitively without mutating the input', () {
      final songs = [
        {'ytid': '1', 'title': 'b'},
        {'ytid': '2', 'title': 'A'},
        {'ytid': '3', 'title': 'c'},
      ];

      final sorted = sortSongsByKey(songs, 'title');

      expect(sorted.map((s) => s['ytid']), ['2', '1', '3']);
      expect(songs.map((s) => s['ytid']), ['1', '2', '3']);
    });

    test('is stable for equal keys and tolerates missing keys', () {
      final songs = [
        {'ytid': '1', 'artist': 'x'},
        {'ytid': '2'},
        {'ytid': '3', 'artist': 'X'},
        {'ytid': '4', 'artist': 'x'},
      ];

      final sorted = sortSongsByKey(songs, 'artist');

      expect(sorted.map((s) => s['ytid']), ['2', '1', '3', '4']);
    });
  });

  test('playlist sorting retains original indexes for each occurrence', () {
    final duplicate = {'title': 'B', 'artist': 'A'};
    final songs = [
      duplicate,
      {'title': 'a', 'artist': 'B'},
      duplicate,
    ];
    expect(sortPlaylistSongIndices(songs, PlaylistSortType.default_), [0, 1, 2]);
    expect(sortPlaylistSongIndices(songs, PlaylistSortType.title), [1, 0, 2]);
    expect(sortPlaylistSongIndices(songs, PlaylistSortType.artist), [0, 2, 1]);
    expect(sortPlaylistSongIndices(songs, PlaylistSortType.dateAdded), [2, 1, 0]);
    expect(songs, [duplicate, songs[1], duplicate]);
    expect(sortPlaylistSongIndices([], PlaylistSortType.dateAdded), isEmpty);
  });

  test('sortSongsByDateAdded handles legacy values and preserves ties', () {
    final songs = [
      {'ytid': 'old', 'dateAdded': '100'},
      {'ytid': 'missing'},
      {'ytid': 'new', 'dateAdded': 200},
      {'ytid': 'tie', 'dateAdded': 200},
    ];

    final sorted = sortSongsByDateAdded(songs);

    expect(sorted.map((s) => s['ytid']), ['new', 'tie', 'old', 'missing']);
    expect(songs.map((s) => s['ytid']), ['old', 'missing', 'new', 'tie']);
  });

  test('filtering retains positions in the sorted list, including duplicates', () {
    final duplicate = {'ytid': 'same', 'title': 'Alpha', 'artist': 'Band'};
    final songs = [
      duplicate,
      {'ytid': 'other', 'title': 'Beta', 'artist': 'Other'},
      duplicate,
      {'ytid': 'same', 'title': 'Gamma', 'artist': 'Band'},
    ];
    final sorted = sortSongsByKey(songs, 'title');

    final matches = filterSongsByQueryWithIndices(sorted, 'BaNd');
    expect(matches.map((entry) => entry.index), [0, 1, 3]);
    expect(matches.map((entry) => entry.song), [
      sorted[0],
      sorted[1],
      sorted[3],
    ]);
    expect(filterSongsByQueryWithIndices(sorted, 'BETA').single.index, 2);
    expect(filterSongsByQueryWithIndices(sorted, 'GAMMA').single.index, 3);
    expect(filterSongsByQueryWithIndices(sorted, '').map((entry) => entry.index), [
      0,
      1,
      2,
      3,
    ]);
    expect(filterSongsByQueryWithIndices(sorted, 'missing'), isEmpty);
  });
}
