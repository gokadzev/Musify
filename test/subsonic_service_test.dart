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

import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:musify/services/subsonic_service.dart';
import 'package:musify/utilities/song_source.dart';

const _server = SubsonicServer(
  url: 'http://nas.tailnet:4533/music',
  username: 'me',
  salt: 'abc',
  token: 'tok',
);

http.Response _ok(Map<String, dynamic> extra) => http.Response(
  jsonEncode({
    'subsonic-response': {'status': 'ok', 'version': '1.16.1', ...extra},
  }),
  200,
);

void main() {
  group('SubsonicServer', () {
    test('stores a salted MD5 token instead of the password', () {
      final server = SubsonicServer.withPassword(
        url: 'music.example.com/',
        username: ' me ',
        password: 'sesame',
        random: Random(1),
      );
      expect(server.url, 'https://music.example.com');
      expect(server.username, 'me');
      expect(server.salt, hasLength(12));
      expect(
        server.token,
        md5.convert(utf8.encode('sesame${server.salt}')).toString(),
      );
      expect(server.toMap().values, isNot(contains('sesame')));
      expect(SubsonicServer.fromMap(server.toMap())?.token, server.token);
    });

    test('keeps a sub-path and an explicit http scheme', () {
      final uri = _server.streamUri('42');
      expect(uri.scheme, 'http');
      expect(uri.path, '/music/rest/stream.view');
      expect(uri.queryParameters, {
        'u': 'me',
        't': 'tok',
        's': 'abc',
        'v': '1.16.1',
        'c': 'Musify',
        'id': '42',
      });
    });

    test('rejects incomplete stored data', () {
      expect(SubsonicServer.fromMap(null), isNull);
      expect(SubsonicServer.fromMap({'url': 'x', 'username': 'y'}), isNull);
    });
  });

  group('SubsonicClient', () {
    test('maps albums and songs to Musify entries', () async {
      final client = SubsonicClient(
        _server,
        httpClient: MockClient((request) async {
          expect(request.url.queryParameters['f'], 'json');
          switch (request.url.pathSegments.last) {
            case 'getAlbumList2.view':
              expect(request.url.queryParameters['offset'], '100');
              return _ok({
                'albumList2': {
                  'album': [
                    {
                      'id': 'al-1',
                      'name': 'Free Album',
                      'artist': 'Someone',
                      'coverArt': 'al-1',
                      'songCount': 2,
                    },
                  ],
                },
              });
            case 'getAlbum.view':
              expect(request.url.queryParameters['id'], 'al-1');
              return _ok({
                'album': {
                  'id': 'al-1',
                  'song': [
                    {
                      'id': 'tr-1',
                      'title': 'First',
                      'artist': 'Someone',
                      'album': 'Free Album',
                      'coverArt': 'al-1',
                      'duration': 187,
                    },
                    {'id': 'tr-2', 'title': 'No cover'},
                  ],
                },
              });
          }
          return http.Response('', 404);
        }),
      );

      final albums = await client.getAlbums(offset: 100);
      expect(albums.single['title'], 'Free Album');
      expect(albums.single['image'], contains('getCoverArt.view'));

      final songs = await client.getAlbumSongs('al-1');
      expect(songs, hasLength(2));
      expect(songs.first['ytid'], 'subsonic:tr-1');
      expect(songs.first['id'], 'subsonic:tr-1');
      expect(songs.first['duration'], 187);
      expect(songs.first['highResImage'], contains('size=600'));
      expect(songs.last['highResImage'], isNull);
      expect(songs.last.containsKey('duration'), isFalse);
    });

    test('reports the server error and flags bad credentials', () async {
      final client = SubsonicClient(
        _server,
        httpClient: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'subsonic-response': {
                'status': 'failed',
                'error': {'code': 40, 'message': 'Wrong username or password'},
              },
            }),
            200,
          ),
        ),
      );
      await expectLater(
        client.ping(),
        throwsA(
          isA<SubsonicException>()
              .having((e) => e.isAuthError, 'isAuthError', isTrue)
              .having((e) => e.message, 'message', contains('Wrong')),
        ),
      );
    });

    test('rejects a server that is not Subsonic', () async {
      final client = SubsonicClient(
        _server,
        httpClient: MockClient((_) async => http.Response('<html>', 200)),
      );
      await expectLater(client.ping(), throwsA(isA<SubsonicException>()));
    });
  });

  test('server tracks are not YouTube tracks', () {
    expect(isSubsonicSongId('subsonic:tr-1'), isTrue);
    expect(isNonYouTubeSongId('subsonic:tr-1'), isTrue);
    expect(isNonYouTubeSongId('local:abc'), isTrue);
    expect(isNonYouTubeSongId('dQw4w9WgXcQ'), isFalse);
    expect(isNonYouTubeSongId(null), isFalse);
  });
}
