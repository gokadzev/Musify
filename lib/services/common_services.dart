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
import 'dart:math';

import 'package:flutter/widgets.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:http/http.dart' as http;
import 'package:musify/constants/clients.dart';
import 'package:musify/main.dart' show logger;
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/io_service.dart';
import 'package:musify/services/local_files_service.dart';
import 'package:musify/services/lyrics_manager.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/services/proxy_manager.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/utilities/app_utils.dart';
import 'package:musify/utilities/formatter.dart';
import 'package:musify/utilities/map_utils.dart';
import 'package:musify/utilities/sponsor_block_utils.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

const _autoPickMaxDuration = Duration(minutes: 8);
const _autoPickMinDuration = Duration(seconds: 30);

List globalSongs = [];

ValueNotifier<List> userLikedSongsList = ValueNotifier<List>(
  Hive.box('user').get('likedSongs', defaultValue: []),
);

ValueNotifier<List<String>> userLikedRadioStations =
    ValueNotifier<List<String>>(
      List<String>.from(
        Hive.box('user').get('likedRadioStations', defaultValue: []),
      ),
    );

ValueNotifier<List> userRecentlyPlayed = ValueNotifier<List>(
  Hive.box('user').get('recentlyPlayedSongs', defaultValue: []),
);
ValueNotifier<List> userOfflineSongs = ValueNotifier<List>(
  Hive.box('userNoBackup').get('offlineSongs', defaultValue: []),
);

/// The ids of the songs in [source], rebuilt on read once the list has been
/// replaced. Not a listener: one added earlier would still read the old ids.
Set<String> Function() _createSongIdCache(ValueNotifier<List> source) {
  List? cachedList;
  var ids = <String>{};

  return () {
    if (!identical(cachedList, source.value)) {
      cachedList = source.value;
      ids = _songIds(source.value);
    }
    return ids;
  };
}

Set<String> _songIds(Iterable songs) =>
    songs.whereType<Map>().map(songYtid).whereType<String>().toSet();

final _cachedLikedSongIds = _createSongIdCache(userLikedSongsList);
final _cachedOfflineSongIds = _createSongIdCache(userOfflineSongs);

var _songLikeUpdateToken = 0;
final _latestSongLikeUpdateTokens = <String, int>{};

final lyrics = ValueNotifier<String?>(null);
String? lastFetchedLyrics;

void reloadSongLibraryStateFromStorage() {
  final userBox = Hive.box('user');
  userLikedRadioStations.value = List<String>.from(
    userBox.get('likedRadioStations', defaultValue: []),
  );
  userLikedSongsList.value = List.from(
    userBox.get('likedSongs', defaultValue: []),
  );
  userRecentlyPlayed.value = List.from(
    userBox.get('recentlyPlayedSongs', defaultValue: []),
  );
}

// Timeouts and durations used across manifest fetching and cache validation.
const Duration _manifestTimeout = Duration(seconds: 30);
const Duration _cacheValidationDuration = Duration(hours: 1);
const Duration _urlValidationTimeout = Duration(seconds: 3);
const Duration _urlExpiryMargin = Duration(minutes: 1);

/// Fetches a stream manifest for a song, honoring proxy settings.
Future<StreamManifestWithHeaders?> _fetchStreamManifest(String songId) async {
  if (useProxy.value) {
    return ProxyManager().getSongManifest(songId).timeout(_manifestTimeout);
  }

  try {
    return await getManifestWithFallback(
      ytClient,
      songId,
      timeout: _manifestTimeout,
    );
  } on Exception catch (error, stackTrace) {
    logger.log(
      'Direct stream lookup failed for $songId; trying proxy fallback',
      error: error,
      stackTrace: stackTrace,
    );
    final manifest = await ProxyManager()
        .getSongManifestViaProxy(songId)
        .timeout(_manifestTimeout);
    if (manifest != null) return manifest;
    Error.throwWithStackTrace(error, stackTrace);
  }
}

/// Where stream manifests come from.
@visibleForTesting
var manifestOf = _fetchStreamManifest;

typedef ResolvedSongStream = ({String url, Map<String, String>? headers});

final Map<String, Future<void>> _streamCacheLocks = {};

Future<T> _withStreamCacheLock<T>(
  String songId,
  Future<T> Function() action,
) async {
  final previous = _streamCacheLocks[songId] ?? Future<void>.value();
  final done = Completer<void>();
  _streamCacheLocks[songId] = done.future;
  await previous;
  try {
    return await action();
  } finally {
    done.complete();
    if (identical(_streamCacheLocks[songId], done.future)) {
      unawaited(_streamCacheLocks.remove(songId));
    }
  }
}

/// Returns a cached stream and its own headers if both are still valid.
Future<ResolvedSongStream?> _getCachedSongStream(
  String songId,
  String cacheKey,
  String quality,
  int generation,
  Duration cacheDuration,
) => _withStreamCacheLock(songId, () async {
  if (generation != _streamGeneration(songId)) return null;
  Future<void> dropCheckedUrl() async {
    if (generation != _streamGeneration(songId)) return;
    _selectedAudioStreams.remove(_selectedAudioStreamKey(songId, quality));
    await deleteData('cache', cacheKey);
    await deleteData('cache', '${cacheKey}_date');
  }

  final cached = await getData(
    'cache',
    cacheKey,
    cachingDuration: cacheDuration,
  );

  if (cached == null) return null;
  if (cached is! Map ||
      cached['url'] is! String ||
      (cached['url'] as String).isEmpty ||
      cached['headers'] is! Map ||
      (cached['headers'] as Map).entries.any(
        (entry) => entry.key is! String || entry.value is! String,
      )) {
    // Older backups contain only a URL, so its client cannot be identified.
    await dropCheckedUrl();
    return null;
  }

  final cachedUrl = cached['url'] as String;
  final headers = Map<String, String>.from(cached['headers'] as Map);
  if (_isUrlExpired(cachedUrl)) {
    await dropCheckedUrl();
    return null;
  }

  final cacheBox = await Hive.openBox('cache');
  final cacheDate = cacheBox.get('${cacheKey}_date') as DateTime?;
  final now = DateTime.now();
  final isOld =
      cacheDate != null && now.difference(cacheDate) > _cacheValidationDuration;

  if (!isOld) {
    return generation == _streamGeneration(songId)
        ? (url: cachedUrl, headers: headers)
        : null;
  }

  if (await _validateCachedUrl(cachedUrl, headers)) {
    return generation == _streamGeneration(songId)
        ? (url: cachedUrl, headers: headers)
        : null;
  }

  await dropCheckedUrl();
  return null;
});

