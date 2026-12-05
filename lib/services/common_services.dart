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

import 'package:flutter/widgets.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:http/http.dart' as http;
import 'package:musify/constants/clients.dart';
import 'package:musify/main.dart' show logger;
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/io_service.dart';
import 'package:musify/services/lyrics_manager.dart';
import 'package:musify/services/offline_download_limiter.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/services/proxy_manager.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/utilities/app_utils.dart';
import 'package:musify/utilities/formatter.dart';
import 'package:musify/utilities/map_utils.dart';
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
  Hive.box('user').get('offlineSongs', defaultValue: []),
);

Set<String> _createSongIdCache(ValueNotifier<List> source) {
  final cache = _songIds(source.value);

  source.addListener(() {
    cache
      ..clear()
      ..addAll(_songIds(source.value));
  });

  return cache;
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
  userOfflineSongs.value = List.from(
    userBox.get('offlineSongs', defaultValue: []),
  );
}

// Timeouts and durations used across manifest fetching and cache validation.
const Duration _manifestTimeout = Duration(seconds: 30);
const Duration _cacheValidationDuration = Duration(hours: 1);

/// Fetches a stream manifest for a song, honoring proxy settings.
Future<StreamManifest?> _fetchStreamManifest(String songId) async {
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

/// Returns a cached song URL if present and still valid.
Future<String?> _getCachedSongUrl(
  String songId,
  String cacheKey,
  Duration cacheDuration,
) async {
  final cachedUrl = await getData(
    'cache',
    cacheKey,
    cachingDuration: cacheDuration,
  );

  if (cachedUrl is! String || cachedUrl.isEmpty) {
    return null;
  }

  final cacheBox = await Hive.openBox('cache');
  final cacheDate = cacheBox.get('${cacheKey}_date') as DateTime?;
  final now = DateTime.now();
  final isOld =
      cacheDate != null && now.difference(cacheDate) > _cacheValidationDuration;

  if (!isOld) {
    return cachedUrl;
  }

  if (await _validateCachedUrl(songId, cachedUrl)) {
    return cachedUrl;
  }

  await deleteData('cache', cacheKey);
  await deleteData('cache', '${cacheKey}_date');
  return null;
}

/// Checks if a cached URL still responds successfully.
Future<bool> _validateCachedUrl(String songId, String cachedUrl) async {
  try {
    final response = await http.head(
      Uri.parse(cachedUrl),
      headers: streamPlaybackHeaders(songId),
    );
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
  if (normalizedSongId.isEmpty) return;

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
  return songId != null && _cachedLikedSongIds.contains(songId);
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
  return songId != null && _cachedOfflineSongIds.contains(songId);
}

bool isPlaylistFullyOffline(List songs) {
  if (songs.isEmpty) return false;
  return songs.every((s) => _cachedOfflineSongIds.contains(songYtid(s)));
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

List<Map<String, int>> _mergeSkipSegments(List<Map<String, int>> segments) {
  final sorted = [...segments]
    ..sort((a, b) => a['start']!.compareTo(b['start']!));
  final merged = <Map<String, int>>[];
  for (final segment in sorted) {
    if (segment['end']! <= segment['start']!) continue;
    if (merged.isNotEmpty && segment['start']! <= merged.last['end']!) {
      merged.last['end'] = max(merged.last['end']!, segment['end']!);
    } else {
      merged.add({...segment});
    }
  }
  return merged;
}

Future<List<Map<String, int>>> _fetchSkipSegments(String id) async {
  final res = await ProxyManager().getProxiedResponse(
    Uri(
      scheme: 'https',
      host: 'sponsor.ajay.app',
      path: '/api/skipSegments',
      queryParameters: {
        'videoID': id,
        'category': [
          'sponsor',
          'selfpromo',
          'interaction',
          'intro',
          'outro',
          'music_offtopic',
        ],
        'actionType': 'skip',
      },
    ),
  );
  // 404 is how the API answers "this video has no segments", so it is a real
  // empty result and safe to remember. Any other non-200 is a failure, and
  // throwing keeps it from being stored as a confirmed "no segments".
  if (res.statusCode == 404 || res.body == 'Not Found') return [];
  if (res.statusCode != 200) {
    throw HttpException('SponsorBlock responded ${res.statusCode} for $id');
  }

  final data = jsonDecode(res.body) as List;
  return _mergeSkipSegments([
    for (final obj in data)
      {
        'start': (obj['segment'].first as num).floor(),
        'end': (obj['segment'].last as num).ceil(),
      },
  ]);
}

Future<List<Map<String, int>>> getSkipSegments(String id) async {
  try {
    return await _fetchSkipSegments(id);
  } catch (e, stackTrace) {
    logger.log('Error in getSkipSegments', error: e, stackTrace: stackTrace);
    return [];
  }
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

/// In-memory cache of the audio stream picked for a song at the current
/// quality setting. The Hive cache only keeps the URL, so without this every
/// caller that needs the stream itself (bitrate, codec) would fetch the
/// manifest again right after playback already resolved it.
final Map<String, ({AudioOnlyStreamInfo stream, DateTime resolvedAt})>
_selectedAudioStreams = {};

const _maxSelectedAudioStreams = 50;

String _selectedAudioStreamKey(String songId) =>
    '${songId}_${audioQualitySetting.value}';

/// Returns the stream resolved earlier for a song, unless it is old enough
/// that its URL may have expired.
AudioOnlyStreamInfo? _getSelectedAudioStream(String songId) {
  final key = _selectedAudioStreamKey(songId);
  final entry = _selectedAudioStreams[key];
  if (entry == null) return null;

  if (DateTime.now().difference(entry.resolvedAt) > _cacheValidationDuration) {
    _selectedAudioStreams.remove(key);
    return null;
  }

  return entry.stream;
}

void _cacheSelectedAudioStream(String songId, AudioOnlyStreamInfo stream) {
  if (_selectedAudioStreams.length >= _maxSelectedAudioStreams) {
    _selectedAudioStreams.remove(_selectedAudioStreams.keys.first);
  }

  _selectedAudioStreams[_selectedAudioStreamKey(songId)] = (
    stream: stream,
    resolvedAt: DateTime.now(),
  );
}

/// Drops both cached forms of a song's stream, so the next request resolves
/// it again. Used when a cached URL turns out to be dead.
Future<void> invalidateSongStreamCache(String songId) async {
  _selectedAudioStreams.remove(_selectedAudioStreamKey(songId));
  final cacheKey = 'song_${songId}_${audioQualitySetting.value}_url';
  await deleteData('cache', cacheKey);
  await deleteData('cache', '${cacheKey}_date');
}

/// Fetches the best available audio stream for a song.
/// With [rethrowErrors], failures are rethrown instead of returning null, so
/// callers can tell a transient error apart from a song with no audio.
Future<AudioOnlyStreamInfo?> fetchBestAudioStream(
  String? songId, {
  bool rethrowErrors = false,
}) async {
  try {
    if (songId == null || songId.isEmpty) {
      logger.log('fetchBestAudioStream: songId is null or empty');
      return null;
    }

    final cachedStream = _getSelectedAudioStream(songId);
    if (cachedStream != null) return cachedStream;

    final manifest = await _fetchStreamManifest(songId);
    final audioStream = manifest?.audioOnly;
    if (audioStream == null || audioStream.isEmpty) {
      logger.log('fetchBestAudioStream: no audio streams for $songId');
      return null;
    }

    final selectedStream = selectAudioOnlyStreamForQuality(audioStream);
    if (selectedStream == null) {
      logger.log(
        'fetchBestAudioStream: no compatible audio streams for $songId',
      );
      return null;
    }

    _cacheSelectedAudioStream(songId, selectedStream);
    return selectedStream;
  } on TimeoutException catch (_) {
    if (rethrowErrors) rethrow;
    logger.log('fetchBestAudioStream request timed out for $songId');
    return null;
  } on RequestLimitExceededException {
    if (rethrowErrors) rethrow;
    logger.log('fetchBestAudioStream rate limited for $songId');
    return null;
  } catch (e, stackTrace) {
    if (rethrowErrors) rethrow;
    logger.log(
      'Error while fetching best audio stream',
      error: e,
      stackTrace: stackTrace,
    );
    return null;
  }
}

/// Resolves a playable stream URL for a song (cached when possible).
Future<String?> fetchSongStreamUrl(String songId, bool isLive) async {
  try {
    if (songId.isEmpty) {
      logger.log('fetchSongStreamUrl: songId is empty');
      return null;
    }
    if (isLive) {
      final streamInfo = await ytClient.videos.streamsClient
          .getHttpLiveStreamUrl(VideoId(songId));
      return streamInfo;
    }

    const _cacheDuration = Duration(hours: 3);
    final cacheKey = 'song_${songId}_${audioQualitySetting.value}_url';

    // Try to get from cache
    final cachedUrl = await _getCachedSongUrl(songId, cacheKey, _cacheDuration);
    if (cachedUrl != null) {
      return cachedUrl;
    }

    // Get fresh URL, reusing the stream already resolved for this song.
    final selectedStream = await fetchBestAudioStream(songId);
    if (selectedStream == null) {
      logger.log('fetchSongStreamUrl: no audio streams for $songId');
      return null;
    }

    final url = selectedStream.url.toString();

    unawaited(addOrUpdateData<String>('cache', cacheKey, url));

    return url;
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

/// Downloads currently running, keyed by ytid, so a song is never fetched twice at once.
final _offlineDownloadsInFlight = <String, Future<bool>>{};

/// Shared by every offline download, so playlists and restores cannot flood YouTube.
final offlineDownloadLimiter = OfflineDownloadLimiter();

const _offlineQueueKey = 'offlineDownloadQueue';
const _offlineMaxSessionAttempts = 3;
const _offlineMaxRateLimitHits = 5;
const _offlineQueueSaveDelay = Duration(milliseconds: 500);

/// Songs still to download. Kept in Hive so they resume after the app closes.
final _offlineQueue = <String, Map<String, dynamic>>{
  for (final song in Hive.box(
    'userNoBackup',
  ).get(_offlineQueueKey, defaultValue: <dynamic>[]) as List)
    if (song is Map && song['ytid'] is String)
      song['ytid'] as String: Map<String, dynamic>.from(song),
};
Timer? _offlineQueueSaveTimer;

enum _OfflineDownloadOutcome {
  done,
  rateLimited,
  retry,
  unavailable,
  cancelled,
}

void _enqueueOfflineDownload(Map<String, dynamic> song) {
  final ytid = song['ytid'] as String;
  if (_offlineQueue.containsKey(ytid)) return;
  _offlineQueue[ytid] = song;
  _scheduleOfflineQueueSave();
}

void _dequeueOfflineDownload(String ytid) {
  if (_offlineQueue.remove(ytid) != null) _scheduleOfflineQueueSave();
}

// Coalesces saves so queuing a large playlist or restore does not rewrite the queue per song.
void _scheduleOfflineQueueSave() {
  _offlineQueueSaveTimer?.cancel();
  _offlineQueueSaveTimer = Timer(_offlineQueueSaveDelay, () {
    unawaited(
      addOrUpdateData<List>(
        'userNoBackup',
        _offlineQueueKey,
        _offlineQueue.values.toList(),
      ),
    );
  });
}

void clearOfflineDownloadQueue() {
  _offlineQueue.clear();
  _scheduleOfflineQueueSave();
}

/// Resumes downloads the user asked for that were still queued when the app
/// last closed. Skipped in offline mode.
Future<void> resumeOfflineDownloads() async {
  if (offlineMode.value) return;
  for (final song in _offlineQueue.values.toList()) {
    unawaited(makeSongOffline(song));
  }
}

/// Offline songs whose audio is missing on this device (e.g. after a restore).
/// Songs flagged as unavailable are left out so they are not retried forever.
Future<List<Map<String, dynamic>>> findMissingOfflineSongs() async {
  final missing = <Map<String, dynamic>>[];
  for (final song in userOfflineSongs.value.whereType<Map>()) {
    final ytid = song['ytid'];
    if (ytid is! String || ytid.isEmpty) continue;
    if (song['downloadUnavailable'] == true) continue;
    if (await File(FilePaths.getAudioPath(ytid)).exists()) continue;
    missing.add(Map<String, dynamic>.from(song));
  }
  return missing;
}

/// Starts downloads the user confirmed, e.g. for songs found by [findMissingOfflineSongs].
void startOfflineDownloads(Iterable<Map<String, dynamic>> songs) {
  for (final song in songs) {
    unawaited(makeSongOffline(song));
  }
}

Future<bool> makeSongOffline(dynamic song) {
  final String? ytid = song['ytid'];

  if (ytid == null || ytid.isEmpty) {
    logger.log('makeSongOffline: song["ytid"] is null or empty');
    return Future.value(false);
  }

  return _offlineDownloadsInFlight.putIfAbsent(
    ytid,
    () =>
        _runOfflineDownload(Map<String, dynamic>.from(song as Map))
            .whenComplete(() => _offlineDownloadsInFlight.remove(ytid)),
  );
}

Future<bool> _runOfflineDownload(Map<String, dynamic> song) async {
  final ytid = song['ytid'] as String;
  try {
    if (isSongAlreadyOffline(ytid) &&
        await File(FilePaths.getAudioPath(ytid)).exists()) {
      _dequeueOfflineDownload(ytid);
      unawaited(cacheSponsorBlockSegments(ytid));
      return true;
    }

    _enqueueOfflineDownload(song);

    var failures = 0;
    var rateLimitHits = 0;
    while (true) {
      if (!_offlineQueue.containsKey(ytid)) return false;

      final outcome = await offlineDownloadLimiter.run(
        () => _downloadOfflineAudio(song),
      );
      switch (outcome) {
        case _OfflineDownloadOutcome.done:
          offlineDownloadLimiter.reportSuccess();
          _dequeueOfflineDownload(ytid);
          unawaited(cacheSponsorBlockSegments(ytid));
          return true;
        case _OfflineDownloadOutcome.unavailable:
          _flagOfflineSongUnavailable(ytid);
          _dequeueOfflineDownload(ytid);
          return false;
        case _OfflineDownloadOutcome.cancelled:
          _dequeueOfflineDownload(ytid);
          return false;
        case _OfflineDownloadOutcome.rateLimited:
          // Rate limits pause the limiter; they do not use up the retry budget.
          offlineDownloadLimiter.reportRateLimited();
          rateLimitHits++;
          if (rateLimitHits >= _offlineMaxRateLimitHits) return false;
          break;
        case _OfflineDownloadOutcome.retry:
          failures++;
          // Past this, the song stays queued and resumes on the next launch.
          if (failures >= _offlineMaxSessionAttempts) return false;
          await Future<void>.delayed(Duration(seconds: 5 * failures));
          break;
      }
    }
  } catch (e, stackTrace) {
    logger.log('Error making song offline', error: e, stackTrace: stackTrace);
    return false;
  }
}

/// Downloads into `<audio>.part` and resumes from its length, so a
/// dropped connection, rate limit, or app restart does not restart from zero.
Future<_OfflineDownloadOutcome> _downloadOfflineAudio(
  Map<String, dynamic> song,
) async {
  final ytid = song['ytid'] as String;
  final audioFile = File(FilePaths.getAudioPath(ytid));
  final partFile = File('${audioFile.path}.part');

  try {
    await audioFile.parent.create(recursive: true);

    final audioManifest = await fetchBestAudioStream(ytid, rethrowErrors: true);
    if (audioManifest == null) {
      logger.log('makeSongOffline: audioManifest is null for $ytid');
      await _deleteFileIfExists(partFile, 'partial audio file');
      return _OfflineDownloadOutcome.unavailable;
    }

    final totalBytes = audioManifest.size.totalBytes;
    var downloadedBytes = await partFile.exists() ? await partFile.length() : 0;
    if (downloadedBytes > totalBytes) {
      await _deleteFileIfExists(partFile, 'partial audio file');
      downloadedBytes = 0;
    }

    if (downloadedBytes < totalBytes) {
      final sink = partFile.openWrite(
        mode: downloadedBytes > 0 ? FileMode.append : FileMode.write,
      );
      try {
        final stream = ytClient.videos.streamsClient.get(
          audioManifest,
          start: downloadedBytes,
        );
        await for (final chunk in stream) {
          // Removed while downloading: stop without touching the list.
          if (!_offlineQueue.containsKey(ytid)) break;
          sink.add(chunk);
        }
      } finally {
        await sink.close();
      }
    }

    if (!_offlineQueue.containsKey(ytid)) {
      await _deleteFileIfExists(partFile, 'partial audio file');
      return _OfflineDownloadOutcome.cancelled;
    }
    // Keep the partial file so the next attempt resumes instead of starting over.
    if (await partFile.length() != totalBytes) {
      logger.log('Incomplete download for $ytid, will resume');
      return _OfflineDownloadOutcome.retry;
    }

    await _deleteFileIfExists(audioFile, 'audio file');
    await partFile.rename(audioFile.path);

    final offlineSong = Map<String, dynamic>.from(song)
      ..remove('downloadUnavailable');
    final artworkPath = FilePaths.getArtworkPath(ytid);

    try {
      if (offlineSong['highResImage'] != null &&
          offlineSong['highResImage'].toString().isNotEmpty) {
        final artworkFile = await _downloadAndSaveArtworkFile(
          offlineSong['highResImage'],
          artworkPath,
        );

        if (artworkFile != null && await artworkFile.exists()) {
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
    offlineSong['audioBitrateKbps'] = audioManifest.bitrate.kiloBitsPerSecond
        .round();
    offlineSong['audioCodec'] = audioManifest.audioCodec;
    offlineSong['dateAdded'] = DateTime.now().millisecondsSinceEpoch;

    _upsertOfflineSong(offlineSong);
    return _OfflineDownloadOutcome.done;
  } on RequestLimitExceededException catch (e) {
    logger.log('Rate limited while downloading $ytid: $e');
    return _OfflineDownloadOutcome.rateLimited;
  } catch (e, stackTrace) {
    logger.log(
      'Error downloading audio file',
      error: e,
      stackTrace: stackTrace,
    );
    return _OfflineDownloadOutcome.retry;
  }
}

void _upsertOfflineSong(Map<String, dynamic> offlineSong) {
  final ytid = offlineSong['ytid'];
  final updatedOfflineSongs = List.from(userOfflineSongs.value);
  final existingIndex = updatedOfflineSongs.indexWhere(
    (s) => s['ytid'] == ytid,
  );
  if (existingIndex != -1) {
    updatedOfflineSongs[existingIndex] = offlineSong;
  } else {
    updatedOfflineSongs.add(offlineSong);
  }
  userOfflineSongs.value = updatedOfflineSongs;
  unawaited(
    addOrUpdateData<List>('user', 'offlineSongs', userOfflineSongs.value),
  );
}

/// Flags a song that YouTube no longer offers, so automatic queueing skips it.
/// Songs not in the offline list are left alone.
void _flagOfflineSongUnavailable(String ytid) {
  final updatedOfflineSongs = List.from(userOfflineSongs.value);
  final existingIndex = updatedOfflineSongs.indexWhere(
    (s) => s['ytid'] == ytid,
  );
  if (existingIndex == -1) return;
  final song = Map<String, dynamic>.from(
    updatedOfflineSongs[existingIndex] as Map,
  )..['downloadUnavailable'] = true;
  updatedOfflineSongs[existingIndex] = song;
  userOfflineSongs.value = updatedOfflineSongs;
  unawaited(
    addOrUpdateData<List>('user', 'offlineSongs', userOfflineSongs.value),
  );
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

    _dequeueOfflineDownload(songId);

    await Future.wait([
      _deleteFileIfExists(File(audioPath), 'audio file'),
      _deleteFileIfExists(File('$audioPath.part'), 'partial audio file'),
      _deleteFileIfExists(File(artworkPath), 'artwork file'),
    ]);

    try {
      userOfflineSongs.value = List.from(userOfflineSongs.value)
        ..removeWhere((song) => song['ytid'] == songId);
      unawaited(
        addOrUpdateData<List>('user', 'offlineSongs', userOfflineSongs.value),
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

/// Stores the SponsorBlock segments of a downloaded song in its entry in the
/// offline songs list, so removing the song removes them too. They never expire.
///
/// Looked up once per song: a stored result — including a confirmed empty one —
/// is never fetched again.
Future<void> cacheSponsorBlockSegments(String ytid) async {
  try {
    if (getOfflineSongByYtid(ytid)['sponsorSegments'] != null) return;

    // Two attempts, spaced out by the queue above; a failure stores nothing so
    // it is not mistaken for a confirmed "no segments", and is looked up again
    // the next time the song plays.
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final segments = await _sponsorSerialCall(
          () => _fetchSkipSegments(ytid),
        );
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
  List<Map<String, int>> segments,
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
  await addOrUpdateData<List>('user', 'offlineSongs', userOfflineSongs.value);
}

/// The stored segments of a downloaded song, or null when it has none stored
/// yet. An empty list means the song was looked up and has no segments.
List<Map<String, int>>? getCachedSponsorBlockSegments(String ytid) {
  final stored = getOfflineSongByYtid(ytid)['sponsorSegments'];
  if (stored is! List) return null;
  return [for (final segment in stored) Map<String, int>.from(segment as Map)];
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
