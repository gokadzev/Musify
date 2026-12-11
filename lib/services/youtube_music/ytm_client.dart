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
import 'package:musify/services/youtube_music/ytm_session.dart';

/// The session is no longer signed in: the user has to sign in again.
class YtmAuthException implements Exception {
  const YtmAuthException(this.message);
  final String message;
  @override
  String toString() => 'YtmAuthException: $message';
}

/// A failure worth retrying later (network, server error, rate limit).
class YtmTransientException implements Exception {
  const YtmTransientException(this.message);
  final String message;
  @override
  String toString() => 'YtmTransientException: $message';
}

/// A request YouTube will never accept for this input (unknown video...).
class YtmPermanentException implements Exception {
  const YtmPermanentException(this.message);
  final String message;
  @override
  String toString() => 'YtmPermanentException: $message';
}

/// Account details read from `account/account_menu`.
class YtmAccountInfo {
  const YtmAccountInfo({this.name, this.email, this.handle});
  final String? name;
  final String? email;
  final String? handle;
}

/// Authenticated InnerTube client for music.youtube.com (`WEB_REMIX`),
/// acting with the cookies of a [YtmSession].
///
/// Requests must leave from the device that signed in: Google ties the
/// rotating session cookies to the IP address that received them.
class YtmClient {
  YtmClient(
    this.session, {
    http.Client? httpClient,
    DateTime Function()? now,
    this.timeout = const Duration(seconds: 15),
  }) : _http = httpClient ?? http.Client(),
       _now = now ?? DateTime.now,
       _cookie = session.cookie;

  final YtmSession session;

  /// Told when YouTube refreshed a session cookie, so the new value can be
  /// stored: Google rotates some of them and drops sessions that keep using
  /// stale ones.
  void Function(String cookie)? onCookieChanged;

  String _cookie;
  String get cookie => _cookie;
  final http.Client _http;
  final DateTime Function() _now;
  final Duration timeout;

