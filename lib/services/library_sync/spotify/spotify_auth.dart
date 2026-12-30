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
import 'package:http/http.dart' as http;
import 'package:musify/services/library_sync/sync_models.dart';
import 'package:musify/services/library_sync/track_matcher.dart';

/// Redirect URI used on Android: the app registers the `musify` scheme.
const spotifyMobileRedirectUri = 'musify://spotify-callback';

/// Redirect URI used on desktop: a local server answers it once.
const spotifyDesktopRedirectPort = 43821;
const spotifyDesktopRedirectUri =
    'http://127.0.0.1:$spotifyDesktopRedirectPort/callback';

const spotifyScopes = [
  'user-library-read',
  'user-library-modify',
  'playlist-read-private',
  'playlist-read-collaborative',
  'playlist-modify-private',
  'playlist-modify-public',
];

const _authorizeUrl = 'https://accounts.spotify.com/authorize';
const _tokenUrl = 'https://accounts.spotify.com/api/token';

/// Sign-in with Authorization Code + PKCE. Each user brings the client ID of
/// their own Spotify developer app, so there is no client secret and no
/// Musify server involved. Tokens are kept in [store], which is not part of
/// backups.
class SpotifyAuth {
  SpotifyAuth({
    required this.store,
    http.Client? client,
    DateTime Function()? now,
  }) : _client = client ?? http.Client(),
       _now = now ?? DateTime.now;

  final SyncStore store;
  final http.Client _client;
  final DateTime Function() _now;

  static const _clientIdKey = 'spotify:clientId';
  static const _tokenKey = 'spotify:token';
  static const _pendingKey = 'spotify:pending';

  String? get clientId => store.get(_clientIdKey)?.toString();

  Future<void> setClientId(String clientId) =>
      store.put(_clientIdKey, clientId.trim());

  bool get isSignedIn {
    final token = store.get(_tokenKey);
    return token is Map && token['refresh'] != null;
  }

  /// Whether [value] looks like a Spotify client ID (32 hex characters).
  static bool isValidClientId(String value) =>
      RegExp(r'^[0-9a-fA-F]{32}$').hasMatch(value.trim());

  /// Starts a sign-in and returns the page to open in the browser.
  Future<Uri> beginAuthorization(String redirectUri) async {
    final id = clientId;
    if (id == null || id.isEmpty) {
      throw const SyncAuthException('Missing client ID');
    }
    final verifier = _randomString(64);
    final state = _randomString(16);
    await store.put(_pendingKey, {
      'verifier': verifier,
      'state': state,
      'redirect': redirectUri,
    });
    return Uri.parse(_authorizeUrl).replace(
      queryParameters: {
        'client_id': id,
        'response_type': 'code',
        'redirect_uri': redirectUri,
        'code_challenge_method': 'S256',
        'code_challenge': codeChallenge(verifier),
        'scope': spotifyScopes.join(' '),
        'state': state,
      },
    );
  }

  /// Whether [uri] is the answer to a sign-in started here.
  bool isCallback(Uri uri) {
    final pending = store.get(_pendingKey);
    if (pending is! Map) return false;
    final redirect = Uri.parse(pending['redirect'].toString());
    return uri.scheme == redirect.scheme &&
        uri.host == redirect.host &&
        uri.path == redirect.path;
  }

  /// Finishes the sign-in with the redirect Spotify sent back.
  Future<void> completeAuthorization(Uri callback) async {
    final pending = store.get(_pendingKey);
    if (pending is! Map) {
      throw const SyncAuthException('No sign-in in progress');
    }
    if (callback.queryParameters['state'] != pending['state']) {
      throw const SyncAuthException('State mismatch');
    }
    final error = callback.queryParameters['error'];
    if (error != null) throw SyncAuthException(error);
    final code = callback.queryParameters['code'];
    if (code == null) throw const SyncAuthException('Missing code');

    await _requestToken({
      'grant_type': 'authorization_code',
      'code': code,
      'redirect_uri': pending['redirect'].toString(),
      'client_id': clientId!,
      'code_verifier': pending['verifier'].toString(),
    });
    await store.delete(_pendingKey);
  }

  /// A valid access token, refreshed when it is about to expire.
  Future<String> accessToken({bool forceRefresh = false}) async {
    final token = store.get(_tokenKey);
    if (token is! Map || token['refresh'] == null) {
      throw const SyncAuthException('Not signed in');
    }
    final expiresAt = DateTime.fromMillisecondsSinceEpoch(
      token['expiresAt'] as int? ?? 0,
    );
    if (!forceRefresh &&
        token['access'] != null &&
        _now().isBefore(expiresAt.subtract(const Duration(minutes: 1)))) {
      return token['access'].toString();
    }
    return _requestToken({
      'grant_type': 'refresh_token',
      'refresh_token': token['refresh'].toString(),
      'client_id': clientId ?? '',
    });
  }

  Future<String> _requestToken(Map<String, String> body) async {
    final response = await _client.post(
      Uri.parse(_tokenUrl),
      headers: {'Content-Type': 'application/x-www-form-urlencoded'},
      body: body,
    );
    if (response.statusCode == 429 || response.statusCode >= 500) {
      throw const SyncRateLimitedException();
    }
    final json = _decode(response.body);
    if (response.statusCode != 200 || json['access_token'] == null) {
      final error = json['error']?.toString() ?? 'HTTP ${response.statusCode}';
      if (error == 'invalid_grant') await signOut();
      throw SyncAuthException(error);
    }
    final previous = store.get(_tokenKey);
    final expiresIn = json['expires_in'] as int? ?? 3600;
    await store.put(_tokenKey, {
      'access': json['access_token'],
      // Spotify may or may not send a new refresh token; keep the old one.
      'refresh':
          json['refresh_token'] ??
          (previous is Map ? previous['refresh'] : null),
      'expiresAt': _now()
          .add(Duration(seconds: expiresIn))
          .millisecondsSinceEpoch,
    });
    return json['access_token'].toString();
  }

  Future<void> signOut() async {
    await store.delete(_tokenKey);
    await store.delete(_pendingKey);
  }

  static Map _decode(String body) {
    try {
      final value = jsonDecode(body);
      return value is Map ? value : const {};
    } on FormatException {
      return const {};
    }
  }

  static String codeChallenge(String verifier) => base64Url
      .encode(sha256.convert(ascii.encode(verifier)).bytes)
      .replaceAll('=', '');

  static String _randomString(int length) {
    const chars =
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
    final random = Random.secure();
    return List.generate(
      length,
      (_) => chars[random.nextInt(chars.length)],
    ).join();
  }
}
