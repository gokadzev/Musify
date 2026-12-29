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

import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:hive_ce/hive_ce.dart';
// Hive 2.x exposes neither a strict backup parser nor a public registry factory.
// Parsing in memory avoids its recovery/truncation and failed-open cleanup.
// ignore: implementation_imports
import 'package:hive_ce/src/binary/binary_reader_impl.dart';
// ignore: implementation_imports
import 'package:hive_ce/src/hive_impl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/main.dart' show logger;
import 'package:musify/services/library_merge_service.dart';
import 'package:musify/services/local_sync/restore_guard.dart';

// Cache durations for different types of data
const Duration songCacheDuration = Duration(hours: 1, minutes: 30);
const Duration playlistCacheDuration = Duration(hours: 5);
const Duration searchCacheDuration = Duration(days: 4);
const Duration defaultCacheDuration = Duration(days: 7);

// In-memory cache for frequently accessed items
final _memoryCache = <String, _CacheEntry>{};

class _CacheEntry {
  _CacheEntry(this.data, this.timestamp);
  final dynamic data;
  final DateTime timestamp;

  bool isValid(Duration cacheDuration) {
    return DateTime.now().difference(timestamp) < cacheDuration;
  }
}

DateTime? _parseCacheDate(dynamic value) {
  if (value is DateTime) return value;
  if (value is String) return DateTime.tryParse(value);
  return null;
}

// Maximum number of entries allowed in the memory cache
const int _maxMemoryCacheSize = 500;
const int _memoryCacheTrimSize = 100;

void _setMemoryCacheEntry(String key, _CacheEntry entry) {
  _memoryCache
    ..remove(key)
    ..[key] = entry;
  _trimMemoryCacheIfNeeded();
}

void _touchMemoryCacheEntry(String key) {
  final entry = _memoryCache.remove(key);
  if (entry != null) {
    _memoryCache[key] = entry;
  }
}

void _trimMemoryCacheIfNeeded() {
  if (_memoryCache.length > _maxMemoryCacheSize) {
    final keysToRemove = _memoryCache.keys.take(_memoryCacheTrimSize).toList();
    for (final key in keysToRemove) {
      _memoryCache.remove(key);
    }
  }
}

Future<void> addOrUpdateData<T>(String category, String key, T value) async {
  final _box = await _openBox(category);
  await _box.put(key, value);

  if (category == 'cache') {
    await _box.put('${key}_date', DateTime.now());

    // Update memory cache too
    final cacheKey = '${category}_$key';
    _setMemoryCacheEntry(cacheKey, _CacheEntry(value, DateTime.now()));
  }
}

Future<dynamic> getData(
  String category,
  String key, {
  dynamic defaultValue,
  Duration? cachingDuration,
}) async {
  // Set appropriate cache duration based on key
  cachingDuration ??= _getCacheDurationForKey(key);

  // Check memory cache first
  final cacheKey = '${category}_$key';
  final memCacheEntry = _memoryCache[cacheKey];
  if (memCacheEntry != null && memCacheEntry.isValid(cachingDuration)) {
    _touchMemoryCacheEntry(cacheKey);
    return memCacheEntry.data;
  }
  _trimMemoryCacheIfNeeded();

  final _box = await _openBox(category);
  if (category == 'cache') {
    final cacheIsValid = isCacheValid(_box, key, cachingDuration);
    if (!cacheIsValid) {
      await deleteData(category, key);
      await deleteData(category, '${key}_date');
      return defaultValue;
    }
  }

  final data = await _box.get(key, defaultValue: defaultValue);

  // Store in memory cache for faster access next time
  if (data != null && category == 'cache') {
    final timestamp =
        _parseCacheDate(await _box.get('${key}_date')) ?? DateTime.now();
    _setMemoryCacheEntry(cacheKey, _CacheEntry(data, timestamp));
  }

  return data;
}

Future<void> deleteData(String category, String key) async {
  _memoryCache
    ..remove('${category}_$key')
    ..remove('${category}_${key}_date');

  final _box = await _openBox(category);
  await _box.delete(key);
}

Future<bool> clearCache() async {
  try {
    // Clear memory cache
    _memoryCache.clear();

    final cacheBox = await _openBox('cache');
    await cacheBox.clear();
    return true;
  } catch (e, stackTrace) {
    logger.log('Failed to clear cache', error: e, stackTrace: stackTrace);
    return false;
  }
}