/// Whether a stream URL's `expire` timestamp (Unix seconds) has passed.
/// URLs without a parsable `expire` are reported as not expired.
bool _isUrlExpired(String url) {
  final expire = int.tryParse(
    Uri.tryParse(url)?.queryParameters['expire'] ?? '',
  );
  if (expire == null) return false;
  final expiresAt = DateTime.fromMillisecondsSinceEpoch(expire * 1000)
      .subtract(_urlExpiryMargin);
  return DateTime.now().isAfter(expiresAt);
}

/// Checks if a cached URL still responds successfully.
Future<bool> _validateCachedUrl(
  String cachedUrl,
  Map<String, String> headers,
) async {
  try {
    final response = await http
        .head(Uri.parse(cachedUrl), headers: headers)
        .timeout(_urlValidationTimeout);
    return response.statusCode >= 200 && response.statusCode < 300;
  } catch (_) {
    return false;
  }
}

Future<List> fetchSongsList(String searchQuery) async {
  try {
    // If not in cache, perform the search
    final List<Video> searchResults = await ytClient.search.search(searchQuery);
    final songsList = searchResults
        .map((video) => returnSongLayout(0, video))
        .toList();

    return songsList;
  } catch (e, stackTrace) {
    logger.log('Error in fetchSongsList', error: e, stackTrace: stackTrace);
    return [];
  }
}

Future<List> getRecommendedSongs() async {
  try {
    if (externalRecommendations.value && userRecentlyPlayed.value.isNotEmpty) {
      return await _getRecommendationsFromRecentlyPlayed();
    } else {
      return await _getRecommendationsFromMixedSources();
    }
  } catch (e, stackTrace) {
    logger.log(
      'Error in getRecommendedSongs',
      error: e,
      stackTrace: stackTrace,
    );
    return [];
  }
}

Future<List> _getRecommendationsFromRecentlyPlayed() async {
  final latest = userRecentlyPlayed.value.take(20).toList();
  final picks = latest.asMap().entries.toList()..shuffle();
  final seeds = (picks.take(5).toList()..sort((a, b) => a.key.compareTo(b.key)))
      .map((entry) => entry.value)
      .toList();

  return _getRecommendationsFromSeedSongs(seeds);
}

/// Expands seed songs into related videos and ranks them for home and playlist recommendations.
Future<List> _getRecommendationsFromSeedSongs(List seedSongs) async {
  final seeds = seedSongs
      .whereType<Map>()
      .where((song) => (song['ytid']?.toString() ?? '').isNotEmpty)
      .toList();
  if (seeds.isEmpty) return [];

  final seedIds = seeds.map((song) => song['ytid'].toString()).toSet();
  final scores = <String, double>{};
  final songMap = <String, Map>{};

  final futures = seeds.asMap().entries.map((entry) async {
    final seedIndex = entry.key;
    final songData = entry.value;
    try {
      await () async {
        final song = await ytClient.videos.get(songData['ytid']);
        final related = await ytClient.videos.getRelatedVideos(song) ?? [];
        var rank = 0;
        for (final video in related) {
          if (rank >= 8) break;
          if (!_looksLikeSingleSong(video)) continue;
          final s = returnSongLayout(0, video);
          final id = s['ytid']?.toString();
          if (id == null || seedIds.contains(id)) continue;
          final positionWeight = 1.0 - (rank / 8);
          final recencyWeight = 1.0 - (seedIndex / seeds.length);
          scores[id] = (scores[id] ?? 0) + positionWeight * recencyWeight;
          songMap[id] = s;
          rank++;
        }
      }().timeout(const Duration(seconds: 10));
    } catch (e, st) {
      logger.log(
        'related videos error for ${songData['ytid']}',
        error: e,
        stackTrace: st,
      );
    }
  }).toList();

  await Future.wait(futures);

  final sorted = scores.entries.toList()
    ..sort((a, b) => b.value.compareTo(a.value));
  return sorted.take(15).map((e) => songMap[e.key]!).toList();
}

/// Number of playlist tracks used to seed recommendations while keeping network cost bounded.
const _playlistRecommendationSeedCount = 5;

/// In-memory recommendations cache keyed by playlist ytid and cleared on app restart.
final Map<String, List> _playlistRecommendationsCache = {};

