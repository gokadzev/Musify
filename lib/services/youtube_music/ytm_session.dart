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

const ytmOrigin = 'https://music.youtube.com';

/// A signed-in YouTube Music web session: the cookies a WebView sign-in left
/// on music.youtube.com, plus the few page values every request repeats.
///
/// The cookies give access to the whole Google account. Keep this object in
/// secure storage only, never in Hive (backups, exports and Local Sync read
/// the Hive boxes).
class YtmSession {
  const YtmSession({
    required this.cookie,
    required this.visitorData,
    this.authUser = '0',
    this.dataSyncId,
    this.accountName,
    this.accountEmail,
    this.accountHandle,
    this.clientVersion,
  });

  factory YtmSession.fromJson(Map<String, dynamic> json) => YtmSession(
    cookie: json['cookie'] as String,
    visitorData: json['visitorData'] as String,
    authUser: json['authUser'] as String? ?? '0',
    dataSyncId: json['dataSyncId'] as String?,
    accountName: json['accountName'] as String?,
    accountEmail: json['accountEmail'] as String?,
    accountHandle: json['accountHandle'] as String?,
    clientVersion: json['clientVersion'] as String?,
  );

  /// The `Cookie` header for music.youtube.com.
  final String cookie;

  /// `ytcfg.VISITOR_DATA`, sent as `X-Goog-Visitor-Id`.
  final String visitorData;

  /// `ytcfg.SESSION_INDEX`, sent as `X-Goog-AuthUser`.
  final String authUser;

  /// `ytcfg.DATASYNC_ID`: `<userId>||` for a personal account,
  /// `<pageId>||<userId>` for a brand account (channel).
  final String? dataSyncId;

  final String? accountName;
  final String? accountEmail;
  final String? accountHandle;

  /// `ytcfg.INNERTUBE_CLIENT_VERSION` of the signed-in page.
  final String? clientVersion;

  /// The brand account (channel) id, when the session acts as one. Requests
  /// must then name it, or YouTube files the activity under nobody.
  String? get pageId {
    final id = dataSyncId;
    if (id == null) return null;
    final parts = id.split('||');
    if (parts.length != 2 || parts[0].isEmpty || parts[1].isEmpty) {
      return null;
    }
    return parts[0];
  }

  String? get sapisid => sapisidFromCookie(cookie);

  YtmSession copyWith({
    String? cookie,
    String? accountName,
    String? accountEmail,
    String? accountHandle,
  }) => YtmSession(
    cookie: cookie ?? this.cookie,
    visitorData: visitorData,
    authUser: authUser,
    dataSyncId: dataSyncId,
    accountName: accountName ?? this.accountName,
    accountEmail: accountEmail ?? this.accountEmail,
    accountHandle: accountHandle ?? this.accountHandle,
    clientVersion: clientVersion,
  );

  Map<String, dynamic> toJson() => {
    'cookie': cookie,
    'visitorData': visitorData,
    'authUser': authUser,
    if (dataSyncId != null) 'dataSyncId': dataSyncId,
    if (accountName != null) 'accountName': accountName,
    if (accountEmail != null) 'accountEmail': accountEmail,
    if (accountHandle != null) 'accountHandle': accountHandle,
    if (clientVersion != null) 'clientVersion': clientVersion,
  };

  String encode() => jsonEncode(toJson());

  static YtmSession? decode(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final json = jsonDecode(raw);
      if (json is! Map<String, dynamic>) return null;
      final session = YtmSession.fromJson(json);
      return session.sapisid == null ? null : session;
    } catch (_) {
      return null;
    }
  }
}

/// Splits a `Cookie` header (`a=1; b=2`) into its pairs.
Map<String, String> parseCookieHeader(String cookie) {
  final result = <String, String>{};
  for (final part in cookie.split(';')) {
    final index = part.indexOf('=');
    if (index <= 0) continue;
    final name = part.substring(0, index).trim();
    if (name.isEmpty) continue;
    result[name] = part.substring(index + 1).trim();
  }
  return result;
}

/// The cookie the SAPISIDHASH authorization is computed from.
String? sapisidFromCookie(String cookie) {
  final cookies = parseCookieHeader(cookie);
  for (final name in const [
    'SAPISID',
    '__Secure-3PAPISID',
    '__Secure-1PAPISID',
  ]) {
    final value = cookies[name];
    if (value != null && value.isNotEmpty) return value;
  }
  return null;
}

/// The `Authorization` header the YouTube web clients send with cookies:
/// `SAPISIDHASH <ts>_<sha1("<ts> <SAPISID> <origin>")>`.
String sapisidHash(
  String sapisid, {
  required int timestampSeconds,
  String origin = ytmOrigin,
}) {
  final digest = sha1.convert(
    utf8.encode('$timestampSeconds $sapisid $origin'),
  );
  return 'SAPISIDHASH ${timestampSeconds}_$digest';
}

const _cpnAlphabet =
    'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_';

/// A client playback nonce, as the web player makes one per playback.
String generateCpn([Random? random]) {
  final rng = random ?? Random.secure();
  return List.generate(
    16,
    (_) => _cpnAlphabet[rng.nextInt(_cpnAlphabet.length)],
  ).join();
}

final _videoIdPattern = RegExp(r'^[A-Za-z0-9_-]{11}$');

bool isYoutubeVideoId(String? id) => id != null && _videoIdPattern.hasMatch(id);