// Clean up old cache entries to prevent excessive storage usage
Future<void> cleanupOldCacheEntries() async {
  try {
    final cacheBox = await _openBox('cache');
    final now = DateTime.now();

    // Get all keys except the ones with _date suffix
    final keys = cacheBox.keys
        .where((k) => !k.toString().endsWith('_date'))
        .toList();

    for (final key in keys) {
      final dateKey = '${key}_date';
      final date = cacheBox.get(dateKey);
      final cacheKey = 'cache_$key';

      if (_parseCacheDate(date) == null) {
        await cacheBox.delete(key);
        await cacheBox.delete(dateKey);
        _memoryCache.remove(cacheKey);
        continue;
      }

      final age = now.difference(_parseCacheDate(date)!);
      // Very old cache entries (older than 30 days) should be removed
      if (age > const Duration(days: 30)) {
        await cacheBox.delete(key);
        await cacheBox.delete(dateKey);
        _memoryCache.remove(cacheKey);
      }
    }
  } catch (e, stackTrace) {
    logger.log(
      'Error cleaning up old cache entries',
      error: e,
      stackTrace: stackTrace,
    );
  }
}

// Check if the cache is still valid based on the caching duration
bool isCacheValid(Box box, String key, Duration cachingDuration) {
  final date = _parseCacheDate(box.get('${key}_date'));
  if (date == null) {
    return false;
  }
  final age = DateTime.now().difference(date);
  return age < cachingDuration;
}

Duration _getCacheDurationForKey(String key) {
  if (key.startsWith('song_') || key.contains('manifest_')) {
    return songCacheDuration;
  } else if (key.startsWith('playlist_') || key.contains('playlistSongs')) {
    return playlistCacheDuration;
  } else if (key.startsWith('search_')) {
    return searchCacheDuration;
  }
  return defaultCacheDuration;
}

Future<Box> _openBox(String category) async {
  if (Hive.isBoxOpen(category)) {
    return Hive.box(category);
  } else {
    return Hive.openBox(category);
  }
}

Future<({String message, bool success})> backupData(
  BuildContext context,
) async {
  final boxNames = ['user', 'settings'];

  try {
    for (final boxName in boxNames) {
      final box = await _openBox(boxName);

      if (box.path == null) {
        logger.log('Box path is null for $boxName');
        continue;
      }

      // Compact the box before copying
      try {
        await box.compact();
      } catch (e, stackTrace) {
        logger.log(
          'Failed to compact box $boxName',
          error: e,
          stackTrace: stackTrace,
        );
      }

      final sourceFile = File(box.path!);
      if (await sourceFile.exists()) {
        final bytes = await sourceFile.readAsBytes();
        final savedPath = await FilePicker.saveFile(
          fileName: '$boxName.hive',
          bytes: Uint8List.fromList(bytes),
        );
        if (savedPath == null) {
          return (message: '${context.l10n!.chooseBackupDir}!', success: false);
        }
      } else {
        throw StateError('Source file does not exist for $boxName');
      }
    }

    return (message: '${context.l10n!.backedupSuccess}!', success: true);
  } catch (e, stackTrace) {
    logger.log('Backup error', error: e, stackTrace: stackTrace);
    return (message: '${context.l10n!.backupError}: $e', success: false);
  }
}

/// Local Sync settings belong to this device, not to the library: restoring
/// a backup from another device must not turn sync on here or show that
/// device's last sync.
const _localSyncSettings = [
  'localSyncEnabled',
  'localSyncAutomatic',
  'localSyncCategories',
  'localSyncLastSyncedAt',
];

const _libraryBoxes = ['user', 'settings'];

/// Marks a replace-restore that has not committed yet, next to the boxes.
///
/// Both restored files are staged as `.restore.tmp` first, then this file
/// is written, and only then are the live files swapped, each original
/// kept as `.restore.bak`. Deleting this file is the commit point, after
/// both boxes are installed and this device's sync settings are put back.
/// A crash before that leaves it behind and startup rolls both boxes back
/// to their `.restore.bak` originals (a box without one was not swapped
/// yet), so the library is never left empty or half restored. Its content
/// is `1` when the sync restore marker was already pending before this
/// restore, so rolling back knows whether that marker is its own to clear.
const _restorePendingName = 'backup-restore.pending';