/// Gets playlist-seeded recommendations, reusing cached results and returning an empty list on failure.
Future<List> getRecommendedSongsForPlaylist(
  String playlistId,
  List playlistSongs,
) async {
  try {
    final existingIds = playlistSongs
        .whereType<Map>()
        .map((song) => song['ytid']?.toString())
        .toSet();

    final cached = _playlistRecommendationsCache[playlistId];
    if (cached != null) {
      final stillFresh = cached
          .where((song) => !existingIds.contains(song['ytid']?.toString()))
          .toList();
      if (stillFresh.isNotEmpty) return stillFresh;
    }

    final seeds = _sampleSeedSongs(
      playlistSongs,
      _playlistRecommendationSeedCount,
    );
    final recommendations = await _getRecommendationsFromSeedSongs(seeds);
    final filtered = recommendations
        .where((song) => !existingIds.contains(song['ytid']?.toString()))
        .toList();

    _playlistRecommendationsCache[playlistId] = filtered;
    return filtered;
  } catch (e, stackTrace) {
    logger.log(
      'Error in getRecommendedSongsForPlaylist',
      error: e,
      stackTrace: stackTrace,
    );
    return [];
  }
}

/// Uniformly samples up to [count] valid songs in one pass without copying or shuffling the playlist.
List<Map> _sampleSeedSongs(List songs, int count) {
  final random = Random();
  final reservoir = <Map>[];
  var seen = 0;

  for (final song in songs) {
    if (song is! Map || (song['ytid']?.toString() ?? '').isEmpty) continue;
    seen++;
    if (reservoir.length < count) {
      reservoir.add(song);
    } else {
      final slot = random.nextInt(seen);
      if (slot < count) reservoir[slot] = song;
    }
  }

  return reservoir;
}

Future<List> _getRecommendationsFromMixedSources() async {
  final recommendationSources = <Iterable<dynamic>>[
    userLikedSongsList.value,
    userRecentlyPlayed.value,
  ];

  if (globalSongs.isEmpty) {
    const playlistId = 'PLgzTt0k8mXzEk586ze4BjvDXR7c-TUSnx';
    globalSongs = await getSongsFromPlaylist(playlistId);
  }
  recommendationSources.add(globalSongs.take(10));

  for (final userPlaylist in userCustomPlaylists.value) {
    final playlistSongs = userPlaylist['list'];
    if (playlistSongs is List) {
      recommendationSources.add(_sampleSeedSongs(playlistSongs, 5));
    }
  }

  return sampleUniqueSongs(recommendationSources, 15);
}

Future<void> updateSongLikeStatus(
  dynamic songId,
  bool add, {
  Map? songData,
}) async {
  final normalizedSongId = songId?.toString().trim() ?? '';
  if (normalizedSongId.isEmpty || isLocalSongId(normalizedSongId)) return;

  final updateToken = ++_songLikeUpdateToken;
  _latestSongLikeUpdateTokens[normalizedSongId] = updateToken;

  try {
    final songToAdd = add
        ? await _resolveSongForLikedStatus(normalizedSongId, songData)
        : null;

    if (_latestSongLikeUpdateTokens[normalizedSongId] != updateToken) {
      return;
    }

    final updatedLikedSongs = _deduplicateLikedSongs(userLikedSongsList.value);

    if (add) {
      if (songToAdd != null &&
          !updatedLikedSongs.any(
            (song) => song['ytid']?.toString() == normalizedSongId,
          )) {
        updatedLikedSongs.insert(0, songToAdd);
      }
    } else {
      updatedLikedSongs.removeWhere(
        (song) => song['ytid']?.toString() == normalizedSongId,
      );
    }

    if (_likedSongIdsAreEqual(userLikedSongsList.value, updatedLikedSongs)) {
      return;
    }

    userLikedSongsList.value = updatedLikedSongs;
    unawaited(
      addOrUpdateData<List>('user', 'likedSongs', userLikedSongsList.value),
    );
  } catch (e, stackTrace) {
    logger.log(
      'Error updating song like status',
      error: e,
      stackTrace: stackTrace,
    );
  } finally {
    // Only the newest request for a song may clear its entry; an older one
    // that finishes late still sees a different token and is ignored above.
    if (_latestSongLikeUpdateTokens[normalizedSongId] == updateToken) {
      _latestSongLikeUpdateTokens.remove(normalizedSongId);
    }
  }
}

Future<Map?> _resolveSongForLikedStatus(String songId, Map? songData) async {
  if (songData?['ytid']?.toString() == songId) {
    return Map<String, dynamic>.from(songData!);
  }

  final cachedSong = findSongByYtid(userLikedSongsList.value, songId);
  if (cachedSong != null) return Map<String, dynamic>.from(cachedSong);

  return getSongDetails(userLikedSongsList.value.length, songId);
}

List _deduplicateLikedSongs(Iterable<dynamic> likedSongs) {
  final seenSongIds = <String>{};
  final deduplicatedSongs = [];

  for (final song in likedSongs) {
    if (song is! Map) {
      deduplicatedSongs.add(song);
      continue;
    }

    final songId = song['ytid']?.toString();
    if (songId == null || songId.isEmpty) {
      deduplicatedSongs.add(song);
      continue;
    }

    if (seenSongIds.add(songId)) {
      deduplicatedSongs.add(song);
    }
  }

  return deduplicatedSongs;
}

bool _likedSongIdsAreEqual(List previous, List updated) {
  if (previous.length != updated.length) return false;

  for (var i = 0; i < previous.length; i++) {
    final previousSong = previous[i];
    final updatedSong = updated[i];
    if (previousSong is! Map || updatedSong is! Map) {
      if (previousSong != updatedSong) return false;
      continue;
    }

    if (previousSong['ytid']?.toString() != updatedSong['ytid']?.toString()) {
      return false;
    }
  }

  return true;
}

