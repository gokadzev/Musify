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
import 'package:flutter/foundation.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:http/http.dart' as http;

/// Prefix of tracks that come from the user's Subsonic-compatible server
/// (Navidrome, Gonic, Airsonic, Ampache, Nextcloud Music...).
const subsonicSongPrefix = 'subsonic:';

const _storageKey = 'subsonicServer';
const _apiVersion = '1.16.1';
const _clientName = 'Musify';
const _timeout = Duration(seconds: 15);

/// Albums fetched per [SubsonicClient.getAlbums] call.
const subsonicAlbumPageSize = 100;

bool isSubsonicSongId(Object? ytid) =>
    ytid is String && ytid.startsWith(subsonicSongPrefix);

/// Connection to one server. Only a salted token is kept, never the password.
@immutable
class SubsonicServer {
  const SubsonicServer({
    required this.url,
    required this.username,
    required this.salt,
    required this.token,
  });

  factory SubsonicServer.withPassword({
    required String url,
    required String username,
    required String password,
    Random? random,
  }) {
    final rng = random ?? Random.secure();
    final salt = List.generate(
      12,
      (_) => rng.nextInt(16).toRadixString(16),
    ).join();
    return SubsonicServer(
      url: normalizeSubsonicUrl(url),
      username: username.trim(),
      salt: salt,
      token: md5.convert(utf8.encode(password + salt)).toString(),
    );
  }

  static SubsonicServer? fromMap(Object? raw) {
    if (raw is! Map) return null;
    final url = raw['url'], user = raw['username'];
    final salt = raw['salt'], token = raw['token'];
    if (url is! String || user is! String) return null;
    if (salt is! String || token is! String) return null;
    return SubsonicServer(url: url, username: user, salt: salt, token: token);
  }

  final String url;
  final String username;
  final String salt;
  final String token;

  Map<String, String> toMap() => {
    'url': url,
    'username': username,
    'salt': salt,
    'token': token,
  };

  Map<String, String> get _authParams => {
    'u': username,
    't': token,
    's': salt,
    'v': _apiVersion,
    'c': _clientName,
  };

  Uri endpoint(String method, [Map<String, String> params = const {}]) {
    final base = Uri.parse(url);
    final segments = [
      ...base.pathSegments.where((s) => s.isNotEmpty),
      'rest',
      '$method.view',
    ];
    return base.replace(
      pathSegments: segments,
      queryParameters: {..._authParams, ...params},
    );
  }

  Uri streamUri(String songId) => endpoint('stream', {'id': songId});

  Uri coverArtUri(String coverArtId, {int size = 600}) =>
      endpoint('getCoverArt', {'id': coverArtId, 'size': '$size'});
}

/// Adds `https://` when no scheme is given and drops trailing slashes.
String normalizeSubsonicUrl(String input) {
  var url = input.trim();
  if (!url.contains('://')) url = 'https://$url';
  while (url.endsWith('/')) {
    url = url.substring(0, url.length - 1);
  }
  return url;
}

/// A failed call, with the server's own message when it sent one.
class SubsonicException implements Exception {
  const SubsonicException(this.message, {this.code});

  final String message;
  final int? code;

  /// Error 40 (wrong username or password) and 41 (token auth unsupported).
  bool get isAuthError => code == 40 || code == 41;

  @override
  String toString() => 'SubsonicException($code): $message';
}

/// Thin read-only client for the Subsonic / OpenSubsonic REST API.
class SubsonicClient {
  SubsonicClient(this.server, {http.Client? httpClient})
    : _http = httpClient ?? http.Client();

  final SubsonicServer server;
  final http.Client _http;