@visibleForTesting
Future<void> Function(String stage)? restoreFault;

enum BackupRestoreMode { replace, merge }

Future<({String message, bool success})> restoreData(
  BuildContext context, {
  BackupRestoreMode mode = BackupRestoreMode.replace,
  void Function(bool changed)? onStorageChanged,
}) async {
  final boxNames = ['user', if (mode == BackupRestoreMode.replace) 'settings'];
  final result = await FilePicker.pickFiles(
    type: FileType.custom,
    allowedExtensions: ['hive'],
  );

  if (result.isEmpty) {
    return (message: '${context.l10n!.chooseBackupFiles}!', success: false);
  }

  final selectedFiles = <String, PlatformFile>{};
  for (final boxName in boxNames) {
    final backupFile = result
        .where(
          (file) =>
              file.name == '$boxName.hive' ||
              file.name.startsWith('${boxName}_'),
        )
        .firstOrNull;
    if (backupFile == null) {
      return (
        message: '${context.l10n!.chooseBackupFiles} ($boxName.hive)!',
        success: false,
      );
    }
    selectedFiles[boxName] = backupFile;
  }

  if (mode == BackupRestoreMode.merge) {
    try {
      final bytes = await _readPickedFile(selectedFiles['user']!);
      final backup = await _decodeHiveBackup('user', bytes);
      await LibraryMergeService.mergeBackup(backup);
      return (message: context.l10n!.backupMergedSuccess, success: true);
    } catch (e, stackTrace) {
      logger.log('Backup merge error', error: e, stackTrace: stackTrace);
      return (message: '${context.l10n!.restoreError}: $e', success: false);
    }
  }

  final boxPaths = <String, String>{};
  for (final boxName in boxNames) {
    final box = Hive.isBoxOpen(boxName)
        ? Hive.box(boxName)
        : await _openBox(boxName);
    final path = box.path;
    if (path == null) {
      return (message: context.l10n!.restoreError, success: false);
    }
    boxPaths[boxName] = path;
  }

  final backupBytes = <String, Uint8List>{};
  final originalBytes = <String, Uint8List>{};
  for (final boxName in boxNames) {
    final bytes = await _readPickedFile(selectedFiles[boxName]!);
    backupBytes[boxName] = bytes;
    originalBytes[boxName] = Uint8List.fromList(
      await File(boxPaths[boxName]!).readAsBytes(),
    );
  }

  final restoreDir = File(boxPaths[boxNames.first]!).parent.path;
  var replacementStarted = false;
  var staged = false;
  var syncMarked = false;
  var restoreMarkerWasPending = false;
  var pendingWritten = false;
  var committed = false;
  var recoveryPending = false;
  final settings = Hive.box('settings');
  final localSyncSettings = {
    for (final key in _localSyncSettings)
      if (settings.containsKey(key)) key: settings.get(key),
  };
  try {
    // Validate before closing live boxes; recovery must never turn a corrupt
    // backup into an apparently valid empty library. An empty settings
    // file is a valid backup and passes as empty content.
    for (final boxName in boxNames) {
      if (boxName == 'user' && backupBytes[boxName]!.isEmpty) {
        throw const FormatException('Empty backup: user');
      }
      await validateHiveBackup(boxName, backupBytes[boxName]!);
    }
    if (await File('$restoreDir/$_restorePendingName').exists()) {
      // A previous restore never finished; starting another one would mix
      // the two. Startup recovery settles it before anything is opened.
      throw StateError(
        'A previous backup restore has not finished; restart the app so '
        'startup recovery can settle it before restoring again.',
      );
    }
    for (final boxName in boxNames) {
      if (Hive.isBoxOpen(boxName)) {
        await Hive.box(boxName).flush();
        originalBytes[boxName] = Uint8List.fromList(
          await File(boxPaths[boxName]!).readAsBytes(),
        );
        await Hive.box(boxName).close();
      }
    }

    // Stage both restored files before touching either live file, so a
    // crash can never leave one box restored and the other without its
    // staged copy beside it. A `.restore.bak` still here is a leftover of
    // a committed restore (an uncommitted one keeps the pending file,
    // checked above). It must be gone before the pending file is
    // written: if it cannot be deleted, aborting now leaves the live
    // files untouched, while pressing on would fail the swap rename
    // onto it and rollback would mistake the stale copy for the
    // original and install it over the live library.
    for (final boxName in boxNames) {
      staged = true;
      await _deleteStaleRestoreBackup(File('${boxPaths[boxName]}.restore.bak'));
      await File('${boxPaths[boxName]}.restore.tmp')
          .writeAsBytes(backupBytes[boxName]!, flush: true);
      await restoreFault?.call('staged:$boxName');
    }

    // Persistent before the first swap: a crash after this point leaves
    // the sync marker for startup to reconcile, instead of a restored
    // library being synced against the old baseline as deletions. If
    // writing either marker fails, the restore aborts before anything
    // was replaced.
    restoreMarkerWasPending = await markStorageRestorePending();
    syncMarked = true;
    await restoreFault?.call('marker');
    // Set before writing, so a write that fails halfway still rolls
    // back through the pending file it may have created.
    pendingWritten = true;
    await File('$restoreDir/$_restorePendingName')
        .writeAsString(restoreMarkerWasPending ? '1' : '0', flush: true);
    await restoreFault?.call('pending');

    for (final boxName in boxNames) {
      replacementStarted = true;
      onStorageChanged?.call(true);
      await _swapStagedBox(boxPaths[boxName]!, boxName);
      await restoreFault?.call('restored:$boxName');
      logger.log('Restored $boxName');
    }

    // Put this device's sync settings back before committing, so a crash
    // here still rolls back to the original settings instead of leaving
    // the other device's sync preferences in place.
    final restoredSettings = await Hive.openBox('settings');
    for (final key in _localSyncSettings) {
      localSyncSettings.containsKey(key)
          ? await restoredSettings.put(key, localSyncSettings[key])
          : await restoredSettings.delete(key);
    }
    await restoredSettings.flush();
    await restoreFault?.call('deviceSettingsApplied');

    // Deleting the pending file commits the restore. The `.restore.bak`
    // originals are removed afterwards; a crash in between leaves them
    // beside the restored files, which startup cleans up.
    await restoreFault?.call('pendingRemoval');
    await File('$restoreDir/$_restorePendingName').delete();
    committed = true;
    await restoreFault?.call('committed');
    for (final boxName in boxNames) {
      await _deleteQuietly(File('${boxPaths[boxName]}.restore.bak'));
    }
    await restoreFault?.call('cleaned');

    // The sync marker stays until the caller resumes sync and forgets the
    // baseline; a crash before that is reconciled at startup.
    return (message: '${context.l10n!.restoredSuccess}!', success: true);
  } catch (e, stackTrace) {
    logger.log('Restore error', error: e, stackTrace: stackTrace);
    if (!committed) {
      try {
        // The settings box may be open with the restored values in
        // memory; rolling the files back under it would leave the app
        // reading and later writing them over the original file.
        for (final boxName in boxNames) {
          if (Hive.isBoxOpen(boxName)) await Hive.box(boxName).close();
        }
        if (pendingWritten) {
          await _rollbackPendingRestore(restoreDir);
        } else if (staged) {
          // Never marked pending, so never swapped: the live files are
          // untouched and the staged copies are this attempt's alone.
          for (final boxName in boxNames) {
            await _deleteQuietly(File('${boxPaths[boxName]}.restore.tmp'));
          }
          if (syncMarked && !restoreMarkerWasPending) {
            await clearStorageRestorePending();
          }
        }
      } catch (rollbackError, rollbackStackTrace) {
        logger.log(
          'Failed to roll back the restore; keeping it pending for '
          'startup recovery and leaving the boxes closed',
          error: rollbackError,
          stackTrace: rollbackStackTrace,
        );
        recoveryPending = true;
        for (final boxName in boxNames) {
          try {
            if (Hive.isBoxOpen(boxName)) await Hive.box(boxName).close();
          } catch (_) {}
        }
      }
    }
    if (replacementStarted) {
      onStorageChanged?.call(!await _boxesUnchanged(boxPaths, originalBytes));
    }
    return (message: '${context.l10n!.restoreError}: $e', success: false);
  } finally {
    for (final boxName in boxNames) {
      try {
        if (recoveryPending) {
          logger.log('Not reopening $boxName until startup recovery');
          continue;
        }
        if (!Hive.isBoxOpen(boxName) &&
            !await File(boxPaths[boxName]!).exists()) {
          // Opening it would create a fresh empty box beside the copies
          // startup recovery still needs.
          logger.log('Not reopening missing box $boxName after restore');
          continue;
        }
        await _openBox(boxName);
      } catch (e, stackTrace) {
        logger.log(
          'Failed to reopen box $boxName',
          error: e,
          stackTrace: stackTrace,
        );
      }
    }
  }
}

