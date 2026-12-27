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
import 'dart:io';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:musify/constants/clients.dart';
import 'package:musify/main.dart';
import 'package:musify/models/proxy_model.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

class _ProxyResources {
  _ProxyResources(this.httpClient, this.ioClient);

  final HttpClient httpClient;
  final IOClient ioClient;

  void close() {
    try {
      ioClient.close();
    } catch (_) {}
    try {
      httpClient.close(force: true);
    } catch (_) {}
  }
}

class ProxyManager {
  // Singleton
  factory ProxyManager() => _instance;
  ProxyManager._internal() {
    _defaultYt = YoutubeExplode();
    _sharedYt = _defaultYt;
    if (useProxy.value) {
      unawaited(_initSharedProxyClient());
    }
    useProxy.addListener(() {
      final generation = ++_proxySettingsGeneration;
      if (!useProxy.value) {
        _disableProxyClient();
        return;
      }
      unawaited(_initializeForGeneration(generation));
    });
  }
  // Timeout constants
  static const int _validateDirectTimeout = 5;
  static const int _fetchProxyTimeoutSeconds = 15;
  static const int _proxyRefreshIntervalMinutes = 60;

  // Regex patterns (compiled once)
  static final RegExp _spysRegex = RegExp(
    r'(?<ip>\d+\.\d+\.\d+\.\d+):(?<port>\d+)\s(?<country>[A-Z]{2})-(?<anon>[HNA!]{1,2})(?:\s|-)(?<ssl>[\sS!]*)',
  );
  static final RegExp _openProxyRegex = RegExp(
    r'(.)\s(?<ip>\d+\.\d+\.\d+\.\d+):(?<port>\d+)\s(?:(?<responsetime>\d+)(?:ms))\s(?<country>[A-Z]{2})\s(?<isp>.+)$',
  );

  static final ProxyManager _instance = ProxyManager._internal();

  /// Default non-proxy YoutubeExplode instance (long-lived)
  late final YoutubeExplode _defaultYt;

  /// Currently active shared YoutubeExplode - either [_defaultYt] or a
  /// proxy-backed client. Use [getClientSync] to access.
  YoutubeExplode? _sharedYt;

  Future<void>? _fetchingProxiesFuture;
  Completer<void>? _initializationCompletion;
  var _proxySettingsGeneration = 0;
  bool _hasFetched = false;
  final Map<String, List<ProxyInfo>> _proxiesByCountry = {};
  final Set<ProxyInfo> _workingProxies = {};

  /// Maps proxy addresses to the time they were blocked (TTL-aware blocklist)
  final Map<String, DateTime> _blockedProxyAddresses = {};
  final _random = Random();
  DateTime _lastFetched = DateTime.now();
  DateTime _lastProxyCleanup = DateTime.now();
  static const int _proxyCleanupIntervalMinutes = 120;
  static const int _maxProxyResourcePoolSize = 50;
  static const int _blockedProxyTtlMinutes = 30;
  static const int _maxBlockedProxiesSize = 200;

  final Map<String, _ProxyResources> _proxyResources = {};

  String? _sharedProxyAddress;

  Future<void> _initializeForGeneration(int generation) async {
    await _initSharedProxyClient(generation: generation);
  }

  void _disableProxyClient() {
    if (_sharedYt != _defaultYt) {
      try {
        _sharedYt?.close();
      } catch (_) {}
      _sharedYt = _defaultYt;
    }
    _sharedProxyAddress = null;
    _workingProxies.clear();
    _closeAllProxyResources();
  }

