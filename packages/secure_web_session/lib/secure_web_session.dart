import 'package:flutter/services.dart';

/// Android-only helpers for signing in to a website from a WebView and
/// keeping the resulting session safe. Every call throws a
/// [MissingPluginException] on other platforms.
class SecureWebSession {
  const SecureWebSession._();

  static const _channel = MethodChannel(
    'com.gokadzev.musify/secure_web_session',
  );

  /// The `Cookie` header the WebView would send to [url], HttpOnly cookies
  /// included, or null when it has none.
  static Future<String?> getCookies(String url) =>
      _channel.invokeMethod<String>('getCookies', {'url': url});

  /// Deletes every WebView cookie and the web storage of every site.
  static Future<void> clearWebViewData() =>
      _channel.invokeMethod<void>('clearWebViewData');

  /// Reads a value stored with [write], or null.
  static Future<String?> read(String key) =>
      _channel.invokeMethod<String>('read', {'key': key});

  /// Stores [value] encrypted with a key held by the Android Keystore.
  static Future<void> write(String key, String value) =>
      _channel.invokeMethod<void>('write', {'key': key, 'value': value});

  static Future<void> delete(String key) =>
      _channel.invokeMethod<void>('delete', {'key': key});
}