Future<Uint8List> _readPickedFile(PlatformFile file) async {
  return file.readAsBytes();
}

Future<void> validateHiveBackup(String boxName, Uint8List bytes) async {
  await _decodeHiveBackup(boxName, bytes);
}

Future<Map<String, dynamic>> _decodeHiveBackup(
  String boxName,
  Uint8List bytes,
) async {
  final values = await Isolate.run(() => _parseHiveFrames(boxName, bytes));
  if (boxName == 'user' && values.isEmpty) {
    throw const FormatException('Empty backup: user');
  }
  return {
    for (final entry in values.entries)
      if (entry.key is String) entry.key as String: entry.value,
  };
}

/// Every frame of a Hive box file, applied in order. Throws on a truncated
/// or corrupt frame instead of recovering what is readable, so callers can
/// tell a whole file from a cut-off one.
Map<Object, dynamic> _parseHiveFrames(String boxName, Uint8List bytes) {
  final reader = BinaryReaderImpl(bytes, HiveImpl());
  final values = <Object, dynamic>{};
  while (reader.availableBytes > 0) {
    final frame = reader.readFrame();
    if (frame == null) throw FormatException('Corrupt Hive backup: $boxName');
    if (frame.deleted) {
      values.remove(frame.key);
    } else {
      values[frame.key] = frame.value;
    }
  }
  return values;
}