  static const clientName = 'WEB_REMIX';
  static const clientNameId = '67';
  static const userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:140.0) '
      'Gecko/20100101 Firefox/140.0';

  /// A web client version YouTube accepts. The one the signed-in page used
  /// is preferred; the fallback is one the maintained clients use.
  static const fallbackClientVersion = '1.20260707.12.00';

  String get clientVersion => session.clientVersion ?? fallbackClientVersion;

  /// What the web player sends as signature timestamp when it has not read
  /// the player script: days since the epoch, minus one (as ytmusicapi).
  int get signatureTimestamp =>
      _now().toUtc().millisecondsSinceEpoch ~/ Duration.millisecondsPerDay - 1;

  Map<String, String> headers({bool json = true}) {
    final sapisid = session.sapisid;
    if (sapisid == null) {
      throw const YtmAuthException('No SAPISID cookie in the session');
    }
    final timestamp = _now().millisecondsSinceEpoch ~/ 1000;
    final pageId = session.pageId;
    return {
      'Cookie': _cookie,
      'Authorization': sapisidHash(sapisid, timestampSeconds: timestamp),
      'X-Goog-AuthUser': session.authUser,
      'X-Goog-Visitor-Id': session.visitorData,
      'X-Origin': ytmOrigin,
      'Origin': ytmOrigin,
      'Referer': '$ytmOrigin/',
      'X-YouTube-Client-Name': clientNameId,
      'X-YouTube-Client-Version': clientVersion,
      'User-Agent': userAgent,
      'Accept': '*/*',
      'X-Goog-Api-Format-Version': '1',
      if (json) 'Content-Type': 'application/json',
      if (pageId != null) 'X-Goog-PageId': pageId,
    };
  }

  Map<String, dynamic> context() {
    final pageId = session.pageId;
    return {
      'client': {
        'clientName': clientName,
        'clientVersion': clientVersion,
        'hl': 'en',
        'gl': 'US',
        'visitorData': session.visitorData,
      },
      'user': {
        'lockedSafetyMode': false,
        if (pageId != null) 'onBehalfOfUser': pageId,
      },
    };
  }

  /// Posts to `https://music.youtube.com/youtubei/v1/<endpoint>`.
  Future<Map<String, dynamic>> post(
    String endpoint,
    Map<String, dynamic> body,
  ) async {
    final uri = Uri.parse('$ytmOrigin/youtubei/v1/$endpoint?prettyPrint=false');
    final http.Response response;
    try {
      response = await _http
          .post(
            uri,
            headers: headers(),
            body: jsonEncode({'context': context(), ...body}),
          )
          .timeout(timeout);
    } on TimeoutException {
      throw YtmTransientException('$endpoint timed out');
    } on http.ClientException catch (e) {
      throw YtmTransientException('$endpoint failed: ${e.message}');
    } on Exception catch (e) {
      // SocketException and friends: no network.
      throw YtmTransientException('$endpoint failed: $e');
    }

    _absorbCookies(response);
    _throwForStatus(endpoint, response.statusCode);
    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    if (decoded is! Map<String, dynamic>) {
      throw YtmTransientException('$endpoint answered with no object');
    }
    return decoded;
  }

  /// Sends a GET with the session's headers (used for the stats pings).
  Future<int> get(Uri uri) async {
    final http.Response response;
    try {
      response = await _http
          .get(uri, headers: headers(json: false))
          .timeout(timeout);
    } on TimeoutException {
      throw const YtmTransientException('Stats ping timed out');
    } on http.ClientException catch (e) {
      throw YtmTransientException('Stats ping failed: ${e.message}');
    } on Exception catch (e) {
      throw YtmTransientException('Stats ping failed: $e');
    }
    _absorbCookies(response);
    _throwForStatus('stats ping', response.statusCode);
    return response.statusCode;
  }

  void _absorbCookies(http.Response response) {
    final merged = mergeSetCookie(_cookie, response.headers['set-cookie']);
    if (merged == _cookie) return;
    _cookie = merged;
    onCookieChanged?.call(merged);
  }

  void _throwForStatus(String what, int status) {
    if (status >= 200 && status < 300) return;
    if (status == 401 || status == 403) {
      throw YtmAuthException('$what answered $status');
    }
    if (status == 429 || status >= 500) {
      throw YtmTransientException('$what answered $status');
    }
    throw YtmPermanentException('$what answered $status');
  }

  /// Name, e-mail and handle of the signed-in account, or a
  /// [YtmAuthException] when YouTube sees no signed-in user.
  Future<YtmAccountInfo> accountInfo() async {
    final response = await post('account/account_menu', const {});
    final header = findActiveAccountHeader(response);
    if (header == null) {
      throw const YtmAuthException('YouTube Music sees no signed-in account');
    }
    return YtmAccountInfo(
      name: runsText(header['accountName']),
      email: runsText(header['email']),
      handle: runsText(header['channelHandle']),
    );
  }

  /// Asks for the player data of [videoId] as the signed-in user and returns
  /// the playback stats URL that files a play in the account's history.
  ///
  /// The URL only counts when the player request itself was signed in: an
  /// anonymous one gives a URL YouTube silently ignores (it still answers
  /// 204), so a signed-out answer is reported as [YtmAuthException].
  Future<Uri> playbackStatsUrl(String videoId) async {
    final response = await post('player', {
      'videoId': videoId,
      'playbackContext': {
        'contentPlaybackContext': {'signatureTimestamp': signatureTimestamp},
      },
      'contentCheckOk': true,
      'racyCheckOk': true,
    });
    if (isLoggedOutResponse(response)) {
      throw const YtmAuthException('Player answered as a signed-out user');
    }
    final url = playbackStatsBaseUrl(response);
    if (url == null) {
      final status = response['playabilityStatus'];
      final why = status is Map
          ? '${status['status']}: ${status['reason'] ?? ''}'
          : 'no playability status';
      final signedIn = loggedInParam(response) ?? 'unknown';
      throw YtmPermanentException(
        'No playback tracking for $videoId ($why, logged_in=$signedIn)',
      );
    }
    return url;
  }

  /// Files one play of [videoId] in the account's YouTube Music history.
  Future<void> addToHistory(String videoId) async {
    final baseUrl = await playbackStatsUrl(videoId);
    await get(historyPingUrl(baseUrl, cpn: generateCpn()));
  }

  void close() => _http.close();
}

