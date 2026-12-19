import 'package:flutter_test/flutter_test.dart';
import 'package:musify/services/library_sync/sync_models.dart';
import 'package:musify/services/library_sync/track_matcher.dart';

const _track = RemoteTrack(id: 'r1', title: 'Song', artists: ['Artist']);

void main() {
  late DateTime now;
  late TrackMatcher matcher;
  late MemorySyncStore store;

  setUp(() {
    now = DateTime(2026, 12, 8);
    store = MemorySyncStore();
    matcher = TrackMatcher(store: store, providerId: 'test', now: () => now);
  });

  test(
    'searches once, then answers from the cache in both directions',
    () async {
      var searches = 0;
      Future<Map?> search(RemoteTrack t) async {
        searches++;
        return {'ytid': 'y1', 'title': t.title};
      }

      expect((await matcher.toLocal(_track, search))?['ytid'], 'y1');
      expect((await matcher.toLocal(_track, search))?['ytid'], 'y1');
      expect(searches, 1);

      final remoteId = await matcher.toRemote({
        'ytid': 'y1',
      }, (_) async => fail('must not search'));
      expect(remoteId, 'r1');
    },
  );

  test('a miss is remembered, then retried after a week', () async {
    var searches = 0;
    Future<Map?> search(RemoteTrack t) async {
      searches++;
      return null;
    }

    expect(await matcher.toLocal(_track, search), isNull);
    expect(await matcher.toLocal(_track, search), isNull);
    expect(searches, 1);

    now = now.add(const Duration(days: 8));
    await matcher.toLocal(_track, search);
    expect(searches, 2);
  });

  test('clear forgets only this service', () async {
    await store.put('other', 1);
    await matcher.link('r1', {'ytid': 'y1'});
    await matcher.clear();
    expect(matcher.cachedLocal('r1'), isNull);
    expect(store.get('other'), 1);
  });
}
