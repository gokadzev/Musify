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
    show createSongIdCache, fetchBestAudioStreamWithHeaders;
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/io_service.dart';
import 'package:musify/services/local_files_service.dart';
import 'package:musify/services/proxy_manager.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/services/sponsor_block.dart';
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

class OfflineDownloadCancellation {
  final _cancelled = Completer<void>();

  bool get isCancelled => _cancelled.isCompleted;
  Future<void> get whenCancelled => _cancelled.future;

  void cancel() {
    if (!isCancelled) _cancelled.complete();
  }
}

class _OfflineDownload {
  final cancellation = OfflineDownloadCancellation();
  late Future<bool> future;
  int callers = 0;
  bool finished = false;
}

final _offlineDownloadsInFlight = <String, _OfflineDownload>{};
bool _offlineDownloadsPaused = false;
var _offlineDownloadSequence = 0;

@visibleForTesting
var offlineAudioStream = (
  AudioOnlyStreamInfo stream,
  Map<String, String> headers,
) => ytClient.videos.streamsClient.get(stream, headers: headers);

@visibleForTesting
Duration offlineAudioIdleTimeout = const Duration(seconds: 30);

Future<bool> makeSongOffline(
  dynamic song, {
  OfflineDownloadCancellation? cancellation,
}) async {
  if (song is! Map) {
    logger.log('makeSongOffline: invalid song data');
    return false;
  }
  final ytid = song['ytid'];
  if (ytid is! String || ytid.isEmpty || isLocalSongId(ytid)) {
    logger.log('makeSongOffline: invalid song ID');
    return false;
  }

  while (!_offlineDownloadsPaused && !(cancellation?.isCancelled ?? false)) {
    var download = _offlineDownloadsInFlight[ytid];
    if (download != null && download.cancellation.isCancelled) {
      if (cancellation == null) {
        await download.future;
      } else {
        await Future.any([download.future, cancellation.whenCancelled]);
      }
      continue;
    }
    if (download == null) {
      download = _OfflineDownload();
      final current = download;
      current.future = _makeSongOffline(song, ytid, current.cancellation)
          .whenComplete(() {
            current.finished = true;
            if (identical(_offlineDownloadsInFlight[ytid], current)) {
              _offlineDownloadsInFlight.remove(ytid);
            }
          });
      _offlineDownloadsInFlight[ytid] = current;
    }

    download.callers++;
    try {
      if (cancellation == null) return await download.future;
      return await Future.any([
        download.future,
        cancellation.whenCancelled.then((_) => false),
      ]);
    } finally {
      download.callers--;
      if (download.callers == 0 && !download.finished) {
        download.cancellation.cancel();
        await download.future;
      }
    }
  }
  if (_offlineDownloadsPaused && !(cancellation?.isCancelled ?? false)) {
    logger.log('Cannot download a song while deleting downloads');
  }
  return false;
}

/// Prevents new downloads and waits for existing downloads before deleting files.
Future<void> withOfflineDownloadsStopped(Future<void> Function() action) async {
  if (_offlineDownloadsPaused) {
    throw StateError('Offline download cleanup is already in progress');
  }
  _offlineDownloadsPaused = true;
  try {
    final downloads = _offlineDownloadsInFlight.values.toList();
    for (final download in downloads) {
      download.cancellation.cancel();
    }
    await Future.wait(downloads.map((download) => download.future));
    await action();
  } finally {
    _offlineDownloadsPaused = false;
  }
}

Future<bool> _makeSongOffline(
  Map song,
  String ytid,
  OfflineDownloadCancellation cancellation,
) async {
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
      final audioManifest = await Future.any([
        fetchBestAudioStreamWithHeaders(ytid),
        cancellation.whenCancelled.then((_) => null),
      ]);
      if (cancellation.isCancelled) return false;
      if (audioManifest == null) {
        logger.log('makeSongOffline: audioManifest is null for $ytid');
        return false;
      }
      audioBitrateKbps = audioManifest.stream.bitrate.kiloBitsPerSecond.round();
      audioCodec = audioManifest.stream.audioCodec;

      final stream = offlineAudioStream(
        audioManifest.stream,
        audioManifest.headers,
      ).timeout(offlineAudioIdleTimeout);
      partialFile = File('$audioPath.$pid-${_offlineDownloadSequence++}.part');
      fileStream = await partialFile.open(mode: FileMode.write);
      final iterator = StreamIterator(stream);
      final cancelledStream = cancellation.whenCancelled
          .then<({Object error, StackTrace stack})?>((_) async {
            try {
              await iterator.cancel();
              return null;
            } catch (error, stack) {
              return (error: error, stack: stack);
            }
          });
      var downloadedBytes = 0;
      try {
        while (await iterator.moveNext()) {
          if (cancellation.isCancelled) return false;
          final chunk = iterator.current;
          await fileStream.writeFrom(chunk);
          downloadedBytes += chunk.length;
        }
      } finally {
        await iterator.cancel();
        if (cancellation.isCancelled) {
          final error = await cancelledStream;
          if (error != null) {
            Error.throwWithStackTrace(error.error, error.stack);
          }
        }
      }
      if (cancellation.isCancelled) return false;
      if (downloadedBytes == 0 ||
          (audioManifest.stream.fragments.isEmpty &&
              downloadedBytes != audioManifest.stream.size.totalBytes)) {
        throw FileSystemException(
          'Incomplete audio download: received $downloadedBytes bytes',
          audioPath,
        );
      }
      await fileStream.flush();
      await fileStream.close();
      fileStream = null;
      if (cancellation.isCancelled) return false;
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
    if (getOfflineSongByYtid(ytid)['sponsorSegments'] != null) return;

    // Two attempts, spaced out by the queue above; a failure stores nothing so
    // it is not mistaken for a confirmed "no segments", and is looked up again
    // the next time the song plays.
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final segments = await _sponsorSerialCall(() async {
          // Turned off (or offline) while this waited its turn: no fetch.
          if (!sponsorBlockSupport.value || offlineMode.value) return null;
          final song = getOfflineSongByYtid(ytid);
          if (song.isEmpty || song['sponsorSegments'] != null) return null;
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
  await addOrUpdateData<List>(
    'userNoBackup',
    'offlineSongs',
    userOfflineSongs.value,
  );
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
