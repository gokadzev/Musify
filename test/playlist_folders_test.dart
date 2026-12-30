import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:musify/services/playlists_manager.dart';

void main() {
  test('folder filtering keeps the source-specific playlist rules', () async {
    final directory = await Directory.systemTemp.createTemp(
      'musify_playlist_folders',
    );
    Hive.init(directory.path);
    for (final name in ['user', 'userNoBackup', 'settings', 'cache']) {
      await Hive.openBox(name);
    }
    addTearDown(() async {
      await Hive.close();
      await directory.delete(recursive: true);
    });

    final page = {
      'metadata': {
        'playlistMetadataRenderer': {'title': 'Playlist'},
      },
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
                              'playlistVideoListRenderer': {
                                'contents': [
                                  {
                                    'playlistVideoRenderer': {
                                      'videoId': 'dQw4w9WgXcQ',
                                    },
                                  },
                                ],
                              },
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
    final client = MockClient((request) async {
      expect(request.method, 'GET');
      return http.Response(
        '<script>var ytInitialData = ${jsonEncode(page)};</script>',
        200,
        request: request,
      );
    });
    addTearDown(client.close);

    await http.runWithClient(() async {
      userCustomPlaylists.value = [
        {'ytid': 'PLinside'},
        {'ytid': 'PLother'},
        {'ytid': 'PLvisible'},
        {'title': 'no id'},
      ];
      userPlaylists.value = ['PLinside', 'PLother', 'PLvisible'];
      userPlaylistFolders.value = [
        {
          'playlists': [
            {'ytid': ' PLinside ', 'source': 'user-youtube'},
            {'ytid': 'PLother', 'source': 'user-created'},
            {'ytid': ''},
            'invalid',
          ],
        },
        {'name': 'empty'},
      ];

      expect(getPlaylistsNotInFolders().map((playlist) => playlist['ytid']), [
        'PLvisible',
        null,
      ]);
      final youtube = await getUserPlaylistsNotInFolders();
      expect(youtube.map((playlist) => playlist['ytid']), [
        'PLother',
        'PLvisible',
      ]);
    }, () => client);
  });
}
