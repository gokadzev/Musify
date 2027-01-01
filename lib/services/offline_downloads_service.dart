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
import 'package:musify/services/common_services.dart'
    show createSongIdCache, fetchBestAudioStream;
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/io_service.dart';
import 'package:musify/services/local_files_service.dart';
import 'package:musify/services/proxy_manager.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/services/sponsor_block.dart';
import 'package:musify/utilities/sponsor_block_utils.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

ValueNotifier<List> userOfflineSongs = ValueNotifier<List>(
  Hive.box('userNoBackup').get('offlineSongs', defaultValue: []),
);

final _cachedOfflineSongIds = createSongIdCache(
  userOfflineSongs,
  requireStringId: true,
);

bool isSongAlreadyOffline(songIdToCheck) {
  return songIdToCheck is String &&
      _cachedOfflineSongIds().contains(songIdToCheck);
}

bool isPlaylistFullyOffline(List songs) {
  if (songs.isEmpty) return false;
  final offlineSongIds = _cachedOfflineSongIds();
  return songs.every((song) {
    if (song is! Map) return false;
    final id = song['ytid'];
    return id is String && offlineSongIds.contains(id);
  });
}

Map<String, dynamic> getOfflineSongByYtid(String ytid) {
  try {
    final song = userOfflineSongs.value.whereType<Map>().firstWhere(
      (s) => s['ytid'] == ytid,
      orElse: () => <String, dynamic>{},
    );
    return Map<String, dynamic>.from(song);
  } catch (_) {
    return <String, dynamic>{};
  }
}

final _offlineDownloadsInFlight = <String, Future<bool>>{};
var _offlineDownloadSequence = 0;

@visibleForTesting
var offlineAudioStream = (AudioOnlyStreamInfo stream) =>
    ytClient.videos.streamsClient.get(stream);

Future<bool> makeSongOffline(dynamic song) {
  if (song is! Map) {
    logger.log('makeSongOffline: invalid song data');
    return Future.value(false);
  }
  final ytid = song['ytid'];
  if (ytid is! String || ytid.isEmpty || isLocalSongId(ytid)) {
    logger.log('makeSongOffline: invalid song ID');
    return Future.value(false);
  }

  final existing = _offlineDownloadsInFlight[ytid];
  if (existing != null) return existing;

  late final Future<bool> download;
  download = _makeSongOffline(song, ytid).whenComplete(() {
    if (identical(_offlineDownloadsInFlight[ytid], download)) {
      _offlineDownloadsInFlight.remove(ytid);
    }
  });
  _offlineDownloadsInFlight[ytid] = download;
  return download;
}

Future<bool> _makeSongOffline(Map song, String ytid) async {
  try {
    if (isSongAlreadyOffline(ytid)) {
      final existingPath = FilePaths.getAudioPath(ytid);
      if (await File(existingPath).exists()) {
        unawaited(cacheSponsorBlockSegments(ytid));
        return true;
      }
    }

    final offlineSong = Map<String, dynamic>.from(song);

    final audioPath = FilePaths.getAudioPath(ytid);
    final audioFile = File(audioPath);
    final artworkPath = FilePaths.getArtworkPath(ytid);

    await audioFile.parent.create(recursive: true);

    int? audioBitrateKbps;
    String? audioCodec;
    RandomAccessFile? fileStream;
    File? partialFile;
    try {
      final audioManifest = await fetchBestAudioStream(ytid);
      if (audioManifest == null) {
        logger.log('makeSongOffline: audioManifest is null for $ytid');
        return false;
      }
      audioBitrateKbps = audioManifest.bitrate.kiloBitsPerSecond.round();
      audioCodec = audioManifest.audioCodec;

      final stream = offlineAudioStream(audioManifest);
      partialFile = File('$audioPath.$pid-${_offlineDownloadSequence++}.part');
      fileStream = await partialFile.open(mode: FileMode.write);
      await for (final chunk in stream) {
        await fileStream.writeFrom(chunk);
      }
      await fileStream.flush();
      await fileStream.close();
      fileStream = null;
      await partialFile.rename(audioPath);
    } catch (e, stackTrace) {
      logger.log(
        'Error downloading audio file',
        error: e,
        stackTrace: stackTrace,
      );
      return false;
    } finally {
      if (fileStream != null) {
        try {
          await fileStream.close();
        } catch (e, stackTrace) {
          logger.log(
            'Error closing incomplete audio download',
            error: e,
            stackTrace: stackTrace,
          );
        }
      }
      if (partialFile != null) {
        await _deleteFileIfExists(partialFile, 'incomplete audio download');
      }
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
          return fetchSponsorBlockSegments(ytid);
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
