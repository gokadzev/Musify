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

  final restoredBoxes = <String>[];
  var replacementStarted = false;
  var restoreMarkerWasPending = false;
  final settings = Hive.box('settings');
  final localSyncSettings = {
    for (final key in _localSyncSettings)
      if (settings.containsKey(key)) key: settings.get(key),
  };
  try {
    // Validate before closing live boxes; recovery must never turn a corrupt
    // backup into an apparently valid empty library.
    for (final boxName in boxNames) {
      if (boxName == 'user' && backupBytes[boxName]!.isEmpty) {
        throw const FormatException('Empty backup: user');
      }
      await validateHiveBackup(boxName, backupBytes[boxName]!);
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

    // Persistent before the first swap: a crash after this point leaves the
    // marker for startup to reconcile, instead of a restored library being
    // synced against the old baseline as deletions. If writing it fails,
    // the restore aborts here, before anything was replaced.
    restoreMarkerWasPending = await markStorageRestorePending();
    for (final boxName in boxNames) {
      replacementStarted = true;
      onStorageChanged?.call(true);
      await _replaceHiveFile(boxPaths[boxName]!, backupBytes[boxName]!);
      restoredBoxes.add(boxName);
      await restoreFault?.call('restored:$boxName');
      logger.log('Restored $boxName');
    }

    // The marker stays until the caller resumes sync and forgets the
    // baseline; a crash before that is reconciled at startup.
    return (message: '${context.l10n!.restoredSuccess}!', success: true);
  } catch (e, stackTrace) {
    logger.log('Restore error', error: e, stackTrace: stackTrace);
    for (final boxName in restoredBoxes.reversed) {
      try {
        await restoreFault?.call('rollback:$boxName');
        await _replaceHiveFile(boxPaths[boxName]!, originalBytes[boxName]!);
      } catch (rollbackError, rollbackStackTrace) {
        logger.log(
          'Failed to roll back $boxName after restore error',
          error: rollbackError,
          stackTrace: rollbackStackTrace,
        );
      }
    }
    if (replacementStarted) {
      var unchanged = true;
      for (final boxName in boxNames) {
        try {
          final actual = await File(boxPaths[boxName]!).readAsBytes();
          final original = originalBytes[boxName]!;
          if (actual.length != original.length) {
            unchanged = false;
            break;
          }
          for (var i = 0; i < actual.length; i++) {
            if (actual[i] != original[i]) {
              unchanged = false;
              break;
            }
          }
          if (!unchanged) break;
        } catch (_) {
          unchanged = false;
          break;
        }
      }
      onStorageChanged?.call(!unchanged);
      // Rolled back to the exact original files: the baseline still
      // describes the library, so this attempt's marker can go. A marker
      // that was already pending, or a library that did change, stays for
      // the resume/startup reconciliation that forgets the baseline.
      if (unchanged && !restoreMarkerWasPending) {
        try {
          await clearStorageRestorePending();
        } catch (clearError, clearStackTrace) {
          logger.log(
            'Failed to clear the restore marker after rollback',
            error: clearError,
            stackTrace: clearStackTrace,
          );
        }
      }
    }
    return (message: '${context.l10n!.restoreError}: $e', success: false);
  } finally {
    for (final boxName in boxNames) {
      try {
        final box = await _openBox(boxName);
        if (boxName == 'settings' && restoredBoxes.contains(boxName)) {
          for (final key in _localSyncSettings) {
            localSyncSettings.containsKey(key)
                ? await box.put(key, localSyncSettings[key])
                : await box.delete(key);
          }
        }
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
) => Isolate.run(() {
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
  if (boxName == 'user' && values.isEmpty) {
    throw const FormatException('Empty backup: user');
  }
  return {
    for (final entry in values.entries)
      if (entry.key is String) entry.key as String: entry.value,
  };
});

Future<void> _replaceHiveFile(String targetPath, Uint8List bytes) async {
  final targetFile = File(targetPath);
  final temporaryFile = File('$targetPath.restore.tmp');
  final backupFile = File('$targetPath.restore.bak');

  await temporaryFile.writeAsBytes(bytes, flush: true);
  if (await backupFile.exists()) await backupFile.delete();

  try {
    if (await targetFile.exists()) await targetFile.rename(backupFile.path);
    await temporaryFile.rename(targetPath);
    if (await backupFile.exists()) await backupFile.delete();
  } catch (_) {
    if (await temporaryFile.exists()) await temporaryFile.delete();
    if (!await targetFile.exists() && await backupFile.exists()) {
      await backupFile.rename(targetPath);
    }
    rethrow;
  }
}