Future<void> renameSongInLikedSongs(
  dynamic songId,
  String newTitle,
  String newArtist,
) async {
  try {
    final songIndex = userLikedSongsList.value.indexWhere(
      (song) => song['ytid'] == songId,
    );

    if (songIndex != -1) {
      final updatedList = List.from(userLikedSongsList.value);
      updatedList[songIndex] = Map.from(updatedList[songIndex] as Map)
        ..['title'] = newTitle
        ..['artist'] = newArtist;
      userLikedSongsList.value = updatedList;

      unawaited(
        addOrUpdateData<List>('user', 'likedSongs', userLikedSongsList.value),
      );
    }
  } catch (e, stackTrace) {
    logger.log(
      'Error renaming song in liked songs',
      error: e,
      stackTrace: stackTrace,
    );
    rethrow;
  }
}

bool isSongAlreadyLiked(songIdToCheck) {
  final songId = songIdToCheck?.toString();
  return songId != null && _cachedLikedSongIds().contains(songId);
}

bool isPlaylistAlreadyLiked(playlistIdToCheck) {
  final playlistId = playlistIdToCheck?.toString();
  if (playlistId == null || playlistId.isEmpty) return false;
  return userLikedPlaylists.value.any(
    (playlist) => playlist['ytid']?.toString() == playlistId,
  );
}

bool isRadioStationLiked(String radioStationId) {
  return userLikedRadioStations.value.contains(radioStationId);
}

Future<void> addRadioStationToLiked(String radioStationId) async {
  if (!userLikedRadioStations.value.contains(radioStationId)) {
    final updatedList = List<String>.from(userLikedRadioStations.value)
      ..add(radioStationId);
    userLikedRadioStations.value = updatedList;
    await addOrUpdateData<List<String>>(
      'user',
      'likedRadioStations',
      updatedList,
    );
  }
}

Future<void> removeRadioStationFromLiked(String radioStationId) async {
  if (userLikedRadioStations.value.contains(radioStationId)) {
    final updatedList = List<String>.from(userLikedRadioStations.value)
      ..remove(radioStationId);
    userLikedRadioStations.value = updatedList;
    unawaited(
      addOrUpdateData<List<String>>('user', 'likedRadioStations', updatedList),
    );
  }
}

bool isSongAlreadyOffline(songIdToCheck) {
  final songId = songIdToCheck?.toString();
  return songId != null && _cachedOfflineSongIds().contains(songId);
}

bool isPlaylistFullyOffline(List songs) {
  if (songs.isEmpty) return false;
  return songs.every((s) => _cachedOfflineSongIds().contains(songYtid(s)));
}

Map<String, dynamic> getOfflineSongByYtid(String ytid) {
  try {
    final song = userOfflineSongs.value.firstWhere(
      (s) => s['ytid'] == ytid,
      orElse: () => <String, dynamic>{},
    );
    return Map<String, dynamic>.from(song);
  } catch (_) {
    return <String, dynamic>{};
  }
}

Future<List<String>> getSearchSuggestions(String query) async {
  // Custom implementation:

  // const baseUrl = 'https://suggestqueries.google.com/complete/search';
  // final parameters = {
  //   'client': 'firefox',
  //   'ds': 'yt',
  //   'q': query,
  // };

  // final uri = Uri.parse(baseUrl).replace(queryParameters: parameters);

  // try {
  //   final response = await http.get(
  //     uri,
  //     headers: {
  //       'User-Agent':
  //           'Mozilla/5.0 (Windows NT 10.0; rv:96.0) Gecko/20100101 Firefox/96.0',
  //     },
  //   );

  //   if (response.statusCode == 200) {
  //     final suggestions = jsonDecode(response.body)[1] as List<dynamic>;
  //     final suggestionStrings = suggestions.cast<String>().toList();
  //     return suggestionStrings;
  //   }
  // } catch (e, stackTrace) {
  //   logger.log('Error in getSearchSuggestions:$e\n$stackTrace');
  // }

  // Built-in implementation:

  final suggestions = await ytClient.search.getQuerySuggestions(query);

  return suggestions;
}

/// Every SponsorBlock segment of [id], in all categories, as
/// `{start, end, category}` maps.
Future<List<Map<String, dynamic>>> _fetchSkipSegments(String id) async {
  final res = await ProxyManager().getProxiedResponse(buildSkipSegmentsUri(id));
  // 404 is how the API answers "this video has no segments", so it is a real
  // empty result and safe to remember. Any other non-200 is a failure, and
  // throwing keeps it from being stored as a confirmed "no segments".
  if (res.statusCode == 404 || res.body == 'Not Found') return [];
  if (res.statusCode != 200) {
    throw HttpException('SponsorBlock responded ${res.statusCode} for $id');
  }

  return parseSkipSegments(res.body);
}

/// The ranges of [id] to skip, in the categories the user chose.
Future<List<Map<String, int>>> getSkipSegments(String id) async {
  try {
    return segmentsToSkip(
      await _fetchSkipSegments(id),
      sponsorBlockCategoriesSetting.value,
    );
  } catch (e, stackTrace) {
    logger.log('Error in getSkipSegments', error: e, stackTrace: stackTrace);
    return [];
  }
}

/// Whether SponsorBlock should cut [ytid]: it is turned on, and the song was
/// not excluded from it.
bool shouldApplySponsorBlock(String? ytid) =>
    sponsorBlockSupport.value &&
    !(ytid != null && sponsorBlockExcludedSongs.value.contains(ytid));

/// Excludes [ytid] from SponsorBlock, or includes it again.
Future<void> setSponsorBlockExcluded(String ytid, bool excluded) async {
  final updated = {...sponsorBlockExcludedSongs.value};
  if (excluded) {
    updated.add(ytid);
  } else {
    updated.remove(ytid);
  }
  sponsorBlockExcludedSongs.value = updated;
  await addOrUpdateData<List>(
    'settings',
    'sponsorBlockExcludedSongs',
    updated.toList(),
  );
}

