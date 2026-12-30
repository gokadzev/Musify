// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member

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
import 'dart:collection';
import 'dart:io';

import 'package:hive_ce/hive_ce.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/main.dart';
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/io_service.dart';
import 'package:musify/services/offline_downloads_service.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/utilities/flutter_toast.dart';

class _PlaylistDownload {
  final cancellation = OfflineDownloadCancellation();
  final done = Completer<void>();
  bool timedOut = false;
}

class OfflinePlaylistService {
  factory OfflinePlaylistService() => _instance;
  OfflinePlaylistService._internal();
  static final OfflinePlaylistService _instance =
      OfflinePlaylistService._internal();

  // Playlist download state notifiers
  final Map<String, ValueNotifier<DownloadProgress>> downloadProgressNotifiers =
      {};
  final List<String> activeDownloads = [];
  final Map<String, _PlaylistDownload> _downloads = {};
  bool _deletingAll = false;

  @visibleForTesting
  Duration Function(int) downloadTimeout = (count) =>
      Duration(minutes: count * 2);

  // List of playlists that are fully available offline
  final offlinePlaylists = ValueNotifier<List<dynamic>>(
    Hive.box('userNoBackup').get('offlinePlaylists', defaultValue: []),
  );

  ValueNotifier<DownloadProgress> getProgressNotifier(String playlistId) {
    if (!downloadProgressNotifiers.containsKey(playlistId)) {
      downloadProgressNotifiers[playlistId] = ValueNotifier<DownloadProgress>(
        DownloadProgress(total: 0),
      );
    }
    return downloadProgressNotifiers[playlistId]!;
  }

  bool isPlaylistDownloaded(String playlistId) {
    return offlinePlaylists.value.any(
      (playlist) => playlist is Map && playlist['ytid'] == playlistId,
    );
  }

  Map? getOfflinePlaylist(String playlistId) {
    for (final playlist in offlinePlaylists.value) {
      if (playlist is Map && playlist['ytid']?.toString() == playlistId) {
        return playlist;
      }
    }
    return null;
  }

  bool isPlaylistDownloading(String playlistId) {
    return activeDownloads.contains(playlistId);
  }

  /// Marks [playlist] offline when all of its songs are available locally.
  void checkAndAutoMarkOffline(Map playlist) {
    if (playlist['playlistSongsIncomplete'] == true) return;
    final id = playlist['ytid'];
    final pList = playlist['list'];
    if (pList != null && pList is! List) {
      logger.log('Invalid song list for playlist $id');
      return;
    }
    if (id is! String ||
        id.isEmpty ||
        pList is! List ||
        isPlaylistDownloaded(id) ||
        !isPlaylistFullyOffline(pList)) {
      return;
    }

    offlinePlaylists.value = [
      ...offlinePlaylists.value,
      {
        ...playlist,
        'list': pList,
        'downloadedAt': DateTime.now().millisecondsSinceEpoch,
      },
    ];
    unawaited(
      addOrUpdateData<List>(
        'userNoBackup',
        'offlinePlaylists',
        offlinePlaylists.value,
      ),
    );
  }

  Future<void> downloadPlaylist(BuildContext context, Map playlist) async {
    final playlistId = playlist['ytid'] as String? ?? playlist['title'];

    if (_deletingAll) {
      logger.log('Cannot download a playlist while deleting downloads');
      if (context.mounted) showToast(context, context.l10n!.error);
      return;
    }
    if (playlistId == null || playlistId.isEmpty) {
      showToast(context, context.l10n!.error);
      return;
    }

    // Check if already downloading
    if (_downloads.containsKey(playlistId)) {
      showToast(context, context.l10n!.alreadyDownloading);
      return;
    }

    // Initialize download state
    final songsList = playlist['list'] as List<dynamic>? ?? [];
    if (songsList.isEmpty) {
      showToast(context, context.l10n!.playlistEmpty);
      return;
    }

    // Set up progress tracking
    final progressNotifier = getProgressNotifier(playlistId);
    final download = _PlaylistDownload();
    _downloads[playlistId] = download;
    activeDownloads.add(playlistId);
    progressNotifier.value = DownloadProgress(total: songsList.length);

    Timer? timeout;
    try {
      final songQueue = Queue<dynamic>.from(songsList);
      const maxConcurrent = 3;
      final workerCount = songsList.length < maxConcurrent
          ? songsList.length
          : maxConcurrent;

      timeout = Timer(downloadTimeout(songsList.length), () {
        logger.log('Download timeout for playlist $playlistId');
        download.timedOut = true;
        _cancelPlaylistDownload(download, progressNotifier);
      });
      await Future.wait([
        for (var i = 0; i < workerCount; i++)
          _processDownloadQueue(songQueue, progressNotifier, download),
      ]);

      // Handle completion
      await _handleDownloadCompletion(
        context,
        playlistId,
        playlist,
        progressNotifier,
        download,
      );
    } catch (e, stackTrace) {
      logger.log(
        'Error during playlist download',
        error: e,
        stackTrace: stackTrace,
      );
      activeDownloads.remove(playlistId);
      cleanupProgressNotifier(playlistId);
      if (context.mounted) {
        showToast(context, '${context.l10n!.error}: $e');
      }
    } finally {
      timeout?.cancel();
      // Ensure cleanup happens even if _handleDownloadCompletion throws
      if (activeDownloads.contains(playlistId)) {
        activeDownloads.remove(playlistId);
        cleanupProgressNotifier(playlistId);
      }
      if (identical(_downloads[playlistId], download)) {
        _downloads.remove(playlistId);
      }
      download.done.complete();
    }
  }

