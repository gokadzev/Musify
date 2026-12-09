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

import 'package:backup_folder/backup_folder.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/constants/version.dart';
import 'package:musify/main.dart' show logger;
import 'package:musify/services/backup/backup_archive.dart';
import 'package:musify/services/listening_stats_service.dart';

/// What a backup holds, and what can be restored separately.
enum BackupCategory { library, history, settings }

/// The boxes a backup holds. Everything else stays out on purpose: the cache,
/// and userNoBackup with this device's downloads list, Local Sync identity
/// and pairing secrets, and account sessions.
const backedUpBoxes = ['user', 'settings'];

const _historyKeys = {
  'recentlyPlayedSongs',
  'searchHistory',
  ListeningStatsService.storageKey,
};

/// Settings that belong to this device rather than to the library: they are
/// left out of backups and never restored.
const deviceOnlySettings = {
  'localSyncEnabled',
  'localSyncAutomatic',
  'localSyncCategories',
  'localSyncLastSyncedAt',
};

BackupCategory categoryOf(String box, Object? key) {
  if (box == 'settings') return BackupCategory.settings;
  return _historyKeys.contains(key)
      ? BackupCategory.history
      : BackupCategory.library;
}

/// The writes that bring [current] to the [backup]'s state for the chosen
/// [categories]: keys of those categories missing from the backup are
/// removed, the others are left alone.
@visibleForTesting
Map<String, ({Map<dynamic, dynamic> puts, List<dynamic> deletes})> planRestore(
  Map<String, Map<dynamic, dynamic>> backup,
  Map<String, Map<dynamic, dynamic>> current,
  Set<BackupCategory> categories,
) {
  bool wanted(String box, Object? key) =>
      categories.contains(categoryOf(box, key)) &&
      !(box == 'settings' && deviceOnlySettings.contains(key));
  return {
    for (final box in backedUpBoxes)
      if (backup.containsKey(box))
        box: (
          puts: {
            for (final MapEntry(:key, :value) in backup[box]!.entries)
              if (wanted(box, key)) key: value,
          },
          deletes: [
            for (final key in current[box]?.keys ?? const [])
              if (wanted(box, key) && !backup[box]!.containsKey(key)) key,
          ],
        ),
  };
}

enum BackupFrequency {
  daily(Duration(days: 1)),
  weekly(Duration(days: 7));

  const BackupFrequency(this.interval);
  final Duration interval;
}

const backupKeepChoices = [3, 7, 14, 30];

/// A backup file found in the backup folder.
typedef StoredBackup = BackupFolderFile;

class AutoBackupState {
  const AutoBackupState({
    this.enabled = false,
    this.folder,
    this.folderName,
    this.frequency = BackupFrequency.daily,
    this.keep = 7,
    this.encrypted = false,
    this.lastSuccess,
    this.lastError,
    this.running = false,
  });

  final bool enabled;

  /// A tree URI on Android, a directory path on desktop.
  final String? folder;
  final String? folderName;
  final BackupFrequency frequency;
  final int keep;
  final bool encrypted;
  final DateTime? lastSuccess;
  final String? lastError;
  final bool running;
}

/// Writes one backup file into a folder the user picked, on a schedule, and
/// keeps the latest few. It runs inside the app (at start, when the app comes
/// back and every hour while it runs) rather than as an OS background job:
/// Hive boxes must not be written from two isolates, and with nothing new
/// played or liked there is nothing new to back up either.
class AutoBackupService {
  AutoBackupService._();
  static final instance = AutoBackupService._();

  static const _prefix = 'autoBackup';
  static const filePrefix = 'musify-backup-';
  static const _retryAfterFailure = Duration(hours: 1);

  final state = ValueNotifier(const AutoBackupState());

  /// Set when a scheduled backup fails, for the app to tell the user once.
  final failures = ValueNotifier<String?>(null);

  Timer? _timer;
  Timer? _firstRun;
  DateTime? _lastAttempt;

  Box get _store => Hive.box('userNoBackup');

  T? _get<T>(String name) {
    final value = _store.get('$_prefix.$name');
    return value is T ? value : null;
  }

  Future<void> _put(String name, Object? value) => value == null
      ? _store.delete('$_prefix.$name')
      : _store.put('$_prefix.$name', value);

  void _publish({bool running = false}) {
    final folder = _get<Map>('folder');
    state.value = AutoBackupState(
      enabled: _get<bool>('enabled') ?? false,
      folder: folder?['uri'] as String?,
      folderName: folder?['name'] as String?,
      frequency:
          BackupFrequency.values.asNameMap()[_get<String>('frequency')] ??
          BackupFrequency.daily,
      keep: _get<int>('keep') ?? 7,
      encrypted: _get<Map>('key') != null,
      lastSuccess: DateTime.tryParse(_get<String>('lastSuccess') ?? ''),
      lastError: _get<String>('lastError'),
      running: running,
    );
  }

  void initialise() {
    _publish();
    stop();
    _timer = Timer.periodic(const Duration(hours: 1), (_) => runIfDue());
    // Leave the first minute to startup work and playback.
    _firstRun = Timer(const Duration(minutes: 1), runIfDue);
  }

  void stop() {
    _timer?.cancel();
    _firstRun?.cancel();
  }

  Future<void> setEnabled(bool enabled) async {
    await _put('enabled', enabled);
    _publish();
    if (enabled) unawaited(runIfDue());
  }

  Future<void> setFrequency(BackupFrequency frequency) async {
    await _put('frequency', frequency.name);
    _publish();
  }