Future<bool> _boxesUnchanged(
  Map<String, String> boxPaths,
  Map<String, Uint8List> originalBytes,
) async {
  for (final entry in boxPaths.entries) {
    try {
      final actual = await File(entry.value).readAsBytes();
      final original = originalBytes[entry.key]!;
      if (actual.length != original.length) return false;
      for (var i = 0; i < actual.length; i++) {
        if (actual[i] != original[i]) return false;
      }
    } catch (_) {
      return false;
    }
  }
  return true;
}

Future<void> _deleteQuietly(File file) async {
  try {
    if (await file.exists()) await file.delete();
  } catch (e, stackTrace) {
    logger.log(
      'Failed to delete ${file.path}',
      error: e,
      stackTrace: stackTrace,
    );
  }
}

/// Deletes a leftover `.restore.bak`, throwing when it cannot. Unlike
/// [_deleteQuietly] this is not best-effort: a stale copy that survives
/// into the swap is indistinguishable from this restore's original, so
/// the restore must not start while one is in the way. The entity type
/// is checked rather than [File.exists], which is false for a directory
/// or a broken link sitting at that path.
Future<void> _deleteStaleRestoreBackup(File file) async {
  if (await FileSystemEntity.type(file.path, followLinks: false) ==
      FileSystemEntityType.notFound) {
    return;
  }
  await file.delete();
  if (await FileSystemEntity.type(file.path, followLinks: false) !=
      FileSystemEntityType.notFound) {
    throw StateError(
      'Could not remove the leftover restore copy at ${file.path}; '
      'the restore was not started.',
    );
  }
}

/// Renames the live file aside and the staged file into its place. The
/// `.restore.bak` original is kept until the restore commits or rolls
/// back; deleting it here is what used to leave a crash with one box
/// restored and the other unrestorable.
Future<void> _swapStagedBox(String targetPath, String boxName) async {
  // Staging already removed any leftover copy, so one here did not come
  // from this restore. Refuse to rename onto it rather than let
  // rollback read it back as the original.
  if (await FileSystemEntity.type(
        '$targetPath.restore.bak',
        followLinks: false,
      ) !=
      FileSystemEntityType.notFound) {
    throw StateError(
      'A leftover restore copy is in the way at '
      '$targetPath.restore.bak; the $boxName file was not replaced.',
    );
  }
  await File(targetPath).rename('$targetPath.restore.bak');
  await restoreFault?.call('bakMoved:$boxName');
  await File('$targetPath.restore.tmp').rename(targetPath);
}