  Future<Map<String, dynamic>> _call(
    String method, [
    Map<String, String> params = const {},
  ]) async {
    final params0 = {...params, 'f': 'json'};
    final response = await _http
        .get(server.endpoint(method, params0))
        .timeout(_timeout);
    if (response.statusCode != 200) {
      throw SubsonicException('HTTP ${response.statusCode}');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(response.bodyBytes));
    } on FormatException {
      throw const SubsonicException('Not a Subsonic server');
    }
    final body = decoded is Map ? decoded['subsonic-response'] : null;
    if (body is! Map<String, dynamic>) {
      throw const SubsonicException('Not a Subsonic server');
    }
    if (body['status'] != 'ok') {
      final error = body['error'];
      throw SubsonicException(
        error is Map ? '${error['message'] ?? 'Error'}' : 'Error',
        code: error is Map && error['code'] is int
            ? error['code'] as int
            : null,
      );
    }
    return body;
  }

  /// Checks the address and the credentials.
  Future<void> ping() => _call('ping');

  /// Albums sorted by name, one page at a time.
  Future<List<Map<String, dynamic>>> getAlbums({
    int offset = 0,
    int size = subsonicAlbumPageSize,
  }) async {
    final body = await _call('getAlbumList2', {
      'type': 'alphabeticalByName',
      'size': '$size',
      'offset': '$offset',
    });
    return _list((body['albumList2'] as Map?)?['album'])
        .map(_albumFromJson)
        .toList();
  }

  /// The tracks of one album, as Musify song maps.
  Future<List<Map<String, dynamic>>> getAlbumSongs(String albumId) async {
    final body = await _call('getAlbum', {'id': albumId});
    return _list((body['album'] as Map?)?['song']).map(songFromJson).toList();
  }

  Map<String, dynamic> _albumFromJson(Map<String, dynamic> json) {
    final cover = json['coverArt']?.toString();
    return {
      'id': json['id'].toString(),
      'title': json['name']?.toString() ?? json['title']?.toString() ?? '',
      'artist': json['artist']?.toString() ?? '',
      'year': json['year'],
      'songCount': json['songCount'],
      'image': cover == null
          ? null
          : server.coverArtUri(cover, size: 300).toString(),
    };
  }

  /// Turns a Subsonic `child` into the song map used across the app.
  Map<String, dynamic> songFromJson(Map<String, dynamic> json) {
    final id = '$subsonicSongPrefix${json['id']}';
    final cover = json['coverArt']?.toString();
    final duration = json['duration'];
    return {
      'id': id,
      'ytid': id,
      'title': json['title']?.toString() ?? '',
      'artist': json['artist']?.toString() ?? '',
      'album': json['album']?.toString() ?? '',
      'highResImage': cover == null
          ? null
          : server.coverArtUri(cover).toString(),
      'lowResImage': cover == null
          ? null
          : server.coverArtUri(cover, size: 150).toString(),
      'isLive': false,
      if (duration is int) 'duration': duration,
    };
  }

  static List<Map<String, dynamic>> _list(Object? raw) =>
      raw is List ? raw.whereType<Map<String, dynamic>>().toList() : const [];

  void close() => _http.close();
}

/// The configured server, or null. Kept in `userNoBackup`, so it is left out
/// of backups and Local Sync.
final subsonicServer = ValueNotifier<SubsonicServer?>(_load());

SubsonicServer? _load() {
  try {
    return SubsonicServer.fromMap(Hive.box('userNoBackup').get(_storageKey));
  } catch (_) {
    return null;
  }
}

SubsonicClient? _client;

/// Client for the configured server, or null when none is set.
SubsonicClient? get subsonicClient {
  final server = subsonicServer.value;
  if (server == null) return null;
  if (_client?.server != server) {
    _client?.close();
    _client = SubsonicClient(server);
  }
  return _client;
}

/// Checks [server] and saves it when it answers. Throws [SubsonicException]
/// or a network error otherwise.
Future<void> connectSubsonicServer(SubsonicServer server) async {
  final client = SubsonicClient(server);
  try {
    await client.ping();
  } finally {
    client.close();
  }
  await Hive.box('userNoBackup').put(_storageKey, server.toMap());
  subsonicServer.value = server;
}

Future<void> disconnectSubsonicServer() async {
  await Hive.box('userNoBackup').delete(_storageKey);
  subsonicServer.value = null;
}

/// Stream address of a server track, or null if no server is configured.
String? subsonicStreamUrl(String songId) {
  final server = subsonicServer.value;
  if (server == null || !isSubsonicSongId(songId)) return null;
  return server
      .streamUri(songId.substring(subsonicSongPrefix.length))
      .toString();
}