  Future<void> setKeep(int keep) async {
    await _put('keep', keep);
    _publish();
  }

  /// Turns encryption on with [password], or off when it is null. Only a
  /// derived key is stored, in a box that is itself never backed up.
  Future<void> setPassword(String? password) async {
    await _put(
      'key',
      password == null ? null : (await BackupKey.derive(password)).toJson(),
    );
    _publish();
  }

  /// Opens the system folder picker. False when the user backed out.
  Future<bool> pickFolder() async {
    final ({String uri, String name})? folder;
    if (Platform.isAndroid) {
      folder = await BackupFolderAndroid.pick();
    } else {
      final path = (await FilePicker.pickDirectory())?.toFilePath();
      folder = path == null
          ? null
          : (uri: path, name: path.split(Platform.pathSeparator).last);
    }
    if (folder == null) return false;
    final previous = state.value.folder;
    if (Platform.isAndroid && previous != null && previous != folder.uri) {
      unawaited(BackupFolderAndroid.release(previous));
    }
    await _put('folder', {'uri': folder.uri, 'name': folder.name});
    await _put('lastError', null);
    _publish();
    return true;
  }

  Future<void> runIfDue() async {
    final current = state.value;
    if (!current.enabled || current.folder == null || current.running) return;
    final now = DateTime.now();
    final last = current.lastSuccess;
    if (last != null && now.difference(last) < current.frequency.interval) {
      return;
    }
    final attempt = _lastAttempt;
    if (attempt != null && now.difference(attempt) < _retryAfterFailure) {
      return;
    }
    final error = await backUpNow();
    if (error != null) failures.value = error;
  }

  /// Writes a backup now. Returns the error, or null on success.
  Future<String?> backUpNow() async {
    final current = state.value;
    final folder = current.folder;
    if (folder == null || current.running) return null;
    _lastAttempt = DateTime.now();
    _publish(running: true);
    try {
      final key = _get<Map>('key');
      final bytes = await encodeBackup(
        snapshot(),
        appVersion: appVersion,
        key: key == null ? null : BackupKey.fromJson(key),
      );
      final name = backupFileName(DateTime.now());
      await _write(folder, name, bytes);
      await _prune(folder, current.keep);
      await _put('lastSuccess', DateTime.now().toIso8601String());
      await _put('lastError', null);
      return null;
    } catch (e, stackTrace) {
      logger.log('Automatic backup failed', error: e, stackTrace: stackTrace);
      final message = e is PlatformException ? e.message ?? e.code : '$e';
      await _put('lastError', message);
      return message;
    } finally {
      _publish();
    }
  }

  /// The boxes' contents now, without this device's own settings.
  Map<String, Map<dynamic, dynamic>> snapshot() => {
    for (final name in backedUpBoxes)
      name: Map.of(Hive.box(name).toMap())
        ..removeWhere(
          (key, _) => name == 'settings' && deviceOnlySettings.contains(key),
        ),
  };

  static String backupFileName(DateTime time) {
    String two(int value) => value.toString().padLeft(2, '0');
    return '$filePrefix${time.year}${two(time.month)}${two(time.day)}-'
        '${two(time.hour)}${two(time.minute)}${two(time.second)}'
        '.$backupFileExtension';
  }

  /// The backups in the folder, newest first.
  Future<List<StoredBackup>> listBackups() async {
    final folder = state.value.folder;
    if (folder == null) return [];
    final files = Platform.isAndroid
        ? await BackupFolderAndroid.list(folder)
        : [
            for (final entity in Directory(folder).listSync())
              if (entity is File)
                BackupFolderFile(
                  entity.path,
                  entity.uri.pathSegments.last,
                  entity.lastModifiedSync(),
                ),
          ];
    return files
        .where(
          (file) =>
              file.name.startsWith(filePrefix) &&
              file.name.endsWith('.$backupFileExtension'),
        )
        .toList()
      // The name holds the time, so it sorts the same on every provider.
      ..sort((a, b) => b.name.compareTo(a.name));
  }

  Future<Uint8List> readBackup(StoredBackup backup) => Platform.isAndroid
      ? BackupFolderAndroid.read(backup.id)
      : File(backup.id).readAsBytes();

  Future<void> _write(String folder, String name, Uint8List bytes) async {
    if (Platform.isAndroid) {
      return BackupFolderAndroid.write(folder, name, bytes);
    }
    // Write next to the target first so a crash never leaves half a backup.
    final partial = File('$folder${Platform.pathSeparator}$name.partial');
    await partial.writeAsBytes(bytes, flush: true);
    await partial.rename('$folder${Platform.pathSeparator}$name');
  }

  Future<void> _prune(String folder, int keep) async {
    final backups = await listBackups();
    for (final old in backups.skip(keep)) {
      try {
        Platform.isAndroid
            ? await BackupFolderAndroid.delete(old.id)
            : await File(old.id).delete();
      } catch (e, stackTrace) {
        logger.log(
          'Could not delete old backup ${old.name}',
          error: e,
          stackTrace: stackTrace,
        );
      }
    }
  }

  /// Applies the chosen [categories] of [backup] to the live boxes.
  Future<void> restore(
    Map<String, Map<dynamic, dynamic>> backup,
    Set<BackupCategory> categories,
  ) async {
    final plan = planRestore(backup, snapshot(), categories);
    for (final MapEntry(key: name, value: changes) in plan.entries) {
      final box = Hive.box(name);
      await box.deleteAll(changes.deletes);
      await box.putAll(changes.puts);
      await box.flush();
    }
  }
}