  Future<void> _fetchProxies({bool allowWhenDisabled = false}) async {
    if (!useProxy.value && !allowWhenDisabled) return;
    final activeFetch = _fetchingProxiesFuture;
    if (activeFetch != null) {
      await activeFetch;
      return;
    }
    try {
      // Clear existing candidates to avoid duplicates and stale proxies
      _proxiesByCountry.clear();

      final fetchTasks = <Future>[]
        ..add(_fetchProxyScrape(allowWhenDisabled: allowWhenDisabled))
        ..add(_fetchGeonode(allowWhenDisabled: allowWhenDisabled))
        ..add(_fetchOpenProxyList(allowWhenDisabled: allowWhenDisabled))
        ..add(_fetchSpysMe(allowWhenDisabled: allowWhenDisabled))
        ..add(_fetchProxifly(allowWhenDisabled: allowWhenDisabled));
      final fetch = Future.wait(fetchTasks);
      _fetchingProxiesFuture = fetch;
      await fetch.whenComplete(() {
        _hasFetched = true;
        _lastFetched = DateTime.now();
        _pruneStaleProxyResources();
      });
    } catch (e, stackTrace) {
      logger.log(
        'ProxyManager: Error fetching proxies',
        error: e,
        stackTrace: stackTrace,
      );
    } finally {
      _fetchingProxiesFuture = null;
    }
  }

  bool _isProxyExpired(DateTime blockedAt) {
    return DateTime.now().difference(blockedAt).inMinutes >
        _blockedProxyTtlMinutes;
  }

  bool _isBlockedProxyAddress(String address) {
    final blockedAt = _blockedProxyAddresses[address];
    if (blockedAt == null) return false;
    if (_isProxyExpired(blockedAt)) {
      _blockedProxyAddresses.remove(address);
      return false;
    }
    return true;
  }

  void _pruneExpiredBlockedProxies() {
    _blockedProxyAddresses.removeWhere(
      (_, blockedAt) => _isProxyExpired(blockedAt),
    );
  }

