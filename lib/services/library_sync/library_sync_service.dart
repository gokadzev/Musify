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
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/main.dart' show logger;
import 'package:musify/services/artist_service.dart' show ytMusicClient;
import 'package:musify/services/common_services.dart';
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/library_sync/spotify/spotify_auth.dart';
import 'package:musify/services/library_sync/spotify/spotify_export.dart';
import 'package:musify/services/library_sync/spotify/spotify_sync_provider.dart';
import 'package:musify/services/library_sync/sync_engine.dart';
import 'package:musify/services/library_sync/sync_models.dart';
import 'package:musify/services/library_sync/track_matcher.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/services/router_service.dart';
import 'package:musify/utilities/formatter.dart';
import 'package:musify/utilities/platform_utils.dart';
import 'package:musify/utilities/url_launcher.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

/// Name of the Hive box holding sync state and matches. It is not part of
/// Musify's backup. Sign-in tokens live in `userNoBackup`.
const librarySyncBoxName = 'librarySync';

/// How often the library is synced automatically.
enum SyncFrequency {
  manual,

  /// At start-up, when the app comes back, every 15 minutes and shortly
  /// after a library change, while the app runs.
  realtime,
  daily,
  weekly;

  Duration? get interval => switch (this) {
    SyncFrequency.manual => null,
    SyncFrequency.realtime => const Duration(minutes: 15),
    SyncFrequency.daily => const Duration(days: 1),
    SyncFrequency.weekly => const Duration(days: 7),
  };

  static SyncFrequency parse(Object? value) => SyncFrequency.values.firstWhere(
    (f) => f.name == value,
    orElse: () => SyncFrequency.manual,
  );
}

class HiveSyncStore implements SyncStore {
  HiveSyncStore(this.box);

  final Box box;

  @override
  dynamic get(String key) => box.get(key);

  @override
  Future<void> put(String key, dynamic value) => box.put(key, value);

  @override
  Future<void> delete(String key) => box.delete(key);

  @override
  Iterable<dynamic> get keys => box.keys;
}

/// Musify's liked songs and custom playlists, seen by the sync engine.
///
/// Playlists go through the existing playlist functions. They only use a
/// [BuildContext] for their messages, and the sync only runs while the app
/// does, so the navigator's context is enough.
class MusifySyncLibrary implements LocalSyncLibrary {
  BuildContext get _context => NavigationManager().context;

  @override
  List<Map> likedSongs() => userLikedSongsList.value.whereType<Map>().toList();

  /// Liked songs are added in one write rather than one per song, which
  /// matters on a first sync of a large library.
  @override
  Future<void> addLikedSongs(List<Map> songs) async {
    final liked = userLikedSongsList.value;
    final likedIds = {
      for (final song in liked)
        if (song is Map) song['ytid']?.toString(),
    };
    final newSongs = [
      for (final song in songs)
        if (likedIds.add(song['ytid']?.toString())) Map.of(song),
    ];
    if (newSongs.isEmpty) return;
    userLikedSongsList.value = [...newSongs, ...liked];
    await addOrUpdateData<List>('user', 'likedSongs', userLikedSongsList.value);
  }

  @override
  Future<void> removeLikedSongs(List<String> ytids) async {
    final ids = ytids.toSet();
    final remaining = [
      for (final song in userLikedSongsList.value)
        if (song is! Map || !ids.contains(song['ytid']?.toString())) song,
    ];
    if (remaining.length == userLikedSongsList.value.length) return;
    userLikedSongsList.value = remaining;
    await addOrUpdateData<List>('user', 'likedSongs', userLikedSongsList.value);
  }

  Map? _playlist(String playlistId) => getUserCustomPlaylists()
      .where((p) => p['ytid']?.toString() == playlistId)
      .firstOrNull;

  @override
  List<Map>? playlistSongs(String playlistId) {
    final playlist = _playlist(playlistId);
    if (playlist == null) return null;
    return (playlist['list'] as List? ?? const []).whereType<Map>().toList();
  }

  @override
  Future<String> createPlaylist(String name) async =>
      createCustomPlaylist(name, null, _context).$2;

  @override
  Future<void> addPlaylistSongs(String playlistId, List<Map> songs) async {
    addSongsInCustomPlaylist(_context, playlistId, songs);
  }

  @override
  Future<void> removePlaylistSongs(
    String playlistId,
    List<String> ytids,
  ) async {
    final playlist = _playlist(playlistId);
    if (playlist == null) return;
    for (final ytid in ytids) {
      removeSongFromPlaylist(playlist, {'ytid': ytid});
    }
  }
}

/// Spotify account, settings and runs of the library sync.
class LibrarySyncService {
  LibrarySyncService._();

  static final instance = LibrarySyncService._();

