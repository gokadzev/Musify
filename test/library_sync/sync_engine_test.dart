import 'package:flutter_test/flutter_test.dart';
import 'package:musify/services/library_sync/sync_engine.dart';
import 'package:musify/services/library_sync/sync_models.dart';
import 'package:musify/services/library_sync/track_matcher.dart';

RemoteTrack _remote(String id) =>
    RemoteTrack(id: id, title: 'Title $id', artists: ['Artist']);

Map _song(String ytid) => {'ytid': ytid, 'title': 'Song $ytid', 'artist': 'A'};

class FakeProvider implements LibrarySyncProvider {
  final liked = <String>[];
  final playlists = <String, List<String>>{};

  /// Musify id -> remote id found by search.
  final searchable = <String, String>{};
  int created = 0;

  @override
  String get id => 'fake';

  @override
  Future<List<RemoteTrack>> fetchLikedTracks() async =>
      liked.map(_remote).toList();

  @override
  Future<void> addLikedTracks(List<String> remoteIds) async =>
      liked.insertAll(0, remoteIds);

  @override
  Future<void> removeLikedTracks(List<String> remoteIds) async =>
      liked.removeWhere(remoteIds.contains);

  @override
  Future<List<RemotePlaylist>> fetchPlaylists() async => [
    for (final id in playlists.keys)
      RemotePlaylist(id: id, name: id, isOwnedByUser: true),
  ];

  @override
  Future<List<RemoteTrack>> fetchPlaylistTracks(String playlistId) async =>
      playlists[playlistId]!.map(_remote).toList();

  @override
  Future<void> addPlaylistTracks(String playlistId, List<String> ids) async =>
      playlists[playlistId]!.addAll(ids);

  @override
  Future<void> removePlaylistTracks(
    String playlistId,
    List<String> ids,
  ) async => playlists[playlistId]!.removeWhere(ids.contains);

  @override
  Future<RemotePlaylist> createPlaylist(String name) async {
    final id = 'sp${++created}';
    playlists[id] = [];
    return RemotePlaylist(id: id, name: name, isOwnedByUser: true);
  }

  @override
  Future<RemoteTrack?> findTrack(LocalTrack track) async {
    final id = searchable[track.ytid];
    return id == null ? null : _remote(id);
  }
}

class FakeLibrary implements LocalSyncLibrary {
  final liked = <Map>[];
  final playlists = <String, List<Map>>{};
  int created = 0;

  @override
  List<Map> likedSongs() => List.of(liked);

  @override
  Future<void> addLikedSongs(List<Map> songs) async =>
      liked.insertAll(0, songs);

  @override
  Future<void> removeLikedSongs(List<String> ytids) async =>
      liked.removeWhere((s) => ytids.contains(s['ytid']));

  @override
  List<Map>? playlistSongs(String playlistId) =>
      playlists[playlistId] == null ? null : List.of(playlists[playlistId]!);

  @override
  Future<String> createPlaylist(String name) async {
    final id = 'mp${++created}';
    playlists[id] = [];
    return id;
  }

  @override
  Future<void> addPlaylistSongs(String playlistId, List<Map> songs) async =>
      playlists[playlistId]!.addAll(songs);

  @override
  Future<void> removePlaylistSongs(String id, List<String> ytids) async =>
      playlists[id]!.removeWhere((s) => ytids.contains(s['ytid']));
}