bool _looksLikeSingleSong(Video video) {
  if (video.isLive) return false;
  final duration = video.duration;
  // Unknown length: keep it, rather than drop every candidate.
  if (duration == null) return true;
  return duration >= _autoPickMinDuration && duration <= _autoPickMaxDuration;
}

/// The first song related to [songYtId] whose ytid is not in [excludedYtIds].
Future<Map<String, dynamic>?> getSimilarSong(
  String songYtId, {
  Set<String> excludedYtIds = const {},
}) async {
  try {
    final song = await ytClient.videos.get(songYtId);
    final relatedSongs = await ytClient.videos.getRelatedVideos(song) ?? [];

    for (final video in relatedSongs) {
      if (!_looksLikeSingleSong(video)) continue;
      final candidate = returnSongLayout(0, video);
      if (!excludedYtIds.contains(candidate['ytid']?.toString())) {
        return candidate;
      }
    }
  } catch (e, stackTrace) {
    logger.log(
      'Error while fetching next similar song:',
      error: e,
      stackTrace: stackTrace,
    );
  }
  return null;
}

typedef _SelectedAudioStream = ({
  AudioOnlyStreamInfo stream,
  Map<String, String> headers,
});

/// Keeps stream metadata for callers that also need the bitrate or codec.
final Map<String, ({_SelectedAudioStream selected, DateTime resolvedAt})>
_selectedAudioStreams = {};

const _maxSelectedAudioStreams = 50;

String _selectedAudioStreamKey(String songId, String quality) =>
    '${songId}_$quality';

/// The stream resolved earlier for a song at [quality], if still fresh.
_SelectedAudioStream? _getSelectedAudioStream(String songId, String quality) {
  final key = _selectedAudioStreamKey(songId, quality);
  final entry = _selectedAudioStreams[key];
  if (entry == null) return null;

  if (DateTime.now().difference(entry.resolvedAt) > _cacheValidationDuration) {
    _selectedAudioStreams.remove(key);
    return null;
  }

  return entry.selected;
}

void _cacheSelectedAudioStream(
  String songId,
  String quality,
  _SelectedAudioStream selected,
) {
  if (_selectedAudioStreams.length >= _maxSelectedAudioStreams) {
    _selectedAudioStreams.remove(_selectedAudioStreams.keys.first);
  }

  _selectedAudioStreams[_selectedAudioStreamKey(songId, quality)] = (
    selected: selected,
    resolvedAt: DateTime.now(),
  );
}

/// Resolutions under way by song and quality, forgotten when they settle.
final Map<String, Future<ResolvedSongStream?>> _streamUrlsInFlight = {};

/// Bumped on invalidation so a stale resolution cannot refill the caches.
final Map<String, int> _streamGenerations = {};

int _streamGeneration(String songId) => _streamGenerations[songId] ?? 0;

/// Drops both cached forms of a song's stream, so the next request resolves
/// it again. Used when a cached URL turns out to be dead.
Future<void> invalidateSongStreamCache(String songId) async {
  // Detach any resolution under way: the retry must start a new one.
  _streamGenerations[songId] = _streamGeneration(songId) + 1;
  _streamUrlsInFlight.removeWhere((key, _) => key.startsWith('$songId|'));
  final quality = audioQualitySetting.value;
  await _withStreamCacheLock(songId, () async {
    _selectedAudioStreams.remove(_selectedAudioStreamKey(songId, quality));
    final cacheKey = 'song_${songId}_${quality}_url';
    await deleteData('cache', cacheKey);
    await deleteData('cache', '${cacheKey}_date');
  });
}

/// Fetches the best available audio stream for a song at [quality].
Future<AudioOnlyStreamInfo?> fetchBestAudioStream(
  String? songId, {
  String? quality,
}) async => (await _fetchBestAudioStream(songId, quality: quality))?.stream;

Future<_SelectedAudioStream?> _fetchBestAudioStream(
  String? songId, {
  String? quality,
}) async {
  try {
    if (songId == null || songId.isEmpty || isLocalSongId(songId)) {
      return null;
    }

    final pickedQuality = quality ?? audioQualitySetting.value;
    final cachedStream = _getSelectedAudioStream(songId, pickedQuality);
    if (cachedStream != null) return cachedStream;

    final generation = _streamGeneration(songId);
    final manifest = await manifestOf(songId);
    final audioStream = manifest?.manifest.audioOnly;
    if (audioStream == null || audioStream.isEmpty) {
      logger.log('fetchBestAudioStream: no audio streams for $songId');
      return null;
    }

    final selectedStream = selectAudioOnlyStreamForQuality(
      audioStream,
      quality: pickedQuality,
    );
    if (selectedStream == null) {
      logger.log(
        'fetchBestAudioStream: no compatible audio streams for $songId',
      );
      return null;
    }

    // Invalidated mid-flight: the caller gets it, the cache does not.
    final selected = (stream: selectedStream, headers: manifest!.headers);
    if (generation == _streamGeneration(songId)) {
      _cacheSelectedAudioStream(songId, pickedQuality, selected);
    }
    return selected;
  } on TimeoutException catch (_) {
    logger.log('fetchBestAudioStream request timed out for $songId');
    return null;
  } catch (e, stackTrace) {
    logger.log(
      'Error while fetching best audio stream',
      error: e,
      stackTrace: stackTrace,
    );
    return null;
  }
}