/// Settles a backup restore that did not commit, before the boxes open.
///
/// With the pending file present, both boxes roll back to their original
/// files. Without it, only the states older builds could leave are
/// settled: a missing box file gets a valid copy back (an empty staged
/// settings file is a valid backup and is installed as such), and copies
/// beside a whole live file are leftovers of a finished or never-started
/// restore and are removed.
///
/// Throws when no consistent state can be reached. The caller must then
/// not open the boxes: opening one would create a fresh empty file beside
/// the copies and skip recovery on every later launch. Everything is left
/// untouched so the next launch can retry.
///
/// Returns whether a rollback left this restore's sync marker still to
/// clear. That only happens with [clearSyncMarker] off, for callers that
/// cannot open the marker's box yet; leaving the marker costs a baseline
/// reconciliation, never data.
Future<bool> recoverInterruptedRestore(
  String directoryPath, {
  bool clearSyncMarker = true,
}) async {
  if (await File('$directoryPath/$_restorePendingName').exists()) {
    return _rollbackPendingRestore(
      directoryPath,
      clearSyncMarker: clearSyncMarker,
    );
  }
  for (final boxName in _libraryBoxes) {
    await _recoverLeftoverBox(directoryPath, boxName);
  }
  return false;
}

/// Settles an interrupted restore in both storage locations before the
/// storage migration moves any box file between them.
///
/// Migration renames and replaces live files, so running it first would
/// move a half-restored pair, strand the pending file and copies in the
/// old folder, or let rollback delete the migrated library and install
/// the pre-restore original over it. The old folder is only settled when
/// its boxes are about to move or a pending restore is waiting there, so
/// an unrelated folder is not touched on an ordinary launch. The sync
/// marker is not cleared here: its box may itself be about to move, and
/// opening it now would create it in the new folder before migration.
/// The caller clears it afterwards when no migration happened, and
/// otherwise leaves it for a baseline reconciliation.
Future<bool> recoverInterruptedRestoreBeforeMigration({
  required String oldDir,
  required String newDir,
  required bool migrationNeeded,
}) async {
  var markerClearOwed = await recoverInterruptedRestore(
    newDir,
    clearSyncMarker: false,
  );
  if (oldDir != newDir &&
      (migrationNeeded ||
          await File('$oldDir/$_restorePendingName').exists())) {
    markerClearOwed =
        await recoverInterruptedRestore(oldDir, clearSyncMarker: false) ||
        markerClearOwed;
  }
  return markerClearOwed;
}

/// Rolls every box back to its `.restore.bak` original, then removes the
/// pending file. Idempotent: a crash during rollback leaves the pending
/// file and enough copies for the next launch to roll back again.
Future<bool> _rollbackPendingRestore(
  String directoryPath, {
  bool clearSyncMarker = true,
}) async {
  final pendingFile = File('$directoryPath/$_restorePendingName');
  // A torn or missing pending file reads as '0': clearing the sync
  // marker then only costs a baseline reconciliation.
  final pendingBytes = await pendingFile.exists()
      ? await pendingFile.readAsBytes()
      : const <int>[];
  final markerWasPending =
      pendingBytes.isNotEmpty && pendingBytes.first == 0x31;
  // Check every box can roll back before changing any of them, so a
  // state that cannot be settled is left exactly as found.
  for (final boxName in _libraryBoxes) {
    final liveFile = File('$directoryPath/$boxName.hive');
    final backupFile = File('${liveFile.path}.restore.bak');
    if (await backupFile.exists()) {
      if (!await _isWholeHiveFile(boxName, backupFile)) {
        throw StateError(
          'The original $boxName copy is damaged; the library files '
          'were left untouched.',
        );
      }
    } else if (!await liveFile.exists()) {
      throw StateError(
        'The $boxName file and its original copy are both gone; the '
        'library files were left untouched.',
      );
    }
  }
  for (final boxName in _libraryBoxes.reversed) {
    await restoreFault?.call('rollback:$boxName');
    final liveFile = File('$directoryPath/$boxName.hive');
    final backupFile = File('${liveFile.path}.restore.bak');
    if (await backupFile.exists()) {
      if (await liveFile.exists()) await liveFile.delete();
      await backupFile.rename(liveFile.path);
    }
    await _deleteQuietly(File('${liveFile.path}.restore.tmp'));
  }
  var markerClearOwed = false;
  if (!markerWasPending) {
    if (!clearSyncMarker) {
      markerClearOwed = true;
    } else {
      // Back on the exact original files, the sync baseline still
      // describes the library, so this attempt's marker can go. Failing
      // to clear it only costs a baseline reconciliation, never data,
      // so it must not block startup.
      try {
        await clearStorageRestorePending();
      } catch (e, stackTrace) {
        logger.log(
          'Failed to clear the restore marker after rollback',
          error: e,
          stackTrace: stackTrace,
        );
      }
    }
  }
  if (await pendingFile.exists()) await pendingFile.delete();
  logger.log('Rolled back an interrupted backup restore');
  return markerClearOwed;
}