/// The playback stats URL of a `/player` answer, if it has one on a host the
/// web client would send it to.
Uri? playbackStatsBaseUrl(Map<String, dynamic> playerResponse) {
  final tracking = playerResponse['playbackTracking'];
  if (tracking is! Map) return null;
  final playback = tracking['videostatsPlaybackUrl'];
  if (playback is! Map) return null;
  final raw = playback['baseUrl'];
  if (raw is! String) return null;
  final uri = Uri.tryParse(raw);
  if (uri == null || uri.scheme != 'https') return null;
  const hosts = {'s.youtube.com', 'www.youtube.com', 'music.youtube.com'};
  if (!hosts.contains(uri.host)) return null;
  if (!uri.path.startsWith('/api/stats/')) return null;
  return uri;
}

/// [baseUrl] with the parameters the web player adds to its first ping.
Uri historyPingUrl(Uri baseUrl, {required String cpn}) {
  final params = Map<String, String>.of(baseUrl.queryParameters)
    ..['ver'] = '2'
    ..['c'] = YtmClient.clientName
    ..['cpn'] = cpn
    ..['cmt'] = '0.0';
  return baseUrl.replace(queryParameters: params);
}

/// Whether a response says YouTube saw no signed-in user. Absent data
/// counts as signed in: only an explicit `logged_in=0` is trusted.
bool isLoggedOutResponse(Map<String, dynamic> response) =>
    loggedInParam(response) == '0';

/// The `logged_in` tracking parameter of a response, if it has one.
String? loggedInParam(Map<String, dynamic> response) {
  final context = response['responseContext'];
  if (context is! Map) return null;
  final services = context['serviceTrackingParams'];
  if (services is! List) return null;
  for (final service in services) {
    if (service is! Map) continue;
    final params = service['params'];
    if (params is! List) continue;
    for (final param in params) {
      if (param is Map && param['key'] == 'logged_in') {
        return param['value']?.toString();
      }
    }
  }
  return null;
}

Map<String, dynamic>? findActiveAccountHeader(dynamic node) {
  if (node is Map) {
    final header = node['activeAccountHeaderRenderer'];
    if (header is Map<String, dynamic>) return header;
    for (final value in node.values) {
      final found = findActiveAccountHeader(value);
      if (found != null) return found;
    }
  } else if (node is List) {
    for (final value in node) {
      final found = findActiveAccountHeader(value);
      if (found != null) return found;
    }
  }
  return null;
}

String? runsText(dynamic text) {
  if (text is! Map) return null;
  final simple = text['simpleText'];
  if (simple is String) return simple;
  final runs = text['runs'];
  if (runs is! List) return null;
  final joined = runs
      .whereType<Map>()
      .map((run) => run['text']?.toString() ?? '')
      .join();
  return joined.isEmpty ? null : joined;
}

// `package:http` folds several Set-Cookie headers into one, comma-joined.
// A comma followed by `name=` starts the next cookie; the commas inside
// `Expires=Wed, 09 Jun 2027 ...` are not followed by one.
final _setCookieSplit = RegExp(r',(?=\s*[A-Za-z0-9_.\-]+=)');

/// [cookie] with the values a `Set-Cookie` header gave to cookies it
/// already holds. New cookies and deletions are ignored: the session only
/// needs its own cookies kept fresh.
String mergeSetCookie(String cookie, String? setCookie) {
  if (setCookie == null || setCookie.isEmpty) return cookie;
  final current = parseCookieHeader(cookie);
  var changed = false;
  for (final entry in setCookie.split(_setCookieSplit)) {
    final pair = entry.split(';').first;
    final index = pair.indexOf('=');
    if (index <= 0) continue;
    final name = pair.substring(0, index).trim();
    final value = pair.substring(index + 1).trim();
    if (value.isEmpty || !current.containsKey(name)) continue;
    if (current[name] != value) {
      current[name] = value;
      changed = true;
    }
  }
  if (!changed) return cookie;
  return current.entries.map((e) => '${e.key}=${e.value}').join('; ');
}
