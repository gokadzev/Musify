import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/services/playlists_manager.dart';

void main() {
  late Directory directory;

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp(
      'musify_playlist_mutations',
    );
    Hive.init(directory.path);
    for (final name in ['user', 'userNoBackup', 'settings', 'cache']) {
      await Hive.openBox(name);
    }
  });

  setUp(() {
    userCustomPlaylists.value = [];
    userLikedPlaylists.value = [];
    userPlaylistFolders.value = [];
    userPlaylists.value = [];
    pinnedPlaylistIds.value = [];
  });

  tearDownAll(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  test('duplicate removal and indexed removal preserve other copies', () {
    final playlist = {
      'ytid': 'mix',
      'title': 'Mix',
      'source': 'user-created',
      'list': [
        {'ytid': 'a'},
        {'ytid': 'a'},
        {'ytid': 'b'},
      ],
    };
    userCustomPlaylists.value = [playlist];

    final firstPlace = playlistSongPlaceAt(playlist, 0);
    expect(firstPlace, isNotNull);
    expect(firstPlace!.copies, 2);

    expect(
      removeSongFromPlaylist(playlist, firstPlace.song, removeOneAtIndex: 0),
      isTrue,
    );
    expect((playlist['list'] as List).map((song) => song['ytid']), ['a', 'b']);

    expect(restoreSongsInPlaylist(playlist, [firstPlace]), 1);
    expect((playlist['list'] as List).map((song) => song['ytid']), [
      'a',
      'a',
      'b',
    ]);

    expect(restoreSongsInPlaylist(playlist, [firstPlace]), 0);
  });

  test('wrong indexed removal is rejected', () {
    final playlist = {
      'ytid': 'mix',
      'source': 'user-created',
      'list': [
        {'ytid': 'a'},
        {'ytid': 'b'},
      ],
    };
    userCustomPlaylists.value = [playlist];

    expect(
      removeSongFromPlaylist(playlist, {'ytid': 'a'}, removeOneAtIndex: 1),
      isFalse,
    );
    expect((playlist['list'] as List).map((song) => song['ytid']), ['a', 'b']);
  });

  test('playlist folder lifecycle moves and restores playlists', () {
    expect(createPlaylistFolder('  Rock  '), 'Added successfully');
    final folder = userPlaylistFolders.value.single;
    final folderId = folder['id'] as String;
    expect(folder['name'], 'Rock');

    expect(
      renamePlaylistFolder(folderId, 'Rock mix'),
      'Folder updated successfully',
    );
    expect(renamePlaylistFolder(folderId, ''), 'Please enter a folder name');

    final custom = {
      'ytid': 'custom',
      'title': 'Custom',
      'source': 'user-created',
      'list': <dynamic>[],
    };
    userCustomPlaylists.value = [custom];

    expect(createPlaylistFolder('Jazz'), 'Added successfully');

    expect(renamePlaylistFolder(folderId, 'Jazz'), 'Folder already exists');

    expect(getPlaylistsInFolder(folderId), isEmpty);
    expect(deletePlaylistFolder(folderId), 'Folder deleted successfully');
  });

  test('removing a pinned custom playlist removes every library reference', () {
    final custom = {
      'ytid': 'custom',
      'title': 'Custom',
      'source': 'user-created',
      'list': <dynamic>[],
    };
    userCustomPlaylists.value = [custom];
    userLikedPlaylists.value = [custom];
    pinnedPlaylistIds.value = ['custom'];
    userPlaylistFolders.value = [
      {
        'id': 'folder',
        'name': 'Folder',
        'playlists': [custom],
      },
    ];

    removeUserCustomPlaylist(custom);

    expect(userCustomPlaylists.value, isEmpty);
    expect(userLikedPlaylists.value, isEmpty);
    expect(pinnedPlaylistIds.value, isEmpty);
    expect(userPlaylistFolders.value.single['playlists'], isEmpty);
  });
}
