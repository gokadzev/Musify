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

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:musify/services/library_sync/spotify/spotify_auth.dart';
import 'package:musify/services/library_sync/sync_models.dart';
import 'package:musify/services/library_sync/track_similarity.dart';

const _apiBase = 'https://api.spotify.com/v1';

/// Waits longer than this are not waited for: the sync stops and is tried
/// again later.
const _maxRetryWait = Duration(seconds: 30);

/// Spotify Web API calls the sync needs, with the limits of the Personal
/// tier (formerly Development Mode) in mind.
class SpotifySyncProvider implements LibrarySyncProvider {
  SpotifySyncProvider({
    required this.auth,
    http.Client? client,
    Future<void> Function(Duration)? wait,
  }) : _client = client ?? http.Client(),
       _wait = wait ?? Future<void>.delayed;

  final SpotifyAuth auth;
  final http.Client _client;
  final Future<void> Function(Duration) _wait;

  String? _userId;

  @override
  String get id => 'spotify';

  /// The signed-in account: its id and display name.
  Future<({String id, String name})> fetchProfile() async {
    final json = await _request('GET', '/me');
    _userId = json['id']?.toString();
    return (
      id: _userId ?? '',
      name: json['display_name']?.toString() ?? _userId ?? '',
    );
  }

  Future<Map> _request(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
  }) async {
    final uri = path.startsWith('http')
        ? Uri.parse(path)
        : Uri.parse('$_apiBase$path').replace(queryParameters: query);
    var refreshed = false;

    for (var attempt = 0; ; attempt++) {
      final token = await auth.accessToken();
      final request = http.Request(method, uri)
        ..headers['Authorization'] = 'Bearer $token';
      if (body != null) {
        request.headers['Content-Type'] = 'application/json';
        request.body = jsonEncode(body);
      }
      final response = await http.Response.fromStream(
        await _client.send(request),
      );
      final status = response.statusCode;
      if (status >= 200 && status < 300) {
        if (response.body.isEmpty) return const {};
        final decoded = jsonDecode(response.body);
        return decoded is Map ? decoded : const {};
      }

      if (status == 401 && !refreshed) {
        refreshed = true;
        await auth.accessToken(forceRefresh: true);
        continue;
      }
      if (status == 429 || status >= 500) {
        final retryAfter = Duration(
          seconds: int.tryParse(response.headers['retry-after'] ?? '') ?? 5,
        );
        final quotaExceeded = response.body.contains('QUOTA_EXCEEDED');
        if (quotaExceeded || attempt >= 2 || retryAfter > _maxRetryWait) {
          throw SyncRateLimitedException(retryAfter);
        }
        await _wait(retryAfter);
        continue;
      }
      if (status == 401 ||
          (status == 403 && response.body.contains('registered'))) {
        // A user missing from the developer app's User Management list gets
        // "the user may not be registered".
        throw SyncAuthException(_errorMessage(response.body, status));
      }
      throw SpotifyApiException(status, _errorMessage(response.body, status));
    }
  }

  static String _errorMessage(String body, int status) {
    try {
      final json = jsonDecode(body);
      final error = json is Map ? json['error'] : null;
      if (error is Map && error['message'] != null) {
        return error['message'].toString();
      }
    } on FormatException {
      // Not JSON.
    }
    return 'HTTP $status';
  }

  /// Follows `next` links until every page of [path] is read.
  Future<List<Map>> _pages(String path, Map<String, String> query) async {
    final items = <Map>[];
    String? next;
    var json = await _request('GET', path, query: query);
    while (true) {
      items.addAll((json['items'] as List? ?? const []).whereType<Map>());
      next = json['next']?.toString();
      if (next == null || next.isEmpty) break;
      json = await _request('GET', next);
    }
    return items;
  }

  static RemoteTrack? _track(Map? json) {
    if (json == null || json['id'] == null) return null;
    if (json['is_local'] == true) return null;
    if (json['type'] != null && json['type'] != 'track') return null;
    final externalIds = json['external_ids'];
    return RemoteTrack(
      id: json['id'].toString(),
      title: json['name']?.toString() ?? '',
      artists: [
        for (final artist in (json['artists'] as List? ?? const []))
          if (artist is Map && artist['name'] != null)
            artist['name'].toString(),
      ],
      durationMs: json['duration_ms'] as int?,
      isrc: externalIds is Map ? externalIds['isrc']?.toString() : null,
    );
  }

  static String _uri(String trackId) => 'spotify:track:$trackId';

  static Iterable<List<T>> _chunks<T>(List<T> items, int size) sync* {
    for (var i = 0; i < items.length; i += size) {
      yield items.sublist(i, i + size > items.length ? items.length : i + size);
    }
  }

  @override
  Future<List<RemoteTrack>> fetchLikedTracks() async {
    final items = await _pages('/me/tracks', {'limit': '50'});
    return [
      for (final item in items)
        if (_track(item['track'] as Map?) case final track?) track,
    ];
  }

  @override
  Future<void> addLikedTracks(List<String> remoteIds) async {
    for (final chunk in _chunks(remoteIds, 40)) {
      await _request(
        'PUT',
        '/me/library',
        query: {'uris': chunk.map(_uri).join(',')},
      );
    }
  }

  @override
  Future<void> removeLikedTracks(List<String> remoteIds) async {
    for (final chunk in _chunks(remoteIds, 40)) {
      await _request(
        'DELETE',
        '/me/library',
        query: {'uris': chunk.map(_uri).join(',')},
      );
    }
  }

  @override
  Future<List<RemotePlaylist>> fetchPlaylists() async {
    if (_userId == null) await fetchProfile();
    final items = await _pages('/me/playlists', {'limit': '50'});
    return [
      for (final item in items)
        if (item['id'] != null)
          RemotePlaylist(
            id: item['id'].toString(),
            name: item['name']?.toString() ?? '',
            isOwnedByUser:
                (item['owner'] as Map?)?['id']?.toString() == _userId ||
                item['collaborative'] == true,
            trackCount:
                ((item['items'] ?? item['tracks']) as Map?)?['total'] as int?,
            imageUrl: (item['images'] as List?)
                ?.whereType<Map>()
                .firstOrNull?['url']
                ?.toString(),
          ),
    ];
  }

  @override
  Future<List<RemoteTrack>> fetchPlaylistTracks(String playlistId) async {
    final items = await _pages('/playlists/$playlistId/items', {
      'limit': '100',
      'additional_types': 'track',
    });
    return [
      for (final item in items)
        if (_track((item['item'] ?? item['track']) as Map?) case final track?)
          track,
    ];
  }

  @override
  Future<void> addPlaylistTracks(
    String playlistId,
    List<String> remoteIds,
  ) async {
    for (final chunk in _chunks(remoteIds, 100)) {
      await _request(
        'POST',
        '/playlists/$playlistId/items',
        body: {'uris': chunk.map(_uri).toList()},
      );
    }
  }

  @override
  Future<void> removePlaylistTracks(
    String playlistId,
    List<String> remoteIds,
  ) async {
    for (final chunk in _chunks(remoteIds, 100)) {
      await _request(
        'DELETE',
        '/playlists/$playlistId/items',
        body: {
          'items': [
            for (final id in chunk) {'uri': _uri(id)},
          ],
        },
      );
    }
  }

  @override
  Future<RemotePlaylist> createPlaylist(String name) async {
    final json = await _request(
      'POST',
      '/me/playlists',
      body: {'name': name, 'public': false},
    );
    return RemotePlaylist(
      id: json['id'].toString(),
      name: json['name']?.toString() ?? name,
      isOwnedByUser: true,
      trackCount: 0,
    );
  }

  @override
  Future<RemoteTrack?> findTrack(LocalTrack track) async {
    if (track.title.trim().isEmpty) return null;
    final fielded = track.artist.isEmpty
        ? 'track:${track.title}'
        : 'track:${track.title} artist:${track.artist}';
    for (final query in [fielded, '${track.title} ${track.artist}'.trim()]) {
      final json = await _request(
        'GET',
        '/search',
        query: {
          'q': query.length > 250 ? query.substring(0, 250) : query,
          'type': 'track',
          'limit': '10',
        },
      );
      final items = ((json['tracks'] as Map?)?['items'] as List? ?? const [])
          .whereType<Map>()
          .map(_track)
          .whereType<RemoteTrack>();
      final best = pickBestRemoteMatch(track, items);
      if (best != null) return best;
    }
    return null;
  }
}

class SpotifyApiException implements Exception {
  const SpotifyApiException(this.statusCode, this.message);

  final int statusCode;
  final String message;

  @override
  String toString() => 'SpotifyApiException($statusCode): $message';
}