/// Settles one box left by a build without a pending file.
Future<void> _recoverLeftoverBox(String directoryPath, String boxName) async {
  final liveFile = File('$directoryPath/$boxName.hive');
  final temporaryFile = File('${liveFile.path}.restore.tmp');
  final backupFile = File('${liveFile.path}.restore.bak');
  final liveExists = await liveFile.exists();
  final hasTemporary = await temporaryFile.exists();
  final hasBackup = await backupFile.exists();
  if (!hasTemporary && !hasBackup) return;

  if (liveExists && await liveFile.length() > 0) {
    if (!await _isWholeHiveFile(boxName, liveFile)) {
      // The live file is not whole and the copies beside it may be the
      // only rescue; keep everything and let startup stop.
      throw StateError(
        'The $boxName file is damaged and restore copies are beside it; '
        'nothing was overwritten.',
      );
    }
    // A whole live file with copies beside it: the restore either
    // committed or never started swapping this box, so they are
    // leftovers.
    await _deleteQuietly(temporaryFile);
    await _deleteQuietly(backupFile);
    return;
  }

  // The live file is missing, or the zero-byte file an earlier startup
  // created by opening the missing box.
  if (liveExists && hasTemporary && !hasBackup) {
    // Staging writes the staged copy before the swap renames the live
    // file aside, so this restore never swapped this box and the empty
    // file is the original. Installing the staged copy would mix the
    // pair, so it is a leftover.
    await _deleteQuietly(temporaryFile);
    return;
  }
  if (liveExists && boxName == 'settings' && hasBackup && !hasTemporary) {
    // A zero-byte settings file with only the original beside it is an
    // installed empty backup whose cleanup was interrupted, not a
    // missing box: the original is the leftover. An empty user backup
    // is rejected before any swap, so a zero-byte user file instead
    // recovers its original below.
    await _deleteQuietly(backupFile);
    return;
  }
  // Prefer the staged copy, completing the restore this box was in the
  // middle of; fall back to the original when the staged copy is not a
  // valid backup.
  if (hasTemporary && await _isRecoverableStaged(boxName, temporaryFile)) {
    if (liveExists) await liveFile.delete();
    await temporaryFile.rename(liveFile.path);
    await _deleteQuietly(backupFile);
    logger.log('Recovered $boxName from an interrupted restore (staged)');
    return;
  }
  if (hasBackup && await _isWholeHiveFile(boxName, backupFile)) {
    if (liveExists) await liveFile.delete();
    await backupFile.rename(liveFile.path);
    await _deleteQuietly(temporaryFile);
    logger.log('Recovered $boxName from an interrupted restore (original)');
    return;
  }
  throw StateError(
    'The $boxName file is missing and its restore copies are not valid; '
    'nothing was overwritten.',
  );
}

/// Whether a staged copy is a backup worth installing: held to the same
/// bar as the backup it came from, so an empty user library does not
/// complete, while an empty settings file is a valid backup.
Future<bool> _isRecoverableStaged(String boxName, File candidate) async {
  try {
    final bytes = await candidate.readAsBytes();
    if (bytes.isEmpty) return boxName == 'settings';
    await _decodeHiveBackup(boxName, bytes);
    return true;
  } catch (_) {
    return false;
  }
}

/// Whether a file is a whole Hive file, empty included: the library from
/// before a restore may legitimately hold nothing anymore.
Future<bool> _isWholeHiveFile(String boxName, File candidate) async {
  try {
    final bytes = await candidate.readAsBytes();
    if (bytes.isEmpty) return true;
    await Isolate.run(() => _parseHiveFrames(boxName, bytes));
    return true;
  } catch (_) {
    return false;
  }
}