  Future<void> _handleDownloadCompletion(
    BuildContext context,
    String playlistId,
    Map playlist,
    ValueNotifier<DownloadProgress> progressNotifier,
    _PlaylistDownload download,
  ) async {
    try {
      // Remove from active downloads
      activeDownloads.remove(playlistId);

      final songsList = playlist['list'] as List<dynamic>;

      final complete =
          !progressNotifier.value.isCancelled &&
          progressNotifier.value.failed == 0 &&
          progressNotifier.value.completed == progressNotifier.value.total &&
          songsList.length == progressNotifier.value.total &&
          songsList.every(
            (song) => song is Map && isSongAlreadyOffline(song['ytid']),
          );
      if (complete) {
        final updatedPlaylists = List<dynamic>.from(offlinePlaylists.value);
        var playlistsChanged = false;
        if (playlist['playlistSongsIncomplete'] != true) {
          final offlinePlaylist = {
            ...playlist,
            'ytid': playlistId,
            'title': playlist['title'],
            'image': playlist['image'],
            'source': playlist['source'],
            'list': songsList,
            'downloadedAt': DateTime.now().millisecondsSinceEpoch,
          };
          final existingIndex = updatedPlaylists.indexWhere(
            (p) => p is Map && p['ytid'] == playlistId,
          );
          if (existingIndex != -1) {
            updatedPlaylists[existingIndex] = offlinePlaylist;
          } else {
            updatedPlaylists.add(offlinePlaylist);
          }
          playlistsChanged = true;
        }

        final seenIds = <String>{};
        final userPlaylistSources = <Map>[
          ...userCustomPlaylists.value,
          ...userLikedPlaylists.value,
          ..._folderPlaylistSources(),
          ...playlists,
        ];
        for (final p in userPlaylistSources) {
          final id = p['ytid'];
          if (id is! String || id.isEmpty || !seenIds.add(id)) continue;
          final pList = p['list'];
          if (pList != null && pList is! List) {
            logger.log('Invalid song list for playlist $id');
            continue;
          }
          if (pList is! List ||
              p['playlistSongsIncomplete'] == true ||
              id == playlistId ||
              isPlaylistDownloaded(id) ||
              !isPlaylistFullyOffline(pList)) {
            continue;
          }
          updatedPlaylists.add({
            ...p,
            'list': pList,
            'downloadedAt': DateTime.now().millisecondsSinceEpoch,
          });
          playlistsChanged = true;
        }

        if (playlistsChanged) {
          offlinePlaylists.value = updatedPlaylists;
          unawaited(
            addOrUpdateData<List>(
              'userNoBackup',
              'offlinePlaylists',
              offlinePlaylists.value,
            ),
          );
        }
        if (context.mounted) {
          showToast(
            context,
            '${context.l10n!.playlistDownloaded}: ${progressNotifier.value.completed}/${songsList.length}',
          );
        }
      } else if (!progressNotifier.value.isCancelled || download.timedOut) {
        // Cancelled toast is shown by cancelDownload, only show failure toast here.
        if (context.mounted) {
          showToast(
            context,
            progressNotifier.value.failed == 0
                ? context.l10n!.downloadFailed
                : '${context.l10n!.downloadFailed}: ${progressNotifier.value.failed}/${songsList.length}',
          );
        }
      }

      // Clean up the progress notifier now that the download is fully done.
      cleanupProgressNotifier(playlistId);
    } catch (e, stackTrace) {
      logger.log(
        'Error handling download completion',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  Iterable<Map> _folderPlaylistSources() sync* {
    for (final folder in userPlaylistFolders.value) {
      final entries = folder['playlists'];
      if (entries == null) continue;
      if (entries is! List) {
        logger.log('Invalid playlist list in folder ${folder['id']}');
        continue;
      }
      for (final playlist in entries) {
        if (playlist is Map) {
          yield playlist;
        } else {
          logger.log('Invalid playlist entry in folder ${folder['id']}');
        }
      }
    }
  }

  Future<void> cancelDownload(BuildContext context, String playlistId) async {
    final download = _downloads[playlistId];
    if (download == null) return;

    try {
      final progressNotifier = getProgressNotifier(playlistId);
      _cancelPlaylistDownload(download, progressNotifier);

      // Immediate visual feedback
      if (context.mounted) {
        showToast(context, context.l10n!.cancellingDownload);
      }
      await download.done.future;
      if (context.mounted) showToast(context, context.l10n!.downloadCancelled);
    } catch (e, stackTrace) {
      logger.log('Error cancelling download', error: e, stackTrace: stackTrace);
    }
  }

  void _cancelPlaylistDownload(
    _PlaylistDownload download,
    ValueNotifier<DownloadProgress> progressNotifier,
  ) {
    if (download.cancellation.isCancelled) return;
    progressNotifier.value.isCancelled = true;
    progressNotifier.notifyListeners();
    download.cancellation.cancel();
  }

  Future<void> removeOfflinePlaylist(String playlistId) async {
    try {
      final normalizedPlaylistId = playlistId.trim();
      if (normalizedPlaylistId.isEmpty) {
        logger.log('Invalid playlistId for removal');
        return;
      }

      // Find the playlist
      final currentPlaylists = offlinePlaylists.value;
      final playlistIndex = currentPlaylists.indexWhere(
        (playlist) =>
            playlist is Map &&
            playlist['ytid']?.toString() == normalizedPlaylistId,
      );

      if (playlistIndex == -1) {
        logger.log('Playlist not found for removal: $normalizedPlaylistId');
        return;
      }

      final playlist = currentPlaylists[playlistIndex] as Map;

      // Get songs that are only in this playlist
      final songsInPlaylist = playlist['list'] as List<dynamic>? ?? [];
      final songIdsUsedElsewhere = _getSongIdsUsedElsewhere(
        normalizedPlaylistId,
      );

      for (final song in songsInPlaylist) {
        try {
          final songId = song['ytid'] as String?;

          if (songId == null || songId.isEmpty) {
            continue;
          }

          // Only remove if not used elsewhere.
          if (!songIdsUsedElsewhere.contains(songId)) {
            await removeSongFromOffline(songId);
          }
        } catch (e, stackTrace) {
          logger.log(
            'Error removing song from offline',
            error: e,
            stackTrace: stackTrace,
          );
        }
      }

      // Remove playlist from offline playlists
      final latestPlaylists = offlinePlaylists.value;
      final updatedPlaylists = List<dynamic>.from(latestPlaylists)
        ..removeWhere(
          (p) => p is Map && p['ytid']?.toString() == normalizedPlaylistId,
        );
      offlinePlaylists.value = updatedPlaylists;
      unawaited(
        addOrUpdateData<List>(
          'userNoBackup',
          'offlinePlaylists',
          offlinePlaylists.value,
        ),
      );
    } catch (e, stackTrace) {
      logger.log(
        'Error removing offline playlist',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  /// Removes [songId] from offline storage and updates offline playlist flags.
  Future<bool> removeSongFromOfflineAndResync(String songId) async {
    final success = await removeSongFromOffline(songId);
    if (success) {
      unawaited(_resyncOfflinePlaylistFlags());
    }
    return success;
  }

  /// Removes stale entries from [offlinePlaylists].
  Future<void> _resyncOfflinePlaylistFlags() async {
    final current = offlinePlaylists.value;
    final stillFullyOffline = <dynamic>[];
    var changed = false;

    for (final playlist in current) {
      if (playlist is! Map) {
        stillFullyOffline.add(playlist);
        continue;
      }

      final songs = playlist['list'] as List<dynamic>? ?? [];
      if (isPlaylistFullyOffline(songs)) {
        stillFullyOffline.add(playlist);
      } else {
        changed = true;
        logger.log(
          'Dropping stale offline flag for playlist '
          '${playlist['ytid']}: no longer fully offline',
        );
      }
    }

    if (!changed) return;

    offlinePlaylists.value = stillFullyOffline;
    unawaited(
      addOrUpdateData<List>(
        'userNoBackup',
        'offlinePlaylists',
        offlinePlaylists.value,
      ),
    );
  }

  // Returns song IDs that are still required by other offline playlists.
  Set<String> _getSongIdsUsedElsewhere(String excludedPlaylistId) {
    return {
      for (final playlist in offlinePlaylists.value)
        if (playlist is Map &&
            playlist['ytid']?.toString() != excludedPlaylistId)
          for (final song in playlist['list'] as List<dynamic>? ?? [])
            if (song is Map && song['ytid'] is String) song['ytid'] as String,
    };
  }

  Future<void> deleteAllDownloads() async {
    if (_deletingAll) {
      throw StateError('Deleting downloads is already in progress');
    }
    _deletingAll = true;
    final downloads = Map<String, _PlaylistDownload>.from(_downloads);
    for (final entry in downloads.entries) {
      _cancelPlaylistDownload(entry.value, getProgressNotifier(entry.key));
    }

    try {
      await withOfflineDownloadsStopped(() async {
        await Future.wait(
          downloads.values.map((download) => download.done.future),
        );
        final tracksDir = Directory(
          '$applicationDirPath/${FilePaths.tracksDir}',
        );
        final artworksDir = Directory(
          '$applicationDirPath/${FilePaths.artworksDir}',
        );

        if (await tracksDir.exists()) {
          await tracksDir.delete(recursive: true);
        }
        if (await artworksDir.exists()) {
          await artworksDir.delete(recursive: true);
        }

        await FilePaths.ensureDirectoriesExist();

        userOfflineSongs.value = [];

        offlinePlaylists.value = [];

        await addOrUpdateData<List>('userNoBackup', 'offlineSongs', []);
        await addOrUpdateData<List>('userNoBackup', 'offlinePlaylists', []);

        logger.log('All downloads deleted successfully');
      });
    } catch (e, stackTrace) {
      logger.log(
        'Error deleting all downloads',
        error: e,
        stackTrace: stackTrace,
      );
      rethrow;
    } finally {
      _deletingAll = false;
    }
  }

  void cleanupProgressNotifier(String playlistId) {
    try {
      if (downloadProgressNotifiers.containsKey(playlistId)) {
        final notifier = downloadProgressNotifiers[playlistId];
        notifier?.value = DownloadProgress(total: 0);
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error cleaning up progress notifier',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> _processDownloadQueue(
    Queue<dynamic> songQueue,
    ValueNotifier<DownloadProgress> progressNotifier,
    _PlaylistDownload download,
  ) async {
    while (songQueue.isNotEmpty && !download.cancellation.isCancelled) {
      final song = songQueue.removeFirst();

      try {
        if (song == null ||
            song['ytid'] == null ||
            song['ytid'].toString().isEmpty) {
          logger.log('Invalid song data in playlist download');
          progressNotifier.value.failed++;
          progressNotifier.notifyListeners();
          continue;
        }

        // Skip if already offline
        if (isSongAlreadyOffline(song['ytid'])) {
          // Find the existing offline song to get the correct audioPath
          final offlineSong = getOfflineSongByYtid(song['ytid']);
          if (offlineSong.isNotEmpty) {
            // Update the song in the playlist with the correct offline properties
            song['audioPath'] = offlineSong['audioPath'];
            song['artworkPath'] = offlineSong['artworkPath'];
          }
          // Update progress
          progressNotifier.value.completed++;
          progressNotifier.notifyListeners();
        } else {
          final success = await makeSongOffline(
            song,
            cancellation: download.cancellation,
          );
          if (download.cancellation.isCancelled) return;
          if (success) {
            progressNotifier.value.completed++;
          } else {
            progressNotifier.value.failed++;
          }
          progressNotifier.notifyListeners();
        }
      } catch (e, stackTrace) {
        logger.log(
          'Failed to download song: ${song?['title']}',
          error: e,
          stackTrace: stackTrace,
        );
        progressNotifier.value.failed++;
        progressNotifier.notifyListeners();
      }
    }
  }
}

class DownloadProgress {
  DownloadProgress({
    required this.total,
    this.completed = 0,
    this.failed = 0,
    this.isCancelled = false,
  });

  final int total;
  int completed;
  int failed;
  bool isCancelled;

  double get progress {
    if (total <= 0) return 0;
    final totalProcessed = completed + failed;
    return totalProcessed > total ? 1.0 : totalProcessed / total;
  }

  @override
  String toString() {
    final percentage = (progress * 100).toStringAsFixed(1);
    return '$percentage% ($completed/$total)';
  }
}

// Global instance for easy access
final offlinePlaylistService = OfflinePlaylistService();
