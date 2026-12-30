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

import 'package:flutter/foundation.dart';
import 'package:musify/main.dart' show logger;
import 'package:musify/services/youtube_music/ytm_client.dart';
import 'package:musify/services/youtube_music/ytm_session.dart';
import 'package:musify/utilities/platform_utils.dart';
import 'package:secure_web_session/secure_web_session.dart';

/// Where the session lives. Kept apart from Hive on purpose: the Hive boxes
/// travel in backups, exports and Local Sync, the Google cookies must not.
abstract class YtmSessionStore {
  Future<String?> read();
  Future<void> write(String value);
  Future<void> delete();
}

/// Encrypted with a key held by the Android Keystore, in a preferences file
/// excluded from backups.
class SecureYtmSessionStore implements YtmSessionStore {
  const SecureYtmSessionStore();

  static const _key = 'ytmSession';

  @override
  Future<String?> read() => SecureWebSession.read(_key);

  @override
  Future<void> write(String value) => SecureWebSession.write(_key, value);

  @override
  Future<void> delete() => SecureWebSession.delete(_key);
}

enum YtmAccountStatus {
  /// Nobody signed in: nothing is ever sent to YouTube on the user's behalf.
  signedOut,
  signedIn,

  /// YouTube stopped accepting the stored cookies; the user must sign in
  /// again. Nothing is sent meanwhile.
  expired,
}

/// The optional YouTube Music account: signing in from a WebView, keeping
/// the session in secure storage, signing out, and handing out an
/// authenticated [YtmClient] to the features built on it (history today,
/// library sync later).
class YtmAccountService {
  YtmAccountService({
    YtmSessionStore? store,
    YtmClient Function(YtmSession session)? clientFactory,
  }) : _store = store ?? const SecureYtmSessionStore(),
       _clientFactory = clientFactory ?? YtmClient.new;

  static final instance = YtmAccountService();

  final YtmSessionStore _store;
  final YtmClient Function(YtmSession session) _clientFactory;

  final session = ValueNotifier<YtmSession?>(null);
  final status = ValueNotifier<YtmAccountStatus>(YtmAccountStatus.signedOut);

  bool _initialised = false;

  /// Signing in needs a WebView that exposes HttpOnly cookies.
  static bool get isSupportedPlatform => isAndroidPlatform;

  bool get canSend => status.value == YtmAccountStatus.signedIn;

  Future<void> initialise() async {
    if (_initialised) return;
    _initialised = true;
    if (!isSupportedPlatform) return;
    try {
      final restored = YtmSession.decode(await _store.read());
      session.value = restored;
      status.value = restored == null
          ? YtmAccountStatus.signedOut
          : YtmAccountStatus.signedIn;
    } catch (e, stackTrace) {
      // An unreadable keystore entry (restored from another device, key
      // lost) is the same as no session.
      logger.log(
        'Could not read the YouTube Music session',
        error: e,
        stackTrace: stackTrace,
      );
      await _deleteQuietly();
    }
  }

  /// A client for the current session, or null when signed out or expired.
  /// The caller closes it.
  YtmClient? client() {
    final current = session.value;
    if (current == null || !canSend) return null;
    return _clientFactory(current)..onCookieChanged = _storeRefreshedCookie;
  }

  void _storeRefreshedCookie(String cookie) {
    final current = session.value;
    if (current == null || current.cookie == cookie) return;
    final updated = current.copyWith(cookie: cookie);
    session.value = updated;
    unawaited(
      _store.write(updated.encode()).catchError((Object e) {
        logger.log('Could not store the refreshed YouTube Music session: $e');
      }),
    );
  }

  /// Finishes a WebView sign-in: checks with YouTube that the cookies belong
  /// to a signed-in account, reads its name, then stores the session.
  ///
  /// Throws [YtmAuthException] when YouTube sees no signed-in account.
  Future<YtmSession> completeSignIn({
    required String cookie,
    required String visitorData,
    String? sessionIndex,
    String? dataSyncId,
    String? clientVersion,
  }) async {
    var candidate = YtmSession(
      cookie: cookie,
      visitorData: visitorData,
      authUser: (sessionIndex == null || sessionIndex.isEmpty)
          ? '0'
          : sessionIndex,
      dataSyncId: (dataSyncId == null || dataSyncId.isEmpty)
          ? null
          : dataSyncId,
      clientVersion: (clientVersion == null || clientVersion.isEmpty)
          ? null
          : clientVersion,
    );
    if (candidate.sapisid == null) {
      throw const YtmAuthException('The sign-in left no session cookie');
    }

    final client = _clientFactory(candidate);
    try {
      final info = await client.accountInfo();
      candidate = candidate.copyWith(
        accountName: info.name,
        accountEmail: info.email,
        accountHandle: info.handle,
      );
    } finally {
      client.close();
    }

    await _store.write(candidate.encode());
    session.value = candidate;
    status.value = YtmAccountStatus.signedIn;
    return candidate;
  }

  /// Called by features when YouTube rejects the session.
  void markExpired() {
    if (session.value == null) return;
    status.value = YtmAccountStatus.expired;
  }

  /// Forgets the session on this device, WebView cookies included.
  Future<void> signOut() async {
    await _deleteQuietly();
    await clearWebViewData();
    session.value = null;
    status.value = YtmAccountStatus.signedOut;
  }

  Future<void> _deleteQuietly() async {
    try {
      await _store.delete();
    } catch (e, stackTrace) {
      logger.log(
        'Could not delete the YouTube Music session',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  @visibleForTesting
  void debugSetSession(YtmSession? value, {YtmAccountStatus? newStatus}) {
    session.value = value;
    status.value =
        newStatus ??
        (value == null
            ? YtmAccountStatus.signedOut
            : YtmAccountStatus.signedIn);
  }
}

/// Removes what a sign-in left in the WebView (cookies, web storage).
Future<void> clearWebViewData() async {
  try {
    await SecureWebSession.clearWebViewData();
  } catch (e, stackTrace) {
    logger.log(
      'Could not clear the sign-in WebView',
      error: e,
      stackTrace: stackTrace,
    );
  }
}
