import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:musify/services/library_sync/spotify/spotify_auth.dart';
import 'package:musify/services/library_sync/spotify/spotify_sync_provider.dart';
import 'package:musify/services/library_sync/sync_models.dart';
import 'package:musify/services/library_sync/track_matcher.dart';

const _clientId = '0123456789abcdef0123456789abcdef';

http.Response _json(Object body, [int status = 200, Map<String, String>? h]) =>
    http.Response(
      jsonEncode(body),
      status,
      headers: {'content-type': 'application/json', ...?h},
    );

Map _track(String id, {bool local = false}) => {
  'id': id,
  'name': 'Song $id',
  'type': 'track',
  'is_local': local,
  'duration_ms': 200000,
  'artists': [
    {'name': 'Artist'},
  ],
};

Future<SpotifyAuth> _signedIn(MemorySyncStore store, http.Client client) async {
  final auth = SpotifyAuth(store: store, client: client);
  await auth.setClientId(_clientId);
  await store.put('spotify:token', {
    'access': 'old',
    'refresh': 'refresh-1',
    'expiresAt': DateTime.now()
        .add(const Duration(hours: 1))
        .millisecondsSinceEpoch,
  });
  return auth;
}

void main() {
  test('client ID validation', () {
    expect(SpotifyAuth.isValidClientId(_clientId), isTrue);
    expect(SpotifyAuth.isValidClientId(' $_clientId '), isTrue);
    expect(SpotifyAuth.isValidClientId('secret'), isFalse);
  });

  test('PKCE challenge follows RFC 7636', () {
    // Example from RFC 7636, appendix B.
    expect(
      SpotifyAuth.codeChallenge('dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk'),
      'E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM',
    );
  });

  test('sign-in exchanges the code and keeps the refresh token', () async {
    final store = MemorySyncStore();
    late Map<String, String> tokenRequest;
    final client = MockClient((request) async {
      tokenRequest = request.bodyFields;
      return _json({
        'access_token': 'access',
        'refresh_token': 'refresh',
        'expires_in': 3600,
      });
    });
    final auth = SpotifyAuth(store: store, client: client);
    await auth.setClientId(_clientId);

    final url = await auth.beginAuthorization(spotifyMobileRedirectUri);
    expect(url.queryParameters['code_challenge_method'], 'S256');
    expect(url.queryParameters['client_id'], _clientId);
    final state = url.queryParameters['state']!;

    final callback = Uri.parse(
      '$spotifyMobileRedirectUri?code=abc&state=$state',
    );
    expect(auth.isCallback(callback), isTrue);
    expect(auth.isCallback(Uri.parse('musify://playlist/custom/x')), isFalse);
    await auth.completeAuthorization(callback);

    expect(tokenRequest['grant_type'], 'authorization_code');
    expect(tokenRequest['code'], 'abc');
    expect(tokenRequest['code_verifier'], isNotEmpty);
    expect(auth.isSignedIn, isTrue);
    expect(await auth.accessToken(), 'access');
  });

  test('a wrong state is refused', () async {
    final store = MemorySyncStore();
    final auth = SpotifyAuth(
      store: store,
      client: MockClient((_) async => fail('no request expected')),
    );
    await auth.setClientId(_clientId);
    await auth.beginAuthorization(spotifyMobileRedirectUri);
    expect(
      () => auth.completeAuthorization(
        Uri.parse('$spotifyMobileRedirectUri?code=abc&state=forged'),
      ),
      throwsA(isA<SyncAuthException>()),
    );
  });

  test('a revoked refresh token signs out', () async {
    final store = MemorySyncStore();
    final auth = await _signedIn(
      store,
      MockClient((_) async => _json({'error': 'invalid_grant'}, 400)),
    );
    expect(
      () => auth.accessToken(forceRefresh: true),
      throwsA(isA<SyncAuthException>()),
    );
    await Future<void>.delayed(Duration.zero);
    expect(auth.isSignedIn, isFalse);
  });

  group('SpotifySyncProvider', () {
    test('reads every page of liked songs and skips local files', () async {
      final store = MemorySyncStore();
      final client = MockClient((request) async {
        if (request.url.queryParameters['offset'] == '50') {
          return _json({
            'items': [
              {'track': _track('b')},
            ],
            'next': null,
          });
        }
        return _json({
          'items': [
            {'track': _track('a')},
            {'track': _track('local', local: true)},
          ],
          'next': 'https://api.spotify.com/v1/me/tracks?offset=50&limit=50',
        });
      });
      final provider = SpotifySyncProvider(
        auth: await _signedIn(store, client),
        client: client,
      );
      final tracks = await provider.fetchLikedTracks();
      expect(tracks.map((t) => t.id), ['a', 'b']);
    });

    test('playlist items use the new item key', () async {
      final store = MemorySyncStore();
      final client = MockClient((request) async {
        expect(request.url.path, '/v1/playlists/p/items');
        return _json({
          'items': [
            {'item': _track('a')},
            {'track': _track('b')},
            {'item': null},
          ],
        });
      });
      final provider = SpotifySyncProvider(
        auth: await _signedIn(store, client),
        client: client,
      );
      expect((await provider.fetchPlaylistTracks('p')).map((t) => t.id), [
        'a',
        'b',
      ]);
    });

    test('likes are saved in batches of 40 URIs', () async {
      final store = MemorySyncStore();
      final batches = <int>[];
      final client = MockClient((request) async {
        expect(request.method, 'PUT');
        batches.add(request.url.queryParameters['uris']!.split(',').length);
        return http.Response('', 200);
      });
      final provider = SpotifySyncProvider(
        auth: await _signedIn(store, client),
        client: client,
      );
      await provider.addLikedTracks([for (var i = 0; i < 90; i++) 'id$i']);
      expect(batches, [40, 40, 10]);
    });

    test('an expired token is refreshed once', () async {
      final store = MemorySyncStore();
      var apiCalls = 0;
      final client = MockClient((request) async {
        if (request.url.host == 'accounts.spotify.com') {
          return _json({'access_token': 'new', 'expires_in': 3600});
        }
        apiCalls++;
        if (request.headers['Authorization'] == 'Bearer old') {
          return _json({}, 401);
        }
        return _json({'id': 'me', 'display_name': 'Me'});
      });
      final provider = SpotifySyncProvider(
        auth: await _signedIn(store, client),
        client: client,
      );
      expect((await provider.fetchProfile()).name, 'Me');
      expect(apiCalls, 2);
      // The refresh token was not rotated: the old one is kept.
      expect((store.get('spotify:token') as Map)['refresh'], 'refresh-1');
    });

    test('a short 429 is waited for, a quota error stops', () async {
      final store = MemorySyncStore();
      var calls = 0;
      final waits = <Duration>[];
      final client = MockClient((request) async {
        calls++;
        if (calls == 1) return _json({}, 429, {'retry-after': '2'});
        if (calls == 2) return _json({'id': 'me'});
        return _json({'reason': 'QUOTA_EXCEEDED'}, 429, {'retry-after': '1'});
      });
      final provider = SpotifySyncProvider(
        auth: await _signedIn(store, client),
        client: client,
        wait: (d) async => waits.add(d),
      );
      await provider.fetchProfile();
      expect(waits, [const Duration(seconds: 2)]);
      expect(provider.fetchProfile, throwsA(isA<SyncRateLimitedException>()));
    });

    test('a user missing from User Management must reconnect', () async {
      final store = MemorySyncStore();
      final client = MockClient(
        (_) async => _json({
          'error': {
            'status': 403,
            'message': 'Check settings on developer.spotify.com/dashboard, the user may not be registered.',
          },
        }, 403),
      );
      final provider = SpotifySyncProvider(
        auth: await _signedIn(store, client),
        client: client,
      );
      expect(provider.fetchProfile, throwsA(isA<SyncAuthException>()));
    });

    test('findTrack picks the matching search result', () async {
      final store = MemorySyncStore();
      final client = MockClient((request) async {
        expect(request.url.queryParameters['limit'], '10');
        return _json({
          'tracks': {
            'items': [
              {
                ..._track('cover'),
                'artists': [
                  {'name': 'Cover Band'},
                ],
              },
              _track('right'),
            ],
          },
        });
      });
      final provider = SpotifySyncProvider(
        auth: await _signedIn(store, client),
        client: client,
      );
      final found = await provider.findTrack(
        const LocalTrack(
          ytid: 'y',
          title: 'Song right',
          artist: 'Artist',
          durationSeconds: 201,
        ),
      );
      expect(found?.id, 'right');
    });
  });
}