/// Resolves a playable URL and its client headers, sharing an in-flight lookup.
Future<ResolvedSongStream?> fetchSongStream(String songId, bool isLive) {
  if (isLocalSongId(songId)) return Future<ResolvedSongStream?>.value();
  if (songId.isEmpty) {
    logger.log('fetchSongStreamUrl: songId is empty');
    return Future<ResolvedSongStream?>.value();
  }

  final quality = audioQualitySetting.value;
  final key = isLive ? '$songId|live' : '$songId|$quality';
  final inFlight = _streamUrlsInFlight[key];
  if (inFlight != null) return inFlight;

  final resolution = _resolveSongStreamUrl(songId, isLive, quality);
  _streamUrlsInFlight[key] = resolution;
  // Forgotten on settle unless invalidation already replaced it.
  void forget() {
    if (identical(_streamUrlsInFlight[key], resolution)) {
      _streamUrlsInFlight.remove(key);
    }
  }

  unawaited(resolution.then((_) => forget(), onError: (_) => forget()));
  return resolution;
}

Future<ResolvedSongStream?> _resolveSongStreamUrl(
  String songId,
  bool isLive,
  String quality,
) async {
  try {
    if (isLive) {
      final streamInfo = await ytClient.videos.streamsClient
          .getHttpLiveStreamUrl(VideoId(songId));
      return (url: streamInfo, headers: null);
    }

    const cacheDuration = Duration(hours: 3);
    final cacheKey = 'song_${songId}_${quality}_url';
    final generation = _streamGeneration(songId);

    // Try to get from cache
    final cached = await _getCachedSongStream(
      songId,
      cacheKey,
      quality,
      generation,
      cacheDuration,
    );
    if (cached != null) {
      return cached;
    }
    if (generation != _streamGeneration(songId)) return null;

    // Get fresh URL, reusing the stream already resolved for this song.
    final selected = await _fetchBestAudioStream(songId, quality: quality);
    if (selected == null) {
      logger.log('fetchSongStreamUrl: no audio streams for $songId');
      return null;
    }
    if (generation != _streamGeneration(songId)) return null;

    final url = selected.stream.url.toString();
    final headers = Map<String, String>.of(selected.headers);

    await _withStreamCacheLock(songId, () async {
      if (generation == _streamGeneration(songId)) {
        try {
          await addOrUpdateData<Map>('cache', cacheKey, {
            'url': url,
            'headers': headers,
          });
        } catch (e, stackTrace) {
          logger.log(
            'Failed to cache stream for $songId',
            error: e,
            stackTrace: stackTrace,
          );
        }
      }
    });

    if (generation != _streamGeneration(songId)) return null;
    return (url: url, headers: headers);
  } on TimeoutException catch (_) {
    logger.log('fetchSongStreamUrl request timed out for $songId');
    return null;
  } catch (e, stackTrace) {
    logger.log(
      'Error in fetchSongStreamUrl for $songId:',
      error: e,
      stackTrace: stackTrace,
    );
    return null;
  }
}

Future<Map<String, dynamic>> getSongDetails(
  int songIndex,
  String songId,
) async {
  if (isLocalSongId(songId)) return {};
  try {
    final song = await ytClient.videos.get(songId);
    return returnSongLayout(songIndex, song);
  } catch (e, stackTrace) {
    logger.log(
      'Error while getting song details',
      error: e,
      stackTrace: stackTrace,
    );
    rethrow;
  }
}

String? _currentLyricsKey;
String? _lyricsMissKey;
DateTime _lyricsMissAt = DateTime.fromMillisecondsSinceEpoch(0);

Lyrics? _lastLyricsResult;

/// Plain-text version of [result] as shown for unsynced lyrics.
String formatPlainLyrics(Lyrics result) {
  final text = result.text
      .replaceAll('\r\n', '\n')
      .replaceAll(RegExp(r'\n{3,}'), '\n\n')
      .trim();
  return '$text\n\n© ${result.source}';
}

/// Fetches lyrics for a song, keeping timestamps when the provider has them.
Future<Lyrics?> getSongLyricsResult(
  String? artist,
  String title, {
  Duration? duration,
  String? album,
}) async {
  if (artist == null) return null;
  final key = '$artist - $title';
  if (lastFetchedLyrics == key) return _lastLyricsResult;
  if (_lyricsMissKey == key &&
      DateTime.now().difference(_lyricsMissAt) < const Duration(minutes: 5)) {
    return null;
  }

  lyrics.value = null;
  _currentLyricsKey = key;
  final result = await LyricsManager().fetchLyricsResult(
    TrackInfo(title: title, artist: artist, album: album, duration: duration),
  );

  // The user already moved on to another song: this answer is not for them.
  if (_currentLyricsKey != key) return null;

  if (result == null) {
    _lyricsMissKey = key;
    _lyricsMissAt = DateTime.now();
    return null;
  }

  _lastLyricsResult = result;
  lyrics.value = formatPlainLyrics(result);
  lastFetchedLyrics = key;
  return result;
}