  late final SyncStore store;
  late final SpotifyAuth spotifyAuth;
  late final SpotifySyncProvider spotify;
  bool _initialised = false;

  static const _frequencyKey = 'spotify:frequency';
  static const _likedKey = 'spotify:syncLiked';
  static const _playlistsKey = 'spotify:playlists';
  static const _accountKey = 'spotify:account';
  static const _lastSyncKey = 'spotify:lastSync';

  final isConnected = ValueNotifier<bool>(false);
  final accountName = ValueNotifier<String?>(null);
  final frequency = ValueNotifier<SyncFrequency>(SyncFrequency.manual);
  final syncLikedSongs = ValueNotifier<bool>(true);
  final linkedPlaylists = ValueNotifier<List<SyncCollection>>([]);
  final isSyncing = ValueNotifier<bool>(false);
  final lastSyncAt = ValueNotifier<DateTime?>(null);
  final lastReport = ValueNotifier<SyncReport?>(null);

  /// Set when the last run failed because the account must be connected
  /// again; shown in the settings.
  final authProblem = ValueNotifier<String?>(null);

  Timer? _timer;
  Timer? _debounce;
  HttpServer? _callbackServer;
  Completer<void>? _pendingSignIn;

  bool get isSupportedPlatform => isAndroidPlatform || isDesktopPlatform;

  String get redirectUri =>
      isAndroidPlatform ? spotifyMobileRedirectUri : spotifyDesktopRedirectUri;

  Future<void> initialise() async {
    if (_initialised || !isSupportedPlatform) return;
    _initialised = true;

    final box = await Hive.openBox(librarySyncBoxName);
    store = HiveSyncStore(box);
    // Tokens and the client ID stay on this device: userNoBackup is left out
    // of Android backups and of Musify's own backup.
    spotifyAuth = SpotifyAuth(store: HiveSyncStore(Hive.box('userNoBackup')));
    spotify = SpotifySyncProvider(auth: spotifyAuth);

    isConnected.value = spotifyAuth.isSignedIn;
    accountName.value = store.get(_accountKey)?.toString();
    frequency.value = SyncFrequency.parse(store.get(_frequencyKey));
    syncLikedSongs.value = store.get(_likedKey) as bool? ?? true;
    linkedPlaylists.value = [
      for (final json in (store.get(_playlistsKey) as List? ?? const []))
        if (json is Map) SyncCollection.fromJson(json),
    ];
    final last = store.get(_lastSyncKey);
    if (last is int)
      lastSyncAt.value = DateTime.fromMillisecondsSinceEpoch(last);

    _applySchedule();
    // The first automatic sync waits for the app to be up: playlists are
    // written through the navigator's context.
    Timer(const Duration(seconds: 20), () => unawaited(syncIfDue()));
  }

  // Account

  Future<void> setClientId(String clientId) async {
    await spotifyAuth.setClientId(clientId);
  }

  /// Opens the Spotify sign-in page and waits until the browser comes back.
  Future<void> connect() async {
    _pendingSignIn?.completeError(const SyncAuthException('Cancelled'));
    final completer = _pendingSignIn = Completer<void>();
    if (!isAndroidPlatform) await _startCallbackServer();
    final url = await spotifyAuth.beginAuthorization(redirectUri);
    await launchURL(url);
    try {
      await completer.future.timeout(const Duration(minutes: 10));
    } finally {
      _pendingSignIn = null;
      await _stopCallbackServer();
    }
  }

  /// Handles a `musify://spotify-callback` link. Returns `true` when [uri]
  /// was the answer to a sign-in.
  bool handleCallback(Uri uri) {
    if (!_initialised || !spotifyAuth.isCallback(uri)) return false;
    unawaited(_finishSignIn(uri));
    return true;
  }

  Future<void> _finishSignIn(Uri uri) async {
    final completer = _pendingSignIn;
    try {
      await spotifyAuth.completeAuthorization(uri);
      final profile = await spotify.fetchProfile();
      await store.put(_accountKey, profile.name);
      accountName.value = profile.name;
      isConnected.value = true;
      authProblem.value = null;
      _applySchedule();
      if (completer != null && !completer.isCompleted) completer.complete();
    } catch (e, stackTrace) {
      logger.log('Spotify sign-in failed', error: e, stackTrace: stackTrace);
      if (e is SyncAuthException && !spotifyAuth.isSignedIn) {
        isConnected.value = false;
      }
      if (completer != null && !completer.isCompleted) {
        completer.completeError(e, stackTrace);
      }
    }
  }

