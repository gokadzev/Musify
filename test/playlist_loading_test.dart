import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/playlist_song_load.dart';
import 'package:musify/services/playlists_manager.dart';

class _UnmountedContext extends Fake implements BuildContext {
  @override
  bool get mounted => false;
}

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

  test('empty playlist results are retried while non-empty results stay cached',
      () async {
    final directory = await Directory.systemTemp.createTemp('playlist_cache');
    Hive.init(directory.path);
    for (final name in ['user', 'userNoBackup', 'settings', 'cache']) {
      await Hive.openBox(name);
    }
    addTearDown(() async {
      await Hive.close();
      await directory.delete(recursive: true);
    });

    final requests = <String, int>{};
    final client = MockClient((request) async {
      if (request.method == 'GET') {
        return http.Response(
          '<script>var ytInitialData = ${jsonEncode(_webEmpty())};</script>',
          200,
          request: request,
        );
      }

      final body = jsonDecode(request.body) as Map<String, dynamic>;
      final rawId = body['browseId'] as String;
      final id = rawId.startsWith('VL') ? rawId.substring(2) : rawId;
      requests[id] = (requests[id] ?? 0) + 1;
      final isUnreadable = id == 'PLretry' && requests[id] == 1;
      final rows = id == 'PLempty'
          ? <Map<String, dynamic>>[]
          : [_video(readable: !isUnreadable)];
      return http.Response(
        jsonEncode(_musicPlaylist(rows)),
        200,
        request: request,
      );
    });
    addTearDown(client.close);

    await http.runWithClient(() async {
      await addOrUpdateData<List>('cache', 'playlistSongsPLlegacy', []);
      final legacy = await getSongsFromPlaylist('PLlegacy');
      expect(legacy, hasLength(1));
      expect(requests['PLlegacy'], 1);

      expect(await getSongsFromPlaylist('PLretry'), isEmpty);
      expect(await getData('cache', 'playlistSongsPLretry'), isNull);
      expect(await getSongsFromPlaylist('PLretry'), hasLength(1));
      expect(requests['PLretry'], 2);
      expect(await getSongsFromPlaylist('PLretry'), hasLength(1));
      expect(requests['PLretry'], 2);

      await addOrUpdateData<List>('cache', 'playlistSongsPLempty', [
        {'ytid': 'old'},
      ]);
      final playlist = <String, dynamic>{
        'ytid': 'PLempty',
        'list': [
          {'ytid': 'old'},
        ],
      };
      playlists.add(playlist);
      addTearDown(() => playlists.remove(playlist));
      await updatePlaylistList(_UnmountedContext(), 'PLempty');
      expect(playlist['list'], isEmpty);
      expect(await getData('cache', 'playlistSongsPLempty'), isNull);
      expect(Hive.box('cache').get('playlistSongsPLempty_date'), isNull);

      final beforeEmptyRetry = requests['PLempty']!;
      expect(await getSongsFromPlaylist('PLempty'), isEmpty);
      expect(requests['PLempty'], greaterThan(beforeEmptyRetry));
      final afterEmptyRetry = requests['PLempty']!;
      expect(await getSongsFromPlaylist('PLempty'), isEmpty);
      expect(requests['PLempty'], greaterThan(afterEmptyRetry));
    }, () => client);
  });
}

Map<String, dynamic> _musicPlaylist(List<Map<String, dynamic>> rows) => {
  'contents': {
    'twoColumnBrowseResultsRenderer': {
      'secondaryContents': {
        'sectionListRenderer': {
          'contents': [
            {
              'musicPlaylistShelfRenderer': {'contents': rows},
            },
          ],
        },
      },
    },
  },
};

Map<String, dynamic> _webEmpty() => {
  'contents': {
    'twoColumnBrowseResultsRenderer': {
      'tabs': [
        {
          'tabRenderer': {
            'content': {
              'sectionListRenderer': {
                'contents': [
                  {
                    'itemSectionRenderer': {
                      'contents': [
                        {
                          'playlistVideoListRenderer': {'contents': []},
                        },
                      ],
                    },
                  },
                ],
              },
            },
          },
        },
      ],
    },
  },
};

Map<String, dynamic> _video({required bool readable}) => {
  'playlistVideoRenderer': {
    'videoId': 'jNQXAC9IVRw',
    'title': {
      'runs': [
        {'text': 'Test video'},
      ],
    },
    if (readable)
      'ownerText': {
        'runs': [
          {
            'text': 'Test channel',
            'navigationEndpoint': {
              'browseEndpoint': {'browseId': 'UC4QobU6STFB0P71PMvOGN5A'},
            },
          },
        ],
      },
  },
};
