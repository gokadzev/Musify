import 'package:flutter_test/flutter_test.dart';
import 'package:musify/services/library_sync/sync_models.dart';
import 'package:musify/services/library_sync/track_similarity.dart';

RemoteTrack _track(String id, String title, List<String> artists, int ms) =>
    RemoteTrack(id: id, title: title, artists: artists, durationMs: ms);

void main() {
  test('looselyMatches ignores case, accents, punctuation and extra words', () {
    expect(looselyMatches('Café Del Mar', 'cafe del mar'), isTrue);
    expect(looselyMatches('Yesterday', 'Yesterday - Remastered 2009'), isTrue);
    expect(looselyMatches('Yesterday', 'Tomorrow'), isFalse);
    expect(looselyMatches('', 'Anything'), isFalse);
  });

  test('picks the candidate with the right artist and closest duration', () {
    const local = LocalTrack(
      ytid: 'y',
      title: 'Bad',
      artist: 'Michael Jackson',
      durationSeconds: 247,
    );
    final best = pickBestRemoteMatch(local, [
      _track('cover', 'Bad', ['Someone Else'], 247000),
      _track('live', 'Bad - Live', ['Michael Jackson'], 320000),
      _track('album', 'Bad - 2012 Remaster', ['Michael Jackson'], 248000),
    ]);
    expect(best?.id, 'album');
  });

  test('returns null when nothing fits', () {
    const local = LocalTrack(ytid: 'y', title: 'Song', artist: 'Artist');
    expect(
      pickBestRemoteMatch(local, [
        _track('x', 'Other', ['Artist'], 1000),
      ]),
      isNull,
    );
  });
}