  void _enforceBlockedProxiesLimit() {
    if (_blockedProxyAddresses.length <= _maxBlockedProxiesSize) return;

    // Remove oldest entries when exceeding limit, keep 75% capacity
    final entries = _blockedProxyAddresses.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));

    final targetSize = (_maxBlockedProxiesSize * 0.75).toInt();
    final toKeep = entries.take(targetSize).toList();
    _blockedProxyAddresses.clear();
    for (final entry in toKeep) {
      _blockedProxyAddresses[entry.key] = entry.value;
    }
  }

  /// Public IPv4 only: a poisoned list must not point us at LAN or local hosts.
  static bool _isPublicProxyAddress(String address) {
    final sep = address.lastIndexOf(':');
    if (sep <= 0) return false;

    final port = int.tryParse(address.substring(sep + 1));
    if (port == null || port < 1 || port > 65535) return false;

    final ip = InternetAddress.tryParse(address.substring(0, sep));
    if (ip == null || ip.type != InternetAddressType.IPv4) return false;

    final b = ip.rawAddress;
    if (b[0] == 0 || b[0] == 10 || b[0] == 127)
      return false; // this-net, private, loopback
    if (b[0] == 169 && b[1] == 254) return false; // link-local
    if (b[0] == 172 && b[1] >= 16 && b[1] <= 31) return false; // private
    if (b[0] == 192 && b[1] == 168) return false; // private
    if (b[0] == 100 && b[1] >= 64 && b[1] <= 127) return false; // CGNAT
    if (b[0] >= 224) return false; // multicast and reserved
    return true;
  }

  void _addProxyCandidate({
    required String source,
    required String address,
    required String country,
    bool? isSsl,
  }) {
    if (!_isPublicProxyAddress(address)) return;
    if (_isBlockedProxyAddress(address)) return;

    final countryProxies = _proxiesByCountry.putIfAbsent(country, () => []);
    if (countryProxies.any((candidate) => candidate.address == address)) {
      return;
    }

    countryProxies.add(
      ProxyInfo(
        source: source,
        address: address,
        country: country,
        isSsl: isSsl,
      ),
    );
  }

  /// Initialize a shared YoutubeExplode client that uses a working proxy.
  Future<void> _initSharedProxyClient({
    int timeoutSeconds = 5,
    int? generation,
  }) async {
    if (_initializationCompletion != null) {
      return _initializationCompletion!.future;
    }

    _initializationCompletion = Completer<void>();
    try {
      if (!_hasFetched) await _fetchProxies();
      if (_proxiesByCountry.isEmpty) await _fetchProxies();
      if (!useProxy.value ||
          (generation != null && generation != _proxySettingsGeneration)) {
        return;
      }

      do {
        final proxy = await _getRandomProxy();
        if (proxy == null) break;
        if (!useProxy.value ||
            (generation != null && generation != _proxySettingsGeneration)) {
          break;
        }
        try {
          final res = _ensureProxyResources(
            proxy,
            timeoutSeconds: timeoutSeconds,
          );
          final ytClient = YoutubeExplode(
            httpClient: YoutubeHttpClient(res.ioClient),
          );

          if (_sharedYt != null && _sharedYt != _defaultYt) {
            try {
              _sharedYt?.close();
            } catch (_) {}
          }
          _sharedYt = ytClient;
          _sharedProxyAddress = proxy.address;
          _workingProxies.add(proxy);
          break;
        } catch (e, stackTrace) {
          logger.log(
            'ProxyManager: failed to init shared proxy client for ${proxy.address}',
            error: e,
            stackTrace: stackTrace,
          );
          _discardProxy(proxy, reason: 'shared client init failed');
          continue;
        }
      } while (true);
    } catch (e, stackTrace) {
      logger.log(
        'Error initializing proxy client',
        error: e,
        stackTrace: stackTrace,
      );
    } finally {
      _initializationCompletion?.complete();
      _initializationCompletion = null;
    }
  }

  /// Returns the currently active YoutubeExplode client. Never null.
  YoutubeExplode getClientSync() => _sharedYt ?? _defaultYt;

  Future<StreamManifestWithHeaders?> _validateDirect(
    String songId,
    int timeoutSeconds,
  ) async {
    try {
      final manifest = await getManifestWithFallback(
        _defaultYt,
        songId,
        timeout: Duration(seconds: timeoutSeconds),
      );
      return manifest;
    } catch (e) {
      return null;
    }
  }

  Future<StreamManifestWithHeaders?> _validateProxy(
    ProxyInfo proxy,
    String songId,
    int timeoutSeconds, {
    bool allowWhenDisabled = false,
  }) async {
    if (!useProxy.value && !allowWhenDisabled) return null;
    _ProxyResources? resources;
    YoutubeExplode? ytClient;
    try {
      resources = _createProxyResources(proxy, timeoutSeconds: timeoutSeconds);
      ytClient = YoutubeExplode(
        httpClient: YoutubeHttpClient(resources.ioClient),
      );
      final manifest = await getManifestWithFallback(
        ytClient,
        songId,
        timeout: Duration(seconds: timeoutSeconds),
      );
      _workingProxies.add(proxy);
      return manifest;
    } catch (e, stackTrace) {
      logger.log(
        'ProxyManager: failed to validate proxy ${proxy.address}',
        error: e,
        stackTrace: stackTrace,
      );
      _discardProxy(proxy, reason: 'validation failed');
      return null;
    } finally {
      if (ytClient != null) {
        try {
          ytClient.close();
        } catch (_) {}
      }
      resources?.close();
    }
  }

  /// Periodically clean up old proxies to prevent memory bloat
  void _maybeCleanupProxies() {
    if (DateTime.now().difference(_lastProxyCleanup).inMinutes <
        _proxyCleanupIntervalMinutes) {
      return;
    }
    _lastProxyCleanup = DateTime.now();

    if (DateTime.now().difference(_lastFetched).inMinutes >=
        _proxyCleanupIntervalMinutes) {
      _proxiesByCountry.clear();
      _workingProxies.clear();
      _blockedProxyAddresses.clear();
      _hasFetched = false;
      _closeAllProxyResources();
    } else {
      // Prune expired blocked proxies even if not doing full cleanup
      _pruneExpiredBlockedProxies();
    }
  }

  Future<ProxyInfo?> _getRandomProxy({
    String? preferredCountry,
    bool allowWhenDisabled = false,
  }) async {
    if (!useProxy.value && !allowWhenDisabled) return null;
    try {
      if (!_hasFetched) {
        await (_fetchingProxiesFuture ??
            _fetchProxies(allowWhenDisabled: allowWhenDisabled));
      }
      if (_hasFetched && _proxiesByCountry.isEmpty) {
        await _fetchProxies(allowWhenDisabled: allowWhenDisabled);
      }
      if (_proxiesByCountry.isEmpty) return null;

      ProxyInfo proxy;
      String countryCode;
      final workingProxies = _workingProxies
          .where((candidate) => !_isBlockedProxyAddress(candidate.address))
          .toList(growable: false);
      if (workingProxies.isNotEmpty) {
        final idx = workingProxies.length == 1
            ? 0
            : _random.nextInt(workingProxies.length);
        proxy = workingProxies[idx];
      } else {
        if (preferredCountry != null &&
            _proxiesByCountry.containsKey(preferredCountry)) {
          countryCode = preferredCountry;
        } else {
          final countries = _proxiesByCountry.keys.toList(growable: false);
          countryCode = countries[_random.nextInt(countries.length)];
        }
        final countryProxies = _proxiesByCountry[countryCode]
            ?.where((candidate) => !_isBlockedProxyAddress(candidate.address))
            .toList(growable: false);
        if (countryProxies == null || countryProxies.isEmpty) {
          if (_proxiesByCountry.isEmpty) return null;
          final allProxies = _proxiesByCountry.values
              .expand((x) => x)
              .where((candidate) => !_isBlockedProxyAddress(candidate.address))
              .toList(growable: false);
          if (allProxies.isEmpty) return null;
          proxy = allProxies[_random.nextInt(allProxies.length)];
        } else {
          proxy = countryProxies[_random.nextInt(countryProxies.length)];
        }
      }
      return proxy;
    } catch (e, stackTrace) {
      logger.log(
        'ProxyManager: Error getting random proxy',
        error: e,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  _ProxyResources _ensureProxyResources(
    ProxyInfo proxy, {
    int timeoutSeconds = 5,
  }) {
    final key = proxy.address;
    var res = _proxyResources[key];
    if (res != null) return res;

    res = _createProxyResources(proxy, timeoutSeconds: timeoutSeconds);

    if (_proxyResources.length >= _maxProxyResourcePoolSize) {
      // Skip the entry that backs _sharedYt to avoid closing its IOClient.
      final oldestKey = _proxyResources.keys.firstWhere(
        (k) => k != _sharedProxyAddress,
        orElse: () => '',
      );
      if (oldestKey.isNotEmpty) {
        final oldest = _proxyResources.remove(oldestKey);
        try {
          oldest?.close();
        } catch (e, stackTrace) {
          logger.log(
            'ProxyManager: Error closing proxy resources',
            error: e,
            stackTrace: stackTrace,
          );
        }
      }
    }

    _proxyResources[key] = res;
    return res;
  }

  _ProxyResources _createProxyResources(
    ProxyInfo proxy, {
    required int timeoutSeconds,
  }) {
    final httpClient = HttpClient()
      ..connectionTimeout = Duration(seconds: timeoutSeconds)
      ..findProxy = (uri) =>
          uri.scheme == 'https' ? 'PROXY ${proxy.address}' : 'DIRECT';

    final ioClient = IOClient(httpClient);
    return _ProxyResources(httpClient, ioClient);
  }

  void _pruneStaleProxyResources() {
    if (_proxyResources.isEmpty) return;

    final activeAddresses = _proxiesByCountry.values
        .expand((x) => x)
        .map((p) => p.address)
        .toSet();

    final staleKeys = _proxyResources.keys
        .where(
          (key) => key != _sharedProxyAddress && !activeAddresses.contains(key),
        )
        .toList();

    for (final key in staleKeys) {
      final stale = _proxyResources.remove(key);
      try {
        stale?.close();
      } catch (e, stackTrace) {
        logger.log(
          'ProxyManager: Error closing stale proxy resources',
          error: e,
          stackTrace: stackTrace,
        );
      }
    }
  }

  void _discardProxy(ProxyInfo proxy, {String? reason}) {
    final address = proxy.address;
    _blockedProxyAddresses[address] = DateTime.now();
    _enforceBlockedProxiesLimit();

    _proxiesByCountry.removeWhere((_, proxies) {
      proxies.removeWhere((candidate) => candidate.address == address);
      return proxies.isEmpty;
    });
    _workingProxies.removeWhere((candidate) => candidate.address == address);

    final resources = _proxyResources.remove(address);
    if (resources != null) {
      try {
        resources.close();
      } catch (e, stackTrace) {
        logger.log(
          'ProxyManager: Error closing discarded proxy resources',
          error: e,
          stackTrace: stackTrace,
        );
      }
    }

    if (_sharedProxyAddress == address) {
      if (_sharedYt != null && _sharedYt != _defaultYt) {
        try {
          _sharedYt?.close();
        } catch (_) {}
      }
      _sharedYt = _defaultYt;
      _sharedProxyAddress = null;
    }

    logger.log(
      'ProxyManager: discarded proxy $address${reason != null ? ' ($reason)' : ''}',
    );
  }

  Future<StreamManifestWithHeaders?> getSongManifest(String songId) async {
    if (!useProxy.value) {
      return _validateDirect(songId, _validateDirectTimeout);
    }
    var manifest = await _validateDirect(songId, _validateDirectTimeout);
    if (manifest != null) return manifest;

    if (DateTime.now().difference(_lastFetched).inMinutes >=
        _proxyRefreshIntervalMinutes) {
      await _fetchProxies();
    }

    _maybeCleanupProxies();

    manifest = await _tryProxies(songId);
    return manifest;
  }

  /// Attempts proxies without repeating the direct manifest lookup.
  ///
  /// Used as a last-resort after normal stream resolution fails, even when
  /// the user has not enabled routine proxy use.
  Future<StreamManifestWithHeaders?> getSongManifestViaProxy(
    String songId,
  ) async {
    if (DateTime.now().difference(_lastFetched).inMinutes >=
        _proxyRefreshIntervalMinutes) {
      await _fetchProxies(allowWhenDisabled: true);
    }

    _maybeCleanupProxies();
    return _tryProxies(songId, allowWhenDisabled: true);
  }

  Future<StreamManifestWithHeaders?> _tryProxies(
    String songId, {
    bool allowWhenDisabled = false,
  }) async {
    if (!useProxy.value && !allowWhenDisabled) return null;
    StreamManifestWithHeaders? manifest;
    var attempts = 0;
    const maxAttempts = 5;
    do {
      if (attempts++ >= maxAttempts) break;
      final proxy = await _getRandomProxy(allowWhenDisabled: allowWhenDisabled);
      if (proxy == null) break;
      manifest = await _validateProxy(
        proxy,
        songId,
        5,
        allowWhenDisabled: allowWhenDisabled,
      );
    } while (manifest == null);
    return manifest;
  }

  /// Performs an HTTP GET request that respects current proxy settings.
  Future<http.Response> getProxiedResponse(
    Uri uri, {
    Map<String, String>? headers,
    int timeoutSeconds = 10,
  }) async {
    if (uri.scheme != 'https' ||
        !useProxy.value ||
        _sharedProxyAddress == null) {
      return http
          .get(uri, headers: headers)
          .timeout(
            Duration(seconds: timeoutSeconds),
            onTimeout: () => http.Response('Timeout', 408),
          );
    }

    final res = _proxyResources[_sharedProxyAddress!];
    if (res == null) {
      return http
          .get(uri, headers: headers)
          .timeout(
            Duration(seconds: timeoutSeconds),
            onTimeout: () => http.Response('Timeout', 408),
          );
    }

    return res.ioClient
        .get(uri, headers: headers)
        .timeout(
          Duration(seconds: timeoutSeconds),
          onTimeout: () => http.Response('Timeout', 408),
        );
  }

  void _closeAllProxyResources() {
    for (final res in _proxyResources.values) {
      try {
        res.close();
      } catch (e, stackTrace) {
        logger.log(
          'ProxyManager: Error closing proxy resources',
          error: e,
          stackTrace: stackTrace,
        );
      }
    }
    _proxyResources.clear();
    _sharedProxyAddress = null;
  }

  /// Try to create a [YoutubeExplode] client that routes requests through a
  /// working proxy. Returns null if no proxy client could be created.
  ///
  /// **IMPORTANT**: Caller is responsible for calling `close()` on the returned
  /// [YoutubeExplode] when finished to free resources. Failure to close will leak
  /// HTTP connections and memory.
  Future<YoutubeExplode?> getYoutubeExplodeClient({
    int timeoutSeconds = 5,
  }) async {
    if (!useProxy.value) return null;
    if (!_hasFetched) await _fetchProxies();

    if (_proxiesByCountry.isEmpty) await _fetchProxies();

    if (_proxiesByCountry.isEmpty) return null;

    do {
      final proxy = await _getRandomProxy();
      if (proxy == null) break;

      _ProxyResources? resources;
      try {
        resources = _createProxyResources(
          proxy,
          timeoutSeconds: timeoutSeconds,
        );
        final ytClient = YoutubeExplode(
          httpClient: YoutubeHttpClient(resources.ioClient),
        );

        return ytClient;
      } catch (e, stackTrace) {
        resources?.close();
        logger.log(
          'ProxyManager: failed to create proxy youtube client for ${proxy.address}',
          error: e,
          stackTrace: stackTrace,
        );
        _discardProxy(proxy, reason: 'youtube client creation failed');
        continue;
      }
    } while (true);

    return null;
  }

  Future<void> _fetchSpysMe({bool allowWhenDisabled = false}) async {
    if (!useProxy.value && !allowWhenDisabled) return;
    try {
      const url = 'https://spys.me/proxy.txt';
      final response = await http
          .get(Uri.parse(url))
          .timeout(
            const Duration(seconds: 10),
            onTimeout: () => http.Response('', 408),
          );

      if (response.statusCode != 200) {
        _logProxyFetchError('spys.me', 'Status code: ${response.statusCode}');
        return;
      }

      if (response.body.isEmpty) return;

      response.body.split('\n').forEach((line) {
        if (line.trim().isEmpty || line.startsWith(';'))
          return; // Skip comments/empty lines

        // Use pre-compiled regex (constant)
        final match = _spysRegex.firstMatch(line);
        if (match != null) {
          final country = match.namedGroup('country') ?? '';
          if (country.isNotEmpty) {
            _addProxyCandidate(
              source: 'spys.me',
              address: '${match.namedGroup('ip')}:${match.namedGroup('port')}',
              country: country,
              isSsl: (match.namedGroup('ssl') ?? '').trim().isNotEmpty,
            );
          }
        }
      });
    } catch (e) {
      _logProxyFetchError('spys.me', e);
    }
  }

  void _logProxyFetchError(String source, dynamic error) {
    logger.log(
      'ProxyManager: Error fetching proxies from $source: $error',
      error: error,
    );
  }

  Future<void> _fetchProxyScrape({bool allowWhenDisabled = false}) async {
    if (!useProxy.value && !allowWhenDisabled) return;
    try {
      const url =
          'https://api.proxyscrape.com/v4/free-proxy-list/get?request=display_proxies&proxy_format=protocolipport&format=json&protocol=http&ssl=yes';
      final response = await http
          .get(Uri.parse(url))
          .timeout(
            const Duration(seconds: _fetchProxyTimeoutSeconds),
            onTimeout: () => http.Response('', 408),
          );
      if (response.statusCode != 200) return;

      Map<String, dynamic> result;
      try {
        result = jsonDecode(response.body);
      } catch (e) {
        _logProxyFetchError('proxyscrape.com', e);
        return; // Invalid JSON
      }

      if (result['proxies'] is! List) return;

      for (final proxyData in (result['proxies'] as List)) {
        if (proxyData is! Map) continue;

        if (proxyData['ip_data'] is Map &&
            (proxyData['alive'] ?? false) &&
            proxyData['ip_data']['countryCode'] != null) {
          final country = proxyData['ip_data']['countryCode'].toString();
          _addProxyCandidate(
            source: 'proxyscrape.com',
            address: '${proxyData['ip']}:${proxyData['port']}',
            country: country,
            isSsl: true,
          );
        }
      }
    } catch (e) {
      _logProxyFetchError('proxyscrape.com', e);
    }
  }

  Future<void> _fetchOpenProxyList({bool allowWhenDisabled = false}) async {
    if (!useProxy.value && !allowWhenDisabled) return;
    try {
      const url =
          'https://raw.githubusercontent.com/roosterkid/openproxylist/main/HTTPS.txt';
      final response = await http
          .get(Uri.parse(url))
          .timeout(
            const Duration(seconds: _fetchProxyTimeoutSeconds),
            onTimeout: () => http.Response('', 408),
          );
      if (response.statusCode != 200) return;
      response.body.split('\n').forEach((line) {
        // Use pre-compiled regex (constant)
        final match = _openProxyRegex.firstMatch(line);
        if (match != null) {
          final country = match.namedGroup('country') ?? '';
          if (country.isNotEmpty) {
            _addProxyCandidate(
              source: 'openproxylist',
              address: '${match.namedGroup('ip')}:${match.namedGroup('port')}',
              country: country,
              isSsl: true,
            );
          }
        }
      });
    } catch (e) {
      _logProxyFetchError('openproxylist', e);
    }
  }

  Future<void> _fetchGeonode({bool allowWhenDisabled = false}) async {
    if (!useProxy.value && !allowWhenDisabled) return;
    try {
      const url =
          'https://proxylist.geonode.com/api/proxy-list?limit=50&page=1&sort_by=lastChecked&sort_type=desc&protocols=http%2Chttps';
      final response = await http
          .get(Uri.parse(url))
          .timeout(
            const Duration(seconds: _fetchProxyTimeoutSeconds),
            onTimeout: () => http.Response('', 408),
          );
      if (response.statusCode != 200) return;

      final result = jsonDecode(response.body);
      final data = result['data'];
      if (data is! List) return;

      for (final item in data) {
        if (item is! Map) continue;
        final ip = item['ip'];
        final port = item['port'];
        final country = item['country'];

        if (ip != null && port != null && country != null) {
          _addProxyCandidate(
            source: 'geonode',
            address: '$ip:$port',
            country: country,
            isSsl: true,
          );
        }
      }
    } catch (e) {
      _logProxyFetchError('geonode', e);
    }
  }

  Future<void> _fetchProxifly({bool allowWhenDisabled = false}) async {
    if (!useProxy.value && !allowWhenDisabled) return;
    try {
      const url =
          'https://raw.githubusercontent.com/proxifly/free-proxy-list/main/proxies/protocols/http/data.txt';
      final response = await http
          .get(Uri.parse(url))
          .timeout(
            const Duration(seconds: _fetchProxyTimeoutSeconds),
            onTimeout: () => http.Response('', 408),
          );
      if (response.statusCode != 200) {
        _logProxyFetchError('proxifly', 'Status code: ${response.statusCode}');
        return;
      }

      for (final line in response.body.split('\n')) {
        final value = line.trim();
        if (value.isEmpty) continue;
        final uri = Uri.tryParse(value);
        if (uri == null ||
            uri.scheme != 'http' ||
            uri.host.isEmpty ||
            uri.host.contains(':') ||
            !uri.hasPort ||
            uri.port < 1 ||
            uri.port > 65535) {
          continue;
        }

        _addProxyCandidate(
          source: 'proxifly',
          address: '${uri.host}:${uri.port}',
          country: 'Unknown',
        );
      }
    } catch (e) {
      _logProxyFetchError('proxifly', e);
    }
  }
}

final ytClient = ProxyManager().getClientSync();