void main() {
  late FakeProvider provider;
  late FakeLibrary library;
  late MemorySyncStore store;
  late Map<String, String?> youtube;
  late LibrarySyncEngine engine;

  List<String> likedIds() =>
      library.liked.map((s) => s['ytid'] as String).toList();

  setUp(() {
    provider = FakeProvider();
    library = FakeLibrary();
    store = MemorySyncStore();
    // Remote id -> YouTube id (null: not found).
    youtube = {};
    engine = LibrarySyncEngine(
      provider: provider,
      library: library,
      store: store,
      searchLocal: (track) async {
        final ytid = youtube[track.id];
        return ytid == null ? null : _song(ytid);
      },
    );
  });

  test('liked songs: merge, then mirror removals both ways', () async {
    provider.liked.addAll(['r1', 'r2', 'r4']);
    youtube.addAll({'r1': 'y1', 'r2': null, 'r4': 'y4'});
    library.liked.addAll([_song('y3')]);
    provider.searchable['y3'] = 'r3';

    var (report, _) = await engine.run([const SyncCollection.liked()]);
    expect(likedIds(), unorderedEquals(['y1', 'y4', 'y3']));
    expect(provider.liked, unorderedEquals(['r1', 'r2', 'r3', 'r4']));
    expect(report.addedLocal, 2);
    expect(report.addedRemote, 1);
    expect(report.unmatched, ['Title r2 - Artist']);

    // Unliked in Musify, removed from Spotify; removed on Spotify, unliked
    // in Musify.
    library.liked.removeWhere((s) => s['ytid'] == 'y1');
    provider.liked.remove('r3');
    (report, _) = await engine.run([const SyncCollection.liked()]);
    expect(provider.liked, unorderedEquals(['r2', 'r4']));
    expect(likedIds(), ['y4']);
    expect(report.removedRemote, 1);
    expect(report.removedLocal, 1);

    // Nothing changed: nothing to do, and no new search for r2 yet.
    (report, _) = await engine.run([const SyncCollection.liked()]);
    expect(report.changes, 0);
  });

  test('the same song added on both sides is linked, not duplicated', () async {
    provider.liked.add('r1');
    youtube['r1'] = 'y1';
    library.liked.add(_song('y1'));

    final (report, _) = await engine.run([const SyncCollection.liked()]);
    expect(report.changes, 0);
    expect(provider.liked, ['r1']);
    expect(likedIds(), ['y1']);
  });

  test('a Spotify playlist gets a Musify playlist and stays in sync', () async {
    provider.playlists['p'] = ['r1'];
    youtube['r1'] = 'y1';

    final (_, updated) = await engine.run([
      const SyncCollection.playlist(name: 'Road', remoteId: 'p'),
    ]);
    final localId = updated.single.localId!;
    expect(library.playlists[localId]!.map((s) => s['ytid']), ['y1']);

    library.playlists[localId]!.add(_song('y2'));
    provider.searchable['y2'] = 'r2';
    await engine.run(updated);
    expect(provider.playlists['p'], ['r1', 'r2']);
  });

  test('a Musify playlist is created on the service', () async {
    library.playlists['mine'] = [_song('y1')];
    provider.searchable['y1'] = 'r1';

    final (_, updated) = await engine.run([
      const SyncCollection.playlist(name: 'Mine', localId: 'mine'),
    ]);
    final remoteId = updated.single.remoteId!;
    expect(provider.playlists[remoteId], ['r1']);

    // The next run uses the new key and changes nothing.
    final (report, _) = await engine.run(updated);
    expect(report.changes, 0);
  });

  test('a playlist deleted in Musify is skipped, not recreated', () async {
    provider.playlists['p'] = ['r1'];
    final (report, _) = await engine.run([
      const SyncCollection.playlist(name: 'Gone', remoteId: 'p', localId: 'x'),
    ]);
    expect(report.skippedCollections, ['Gone']);
    expect(library.playlists, isEmpty);
  });

  test('a rate limit stops the run and keeps finished work', () async {
    provider.liked.addAll(['r1', 'r2']);
    youtube['r1'] = 'y1';
    var limited = true;
    engine = LibrarySyncEngine(
      provider: provider,
      library: library,
      store: store,
      searchLocal: (track) async {
        if (track.id == 'r2' && limited) throw const SyncRateLimitedException();
        return _song(youtube[track.id] ?? 'y2');
      },
    );

    var (report, _) = await engine.run([const SyncCollection.liked()]);
    expect(report.rateLimited, isTrue);
    expect(engine.loadBase(const SyncCollection.liked()).length, 1);

    limited = false;
    (report, _) = await engine.run([const SyncCollection.liked()]);
    expect(report.rateLimited, isFalse);
    expect(likedIds(), containsAll(['y1', 'y2']));
  });

  test('an auth error is rethrown', () async {
    final failing = _AuthFailingProvider();
    final engine = LibrarySyncEngine(
      provider: failing,
      library: library,
      store: store,
      searchLocal: (_) async => null,
    );
    expect(
      () => engine.run([const SyncCollection.liked()]),
      throwsA(isA<SyncAuthException>()),
    );
  });
}

class _AuthFailingProvider extends FakeProvider {
  @override
  Future<List<RemoteTrack>> fetchLikedTracks() async =>
      throw const SyncAuthException('revoked');
}