Future<bool> makeSongOffline(dynamic song) async {
  try {
    final String? ytid = song['ytid'];

    if (ytid == null || ytid.isEmpty || isLocalSongId(ytid)) {
      logger.log('makeSongOffline: song["ytid"] is null or empty');
      return false;
    }

    if (isSongAlreadyOffline(ytid)) {
      final existingPath = FilePaths.getAudioPath(ytid);
      if (await File(existingPath).exists()) {
        unawaited(cacheSponsorBlockSegments(ytid));
        return true;
      }
    }

    final offlineSong = Map<String, dynamic>.from(song as Map);

    final audioPath = FilePaths.getAudioPath(ytid);
    final audioFile = File(audioPath);
    final artworkPath = FilePaths.getArtworkPath(ytid);

    await audioFile.parent.create(recursive: true);

    int? audioBitrateKbps;
    String? audioCodec;
    IOSink? fileStream;
    try {
      final audioManifest = await fetchBestAudioStream(ytid);
      if (audioManifest == null) {
        logger.log('makeSongOffline: audioManifest is null for $ytid');
        return false;
      }
      audioBitrateKbps = audioManifest.bitrate.kiloBitsPerSecond.round();
      audioCodec = audioManifest.audioCodec;

      final stream = ytClient.videos.streamsClient.get(audioManifest);
      fileStream = audioFile.openWrite();
      await stream.pipe(fileStream);
      await fileStream.flush();
      await fileStream.close();
      fileStream = null;
    } catch (e, stackTrace) {
      logger.log(
        'Error downloading audio file',
        error: e,
        stackTrace: stackTrace,
      );
      try {
        await fileStream?.close();
      } catch (_) {}
      if (await audioFile.exists()) {
        await audioFile.delete();
      }
      return false;
    }

    try {
      if (offlineSong['highResImage'] != null &&
          offlineSong['highResImage'].toString().isNotEmpty) {
        final _artworkFile = await _downloadAndSaveArtworkFile(
          offlineSong['highResImage'],
          artworkPath,
        );

        if (_artworkFile != null && await _artworkFile.exists()) {
          offlineSong['artworkPath'] = artworkPath;
        } else {
          logger.log(
            'Artwork download failed or file does not exist for $ytid',
          );
          offlineSong['artworkPath'] = null;
        }
      }
    } catch (e, stackTrace) {
      logger.log('Error downloading artwork', error: e, stackTrace: stackTrace);
      offlineSong['artworkPath'] = null;
    }

    offlineSong['audioPath'] = audioFile.path;
    offlineSong['audioBitrateKbps'] = audioBitrateKbps;
    offlineSong['audioCodec'] = audioCodec;
    offlineSong['dateAdded'] = DateTime.now().millisecondsSinceEpoch;

    try {
      final existingIndex = userOfflineSongs.value.indexWhere(
        (s) => s['ytid'] == ytid,
      );

      final updatedOfflineSongs = List.from(userOfflineSongs.value);
      if (existingIndex != -1) {
        updatedOfflineSongs[existingIndex] = offlineSong;
      } else {
        updatedOfflineSongs.add(offlineSong);
      }
      userOfflineSongs.value = updatedOfflineSongs;

      unawaited(
        addOrUpdateData<List>(
          'userNoBackup',
          'offlineSongs',
          userOfflineSongs.value,
        ),
      );

      unawaited(cacheSponsorBlockSegments(ytid));
    } catch (e, st) {
      logger.log(
        'Error updating global offline songs list',
        error: e,
        stackTrace: st,
      );
    }

    return true;
  } catch (e, stackTrace) {
    logger.log('Error making song offline', error: e, stackTrace: stackTrace);
    return false;
  }
}

Future<void> _deleteFileIfExists(File file, String errorDescription) async {
  try {
    if (await file.exists()) {
      await file.delete(recursive: true);
    }
  } catch (e, stackTrace) {
    logger.log(
      'Error deleting $errorDescription',
      error: e,
      stackTrace: stackTrace,
    );
  }
}

Future<bool> removeSongFromOffline(dynamic songId) async {
  try {
    final audioPath = FilePaths.getAudioPath(songId);
    final artworkPath = FilePaths.getArtworkPath(songId);

    await Future.wait([
      _deleteFileIfExists(File(audioPath), 'audio file'),
      _deleteFileIfExists(File(artworkPath), 'artwork file'),
    ]);

    try {
      userOfflineSongs.value = List.from(userOfflineSongs.value)
        ..removeWhere((song) => song['ytid'] == songId);
      unawaited(
        addOrUpdateData<List>(
          'userNoBackup',
          'offlineSongs',
          userOfflineSongs.value,
        ),
      );
    } catch (e, st) {
      logger.log(
        'Error updating offline songs registry after removal',
        error: e,
        stackTrace: st,
      );
    }

    return true;
  } catch (e, stackTrace) {
    logger.log(
      'Error removing song from offline storage',
      error: e,
      stackTrace: stackTrace,
    );
    return false;
  }
}

const _sponsorCallSpacing = Duration(seconds: 1);
Future<void> _sponsorSerialChain = Future.value();

/// Runs SponsorBlock lookups one at a time, spaced out, so that a playlist
/// download finishing several songs at once does not fire them all together.
Future<T> _sponsorSerialCall<T>(Future<T> Function() action) {
  final result = _sponsorSerialChain.then((_) => action());
  _sponsorSerialChain = result
      .then((_) {}, onError: (_) {})
      .then((_) => Future<void>.delayed(_sponsorCallSpacing));
  return result;
}

/// Stores the SponsorBlock segments of a downloaded song next to the download
/// itself, so they last exactly as long as it does: they are not backed up,
/// they never expire, and removing the song removes them.
///
/// Looked up once per song: a stored result — including a confirmed empty one —
/// is never fetched again.
Future<void> cacheSponsorBlockSegments(String ytid) async {
  try {
    // Off means off: a download does not ask SponsorBlock anything while
    // it is off. Turning it on later looks the song up on its next play,
    // like a song downloaded before segments were stored.
    if (!sponsorBlockSupport.value ||
        offlineMode.value ||
        isLocalSongId(ytid)) {
      return;
    }
    if (hasCategorizedSegments(getOfflineSongByYtid(ytid)['sponsorSegments'])) {
      return;
    }

    // Two attempts, spaced out by the queue above; a failure stores nothing so
    // it is not mistaken for a confirmed "no segments", and is looked up again
    // the next time the song plays.
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final segments = await _sponsorSerialCall(() async {
          // Turned off (or offline) while this waited its turn: no fetch.
          if (!sponsorBlockSupport.value || offlineMode.value) return null;
          final song = getOfflineSongByYtid(ytid);
          if (song.isEmpty || hasCategorizedSegments(song['sponsorSegments'])) {
            return null;
          }
          return _fetchSkipSegments(ytid);
        });
        if (segments == null ||
            !sponsorBlockSupport.value ||
            offlineMode.value) {
          return;
        }
        await _storeSponsorBlockSegments(ytid, segments);
        return;
      } catch (_) {
        continue;
      }
    }
  } catch (e, stackTrace) {
    logger.log(
      'Error caching sponsor block for $ytid',
      error: e,
      stackTrace: stackTrace,
    );
  }
}

