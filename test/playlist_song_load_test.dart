import 'package:flutter_test/flutter_test.dart';
import 'package:musify/services/playlist_song_load.dart';

void main() {
  test('failed retries keep the longest partial list until a complete load', () {
    final playlist = <String, dynamic>{'list': <String>[]};

    applyPlaylistSongLoad(
      playlist,
      songs: ['one', 'two', 'three'],
      isPartial: true,
    );
    expect(playlist['playlistSongsIncomplete'], isTrue);

    applyPlaylistSongLoad(playlist, songs: ['one'], isPartial: true);
    expect(playlist['list'], ['one', 'two', 'three']);
    expect(playlist['playlistSongsIncomplete'], isTrue);

    applyPlaylistSongLoad(
      playlist,
      songs: ['one', 'two', 'three', 'four'],
      isPartial: true,
    );
    expect(playlist['list'], ['one', 'two', 'three', 'four']);

    applyPlaylistSongLoad(playlist, songs: ['one'], isPartial: false);
    expect(playlist['list'], ['one']);
    expect(playlist.containsKey('playlistSongsIncomplete'), isFalse);
  });

  test('an empty failed retry does not erase the previous partial list', () {
    final playlist = <String, dynamic>{
      'list': ['one'],
      'playlistSongsIncomplete': true,
    };
    applyPlaylistSongLoad(playlist, songs: [], isPartial: true);
    expect(playlist['list'], ['one']);
    expect(playlist['playlistSongsIncomplete'], isTrue);
  });
}
