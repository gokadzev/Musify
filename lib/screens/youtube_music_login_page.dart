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

import 'package:material_ui/material_ui.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/main.dart' show logger;
import 'package:musify/services/youtube_music/ytm_account_service.dart';
import 'package:musify/services/youtube_music/ytm_session.dart';
import 'package:secure_web_session/secure_web_session.dart';
import 'package:webview_flutter/webview_flutter.dart';

final _signInUrl = Uri.parse(
  'https://accounts.google.com/ServiceLogin'
  '?continue=https%3A%2F%2Fmusic.youtube.com',
);

/// Reads the values the YouTube Music page config holds for the session.
const _readPageConfig = '''
(function () {
  var c = (window.yt && window.yt.config_) || {};
  return JSON.stringify({
    visitorData: c.VISITOR_DATA || null,
    dataSyncId: c.DATASYNC_ID || null,
    clientVersion: c.INNERTUBE_CLIENT_VERSION || null,
    sessionIndex: c.SESSION_INDEX == null ? null : String(c.SESSION_INDEX)
  });
})();
''';

/// Google's own sign-in page in a WebView. The user types their credentials
/// into Google's page; Musify only reads the music.youtube.com cookies once
/// the page lands there signed in. Pops `true` when signed in, `false` when
/// the sign-in could not be completed, null when the user backed out.
class YoutubeMusicLoginPage extends StatefulWidget {
  const YoutubeMusicLoginPage({super.key});

  @override
  State<YoutubeMusicLoginPage> createState() => _YoutubeMusicLoginPageState();
}

class _YoutubeMusicLoginPageState extends State<YoutubeMusicLoginPage> {
  WebViewController? _controller;
  bool _finishing = false;
  double _progress = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  Future<void> _start() async {
    // Start from a clean WebView: never reuse a half-finished sign-in.
    await clearWebViewData();
    final controller = WebViewController();
    await controller.setJavaScriptMode(JavaScriptMode.unrestricted);
    await controller.setNavigationDelegate(
      NavigationDelegate(
        // Stay on https pages; nothing else opens here.
        onNavigationRequest: (request) =>
            Uri.tryParse(request.url)?.scheme == 'https'
            ? NavigationDecision.navigate
            : NavigationDecision.prevent,
        onProgress: (progress) {
          if (mounted) setState(() => _progress = progress / 100);
        },
        onPageFinished: (url) => unawaited(_onPageFinished(url)),
      ),
    );
    await controller.loadRequest(_signInUrl);
    if (mounted) setState(() => _controller = controller);
  }

  Future<void> _onPageFinished(String url) async {
    final controller = _controller;
    if (_finishing || controller == null) return;
    if (Uri.tryParse(url)?.host != 'music.youtube.com') return;

    final cookie = await SecureWebSession.getCookies(ytmOrigin);
    if (cookie == null || sapisidFromCookie(cookie) == null) return;

    final config = await _pageConfig(controller);
    final visitorData = config['visitorData']?.toString();
    if (visitorData == null || visitorData.isEmpty) return;
    if (!mounted || _finishing) return;

    setState(() => _finishing = true);
    var signedIn = false;
    try {
      await YtmAccountService.instance.completeSignIn(
        cookie: cookie,
        visitorData: visitorData,
        sessionIndex: config['sessionIndex']?.toString(),
        dataSyncId: config['dataSyncId']?.toString(),
        clientVersion: config['clientVersion']?.toString(),
      );
      signedIn = true;
    } catch (e, stackTrace) {
      logger.log(
        'YouTube Music sign-in failed',
        error: e,
        stackTrace: stackTrace,
      );
    }
    // The session now lives in secure storage only: leave nothing of it in
    // the WebView (signing out of the WebView would not end it anyway).
    await controller.clearCache();
    await clearWebViewData();
    if (mounted) Navigator.of(context).pop(signedIn);
  }

  Future<Map<String, dynamic>> _pageConfig(WebViewController controller) async {
    // The page config is filled while the page boots; give it a moment.
    for (var attempt = 0; attempt < 10 && mounted; attempt++) {
      try {
        final decoded = _decodeJsResult(
          await controller.runJavaScriptReturningResult(_readPageConfig),
        );
        if (decoded is Map<String, dynamic> && decoded['visitorData'] != null) {
          return decoded;
        }
      } catch (e) {
        logger.log('Could not read the YouTube Music page config: $e');
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    return const {};
  }

  /// Android hands a JavaScript string back JSON-encoded, so the JSON the
  /// script built arrives encoded twice.
  Object? _decodeJsResult(Object? result) {
    var value = result;
    for (var depth = 0; depth < 2; depth++) {
      if (value is! String) break;
      try {
        value = jsonDecode(value);
      } on FormatException {
        return null;
      }
    }
    return value;
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    return Scaffold(
      appBar: AppBar(
        title: Text(context.l10n!.ytmSignIn),
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(2),
          child: (_progress < 1 || _finishing)
              ? LinearProgressIndicator(
                  value: _finishing ? null : _progress,
                  minHeight: 2,
                )
              : const SizedBox(height: 2),
        ),
      ),
      body: controller == null
          ? const SizedBox.shrink()
          : AbsorbPointer(
              absorbing: _finishing,
              child: WebViewWidget(controller: controller),
            ),
    );
  }
}