Future<void> _storeSponsorBlockSegments(
  String ytid,
  List<Map<String, dynamic>> segments,
) async {
  final index = userOfflineSongs.value.indexWhere((s) => s['ytid'] == ytid);
  // The song was removed while the lookup was in flight.
  if (index == -1) return;

  final updatedOfflineSongs = List.from(userOfflineSongs.value);
  updatedOfflineSongs[index] = {
    ...Map<String, dynamic>.from(updatedOfflineSongs[index] as Map),
    'sponsorSegments': segments,
  };
  userOfflineSongs.value = updatedOfflineSongs;
  await addOrUpdateData<List>(
    'userNoBackup',
    'offlineSongs',
    userOfflineSongs.value,
  );
}

/// The ranges to skip in a downloaded song, in the categories the user chose,
/// or null when none are stored yet, or only in the format from before
/// categories could be chosen. An empty list means the song was looked up and
/// has nothing to skip.
List<Map<String, int>>? getCachedSponsorBlockSegments(String ytid) {
  final stored = getOfflineSongByYtid(ytid)['sponsorSegments'];
  if (!hasCategorizedSegments(stored)) return null;
  return segmentsToSkip(stored as List, sponsorBlockCategoriesSetting.value);
}

Future<File?> _downloadAndSaveArtworkFile(String url, String filePath) async {
  try {
    final response = await ProxyManager().getProxiedResponse(Uri.parse(url));

    if (response.statusCode == 200) {
      final file = File(filePath);
      await file.parent.create(recursive: true);
      await file.writeAsBytes(response.bodyBytes);

      // Validate that the file was actually written
      if (await file.exists() && await file.length() > 0) {
        return file;
      } else {
        logger.log('Artwork file was not written properly: $filePath');
        return null;
      }
    } else {
      logger.log(
        'Failed to download file. Status code: ${response.statusCode}',
      );
    }
  } catch (e, stackTrace) {
    logger.log(
      'Error downloading and saving file',
      error: e,
      stackTrace: stackTrace,
    );
  }

  return null;
}

const recentlyPlayedSongsLimit = 100;

/// Updates the recently played list and listening count for [songId].
///
/// When [songFallback] is provided, its metadata is used to seed the history
/// entry if the song has never been played before. This avoids a network
/// request when registering offline songs whose metadata is already available
/// locally (e.g. from [userOfflineSongs]).
Future<void> updateRecentlyPlayed(dynamic songId, {Map? songFallback}) async {
  if (isLocalSongId(songId)) return;
  try {
    final now = DateTime.now();

    if (userRecentlyPlayed.value.isNotEmpty &&
        userRecentlyPlayed.value[0]['ytid'] == songId) {
      final updatedList = List.from(userRecentlyPlayed.value);
      final existing = Map.from(updatedList[0] as Map);
      existing['listeningCount'] = (existing['listeningCount'] ?? 0) + 1;
      existing['lastPlayed'] = now;
      updatedList[0] = existing;
      userRecentlyPlayed.value = updatedList;
      unawaited(
        addOrUpdateData<List>(
          'user',
          'recentlyPlayedSongs',
          userRecentlyPlayed.value,
        ),
      );
      return;
    }

    final existingIndex = userRecentlyPlayed.value.indexWhere(
      (song) => song['ytid'] == songId,
    );

    final updatedList = List.from(userRecentlyPlayed.value);

    if (existingIndex == -1 && updatedList.length >= recentlyPlayedSongsLimit) {
      updatedList.removeLast();
    }

    if (existingIndex != -1) {
      final song = Map.from(updatedList.removeAt(existingIndex) as Map);
      song['listeningCount'] = (song['listeningCount'] ?? 0) + 1;
      song['lastPlayed'] = now;
      updatedList.insert(0, song);
    } else {
      final dynamic fetchedSongDetails = songFallback != null
          ? Map<String, dynamic>.from(songFallback)
          : await getSongDetails(0, songId);

      if (fetchedSongDetails is! Map) {
        logger.log('Failed to update recently played: invalid song details');
        return;
      }

      final newSongDetails = Map<String, dynamic>.from(fetchedSongDetails);
      newSongDetails['ytid'] ??= songId;
      newSongDetails['listeningCount'] = 1;
      newSongDetails['lastPlayed'] = now;
      updatedList.insert(0, newSongDetails);
    }

    userRecentlyPlayed.value = updatedList;
    unawaited(
      addOrUpdateData<List>(
        'user',
        'recentlyPlayedSongs',
        userRecentlyPlayed.value,
      ),
    );
  } catch (e, stackTrace) {
    logger.log(
      'Error updating recently played',
      error: e,
      stackTrace: stackTrace,
    );
  }
}

Future<void> removeFromRecentlyPlayed(dynamic songId) async {
  if (userRecentlyPlayed.value.any((song) => song['ytid'] == songId)) {
    userRecentlyPlayed.value = List.from(userRecentlyPlayed.value)
      ..removeWhere((song) => song['ytid'] == songId);
    unawaited(
      addOrUpdateData<List>(
        'user',
        'recentlyPlayedSongs',
        userRecentlyPlayed.value,
      ),
    );
  }
}
