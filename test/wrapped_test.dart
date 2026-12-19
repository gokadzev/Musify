import 'package:flutter_test/flutter_test.dart';
import 'package:musify/utilities/wrapped_utils.dart';

Map<String, dynamic> song(
  String id,
  String artist, {
  required int plays,
  int seconds = 180,
}) => {
  'ytid': id,
  'title': 'Song $id',
  'artist': artist,
  'playCount': plays,
  'seconds': seconds,
};

Map<String, dynamic> month(
  int totalSeconds,
  List<Map<String, dynamic>> songs,
) => {
  'totalSeconds': totalSeconds,
  'songs': {for (final s in songs) s['ytid']: s},
};

void main() {
  test('builds the yearly Wrapped from Time Machine months', () {
    final summary = buildWrappedSummary({
      '2026-01': month(3000, [
        song('a', 'Alpha', plays: 4),
        song('b', 'Beta', plays: 5, seconds: 900),
      ]),
      '2026-02': month(6000, [
        song('a', 'alpha', plays: 3),
        song('c', 'Beta', plays: 1, seconds: 100),
      ]),
    }, 2026);

    expect(summary.totalSeconds, 9000);
    expect(summary.totalMinutes, 150);
    expect(summary.topMonth, 2);
    expect(summary.topSongs.map((s) => s.song['ytid']), ['a', 'b', 'c']);
    expect(summary.topSongs.first.plays, 7);
    // Artist names are merged case-insensitively; Alpha has 7 plays to 6.
    expect(summary.topArtists.map((a) => a.name), ['Alpha', 'Beta']);
    expect(summary.topSongByMonth[1]!.song['ytid'], 'b');
    expect(summary.topSongByMonth[2]!.song['ytid'], 'a');
    expect(summary.topSongMonthCount, 1);
    expect(summary.repeatLevel, WrappedRepeatLevel.clearFavorite);
    expect(summary.isEmpty, isFalse);
  });

  test('is empty without ranked songs', () {
    final summary = buildWrappedSummary({'2026-03': month(30, [])}, 2026);
    expect(summary.isEmpty, isTrue);
    expect(summary.topSongByMonth, isEmpty);
    expect(summary.topSongMonthCount, 0);
  });

  test('counts months where the yearly top song was also number one', () {
    final summary = buildWrappedSummary({
      '2026-01': month(3000, [song('a', 'Alpha', plays: 4)]),
      '2026-02': month(3000, [song('a', 'Alpha', plays: 3)]),
      '2026-03': month(3000, [song('b', 'Beta', plays: 1)]),
    }, 2026);

    expect(summary.topSongs.first.song['ytid'], 'a');
    expect(summary.topSongMonthCount, 2);
  });

  test('classifies repeat level from the top two retained tracks', () {
    final takeover = buildWrappedSummary({
      '2026-01': month(3000, [
        song('a', 'Alpha', plays: 10),
        song('b', 'Beta', plays: 4),
      ]),
    }, 2026);
    final neckAndNeck = buildWrappedSummary({
      '2026-01': month(3000, [
        song('a', 'Alpha', plays: 4),
        song('b', 'Beta', plays: 4),
      ]),
    }, 2026);
    final soloFavorite = buildWrappedSummary({
      '2026-01': month(3000, [song('a', 'Alpha', plays: 4)]),
    }, 2026);

    expect(takeover.repeatLevel, WrappedRepeatLevel.takeover);
    expect(neckAndNeck.repeatLevel, WrappedRepeatLevel.neckAndNeck);
    expect(soloFavorite.repeatLevel, WrappedRepeatLevel.soloFavorite);
  });

  test('ignores malformed and different-year month entries', () {
    final summary = buildWrappedSummary({
      '2025-12': month(9000, [song('old', 'Old Artist', plays: 10)]),
      '2026-13': month(8000, [song('bad', 'Bad Artist', plays: 9)]),
      '2026-01': month(300, [song('valid', 'Valid Artist', plays: 1)]),
    }, 2026);

    expect(summary.totalSeconds, 300);
    expect(summary.topMonth, 1);
    expect(summary.topSongs.single.song['ytid'], 'valid');
  });
}