  Future<void> _startCallbackServer() async {
    await _stopCallbackServer();
    _callbackServer = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      spotifyDesktopRedirectPort,
    );
    _callbackServer!.listen((request) async {
      final uri = Uri.parse(spotifyDesktopRedirectUri)
          .replace(queryParameters: request.uri.queryParameters);
      final handled = request.uri.path == '/callback' && handleCallback(uri);
      request.response
        ..statusCode = handled ? HttpStatus.ok : HttpStatus.notFound
        ..headers.contentType = ContentType.html
        ..write(
          handled
              ? '<!DOCTYPE html><meta charset="utf-8"><title>Musify</title>'
                    '<p style="font-family:sans-serif">Musify is connected to '
                    'Spotify. You can close this tab.</p>'
              : 'Not found',
        );
      await request.response.close();
    });
  }

  Future<void> _stopCallbackServer() async {
    await _callbackServer?.close(force: true);
    _callbackServer = null;
  }

  /// Signs out and forgets the sync state, so a later sign-in (maybe to
  /// another account) starts with a merge that deletes nothing.
  Future<void> disconnect() async {
    await spotifyAuth.signOut();
    final keys = store.keys
        .whereType<String>()
        .where((k) => k.startsWith('base:spotify:'))
        .toList();
    for (final key in keys) {
      await store.delete(key);
    }
    await store.delete(_accountKey);
    await store.delete(_lastSyncKey);
    isConnected.value = false;
    accountName.value = null;
    lastSyncAt.value = null;
    lastReport.value = null;
    authProblem.value = null;
    _applySchedule();
    await setLinkedPlaylists([]);
  }

  // Settings

  Future<void> setFrequency(SyncFrequency value) async {
    frequency.value = value;
    await store.put(_frequencyKey, value.name);
    _applySchedule();
  }

  Future<void> setSyncLikedSongs(bool value) async {
    syncLikedSongs.value = value;
    await store.put(_likedKey, value);
  }

  Future<void> setLinkedPlaylists(List<SyncCollection> playlists) async {
    linkedPlaylists.value = List.unmodifiable(playlists);
    await store.put(_playlistsKey, [for (final p in playlists) p.toJson()]);
  }

  Future<void> linkSpotifyPlaylist(RemotePlaylist playlist) async {
    if (linkedPlaylists.value.any((c) => c.remoteId == playlist.id)) return;
    await setLinkedPlaylists([
      ...linkedPlaylists.value,
      SyncCollection.playlist(name: playlist.name, remoteId: playlist.id),
    ]);
  }

  Future<void> linkMusifyPlaylist(String playlistId, String name) async {
    if (linkedPlaylists.value.any((c) => c.localId == playlistId)) return;
    await setLinkedPlaylists([
      ...linkedPlaylists.value,
      SyncCollection.playlist(name: name, localId: playlistId),
    ]);
  }

  /// Stops syncing a playlist. Its state is forgotten, so linking it again
  /// later merges both sides instead of deleting songs.
  Future<void> unlinkPlaylist(SyncCollection collection) async {
    await store.delete('base:${spotify.id}:${collection.stateKey}');
    await setLinkedPlaylists([
      for (final c in linkedPlaylists.value)
        if (c.stateKey != collection.stateKey) c,
    ]);
  }

  Future<List<RemotePlaylist>> fetchSpotifyPlaylists() =>
      spotify.fetchPlaylists();

  // Runs

  /// Arms the timers, and the library watch in real-time mode, only while
  /// an account is connected and the sync is automatic.
  void _applySchedule() {
    _timer?.cancel();
    _timer = null;
    _debounce?.cancel();
    _watchLibrary(false);
    final value = frequency.value;
    if (value == SyncFrequency.manual || !isConnected.value) return;
    // Daily and weekly runs are checked every hour while the app runs.
    final tick = value == SyncFrequency.realtime
        ? value.interval!
        : const Duration(hours: 1);
    _timer = Timer.periodic(tick, (_) => unawaited(syncIfDue()));
    if (value == SyncFrequency.realtime) _watchLibrary(true);
  }

  bool _watchingLibrary = false;

  void _watchLibrary(bool watch) {
    if (watch == _watchingLibrary) return;
    _watchingLibrary = watch;
    for (final notifier in [
      userLikedSongsList,
      userCustomPlaylists,
      userPlaylistFolders,
    ]) {
      watch
          ? notifier.addListener(_onLibraryChanged)
          : notifier.removeListener(_onLibraryChanged);
    }
  }

  Future<void> _syncQuietly() async {
    try {
      await syncNow();
    } catch (e, stackTrace) {
      logger.log('Spotify sync failed', error: e, stackTrace: stackTrace);
    }
  }

  void _onLibraryChanged() {
    // Changes made by the sync itself are not a reason to sync again.
    if (isSyncing.value) return;
    _debounce?.cancel();
    _debounce = Timer(
      const Duration(seconds: 30),
      () => unawaited(_syncQuietly()),
    );
  }

  /// Called at start-up and when the app comes back to the foreground.
  Future<void> syncIfDue() async {
    if (!_initialised || !isConnected.value) return;
    final interval = frequency.value.interval;
    if (interval == null) return;
    final last = lastSyncAt.value;
    final dueAfter = frequency.value == SyncFrequency.realtime
        ? const Duration(minutes: 5)
        : interval;
    if (last != null && DateTime.now().difference(last) < dueAfter) return;
    await _syncQuietly();
  }

  /// Runs a sync of the liked songs and linked playlists.
  Future<SyncReport?> syncNow({SyncProgress? onProgress}) async {
    if (!_initialised || !isConnected.value || isSyncing.value) return null;
    isSyncing.value = true;
    _debounce?.cancel();
    try {
      final engine = LibrarySyncEngine(
        provider: spotify,
        library: MusifySyncLibrary(),
        store: store,
        searchLocal: _searchYouTube,
        onError: (error, stackTrace) => logger.log(
          'Spotify sync failed for a playlist',
          error: error,
          stackTrace: stackTrace,
        ),
      );
      final collections = [
        if (syncLikedSongs.value) const SyncCollection.liked(),
        ...linkedPlaylists.value,
      ];
      final (report, updated) = await engine.run(
        collections,
        onProgress: onProgress,
      );
      await setLinkedPlaylists([
        for (final collection in updated)
          // A playlist deleted in Musify stops being synced.
          if (!collection.isLiked &&
              (collection.localId == null ||
                  getUserCustomPlaylists().any(
                    (p) => p['ytid']?.toString() == collection.localId,
                  )))
            collection,
      ]);
      final now = DateTime.now();
      lastSyncAt.value = now;
      lastReport.value = report;
      authProblem.value = null;
      await store.put(_lastSyncKey, now.millisecondsSinceEpoch);
      return report;
    } on SyncAuthException catch (e) {
      authProblem.value = e.message;
      if (!spotifyAuth.isSignedIn) {
        isConnected.value = false;
        _applySchedule();
      }
      rethrow;
    } finally {
      isSyncing.value = false;
    }
  }

  // Spotify data export (no Premium needed)

  static const _exportPlaylistsKey = 'spotify-export:playlists';

  final isImportingExport = ValueNotifier<bool>(false);
  final lastExportReport = ValueNotifier<SyncReport?>(null);

  /// Brings the liked songs and playlists of a Spotify data export into
  /// Musify. Importing a newer export later adds what is new and removes
  /// what was removed on Spotify since; songs removed in Musify stay
  /// removed. Returns `null` when the file holds no library.
  Future<SyncReport?> importSpotifyExport(
    SpotifyExport export, {
    SyncProgress? onProgress,
  }) async {
    if (!_initialised || export.isEmpty || isImportingExport.value) {
      return null;
    }
    isImportingExport.value = true;
    try {
      final saved = Map<String, String>.from(
        store.get(_exportPlaylistsKey) as Map? ?? const {},
      );
      final engine = LibrarySyncEngine(
        provider: SpotifyExportProvider(export),
        library: MusifySyncLibrary(),
        store: store,
        searchLocal: _searchYouTube,
        direction: SyncDirection.remoteToLocal,
        // Same track ids as the Web API: matches are shared with the sync.
        matcher: TrackMatcher(store: store, providerId: spotify.id),
        onError: (error, stackTrace) => logger.log(
          'Spotify export import failed for a playlist',
          error: error,
          stackTrace: stackTrace,
        ),
      );
      final (report, updated) = await engine.run([
        if (export.likedTracks.isNotEmpty) const SyncCollection.liked(),
        // Playlists missing from this export are left alone.
        for (final playlist in export.playlists)
          SyncCollection.playlist(
            name: playlist.name,
            remoteId: playlist.id,
            localId: saved[playlist.id],
          ),
      ], onProgress: onProgress);
      for (final collection in updated) {
        if (collection.remoteId != null && collection.localId != null) {
          saved[collection.remoteId!] = collection.localId!;
        }
      }
      await store.put(_exportPlaylistsKey, saved);
      lastExportReport.value = report;
      return report;
    } finally {
      isImportingExport.value = false;
    }
  }

  /// Finds the YouTube Music song of a Spotify track, the same way the
  /// Spotify CSV import does.
  Future<Map?> _searchYouTube(RemoteTrack track) async {
    try {
      final video = await ytMusicClient.music.searchSong(
        '${track.title} ${track.mainArtist}',
        expectedArtist: track.mainArtist,
        expectedTitle: track.title,
      );
      await Future<void>.delayed(const Duration(milliseconds: 150));
      return video == null ? null : returnSongLayout(0, video);
    } on RequestLimitExceededException {
      throw const SyncRateLimitedException();
    }
  }

  @visibleForTesting
  Future<void> dispose() async {
    _timer?.cancel();
    _debounce?.cancel();
    _watchLibrary(false);
    await _stopCallbackServer();
  }
}
