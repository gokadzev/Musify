// ignore_for_file: depend_on_referenced_packages

import 'dart:io';

import 'package:hive_ce/hive_ce.dart';
import 'package:musify/main.dart' show logger;
import 'package:musify/services/io_service.dart';
import 'package:path/path.dart' as p;

/// Names passed to Hive.openBox. Verify with: grep -rn "openBox(" lib
const _boxNames = ['settings', 'user', 'userNoBackup', 'cache'];
const _markerName = '.storage_migrated';

Future<bool> needsStorageMigration({
  required String oldDir,
  required String newDir,
}) async {
  if (p.equals(oldDir, newDir)) return false;
  if (!await File(p.join(newDir, _markerName)).exists()) return true;

  for (final name in _boxNames) {
    final fileName = '${name.toLowerCase()}.hive';
    if (await File(p.join(oldDir, fileName)).exists()) return true;
  }
  return false;
}

/// Step 1: run BEFORE Hive.init. Moves the box files from the old folder.
Future<void> migrateLegacyBoxFiles({
  required String oldDir,
  required String newDir,
}) async {
  if (!await needsStorageMigration(oldDir: oldDir, newDir: newDir)) return;
  final marker = File(p.join(newDir, _markerName));
  if (await marker.exists()) await marker.delete();
  await Directory(newDir).create(recursive: true);

  for (final name in _boxNames) {
    // Hive stores box files under the lower-cased name.
    final fileName = '${name.toLowerCase()}.hive';
    final source = File(p.join(oldDir, fileName));
    final target = File(p.join(newDir, fileName));
    try {
      if (!await source.exists()) continue;
      File? backup;
      if (await target.exists()) {
        backup = await _moveExistingTarget(target);
        logger.log(
          'Storage migration: preserved existing $fileName at ${backup.path}',
        );
      }
      try {
        await _moveFile(source, target);
      } catch (_) {
        if (backup != null && !await target.exists()) {
          await backup.rename(target.path);
        }
        rethrow;
      }
    } catch (e, stackTrace) {
      logger.log(
        'Storage migration: could not move $fileName',
        error: e,
        stackTrace: stackTrace,
      );
      Error.throwWithStackTrace(e, stackTrace);
    }
  }
}

/// Step 2: run AFTER the boxes are open. Moves each offline song's files to
/// the new location and rewrites the absolute paths stored in the entry.
/// Only files that Musify recorded are touched, which matters on desktop
/// where the old folder is the user's whole Documents directory.
Future<void> migrateOfflineSongFiles() async {
  final box = Hive.box('userNoBackup');
  final raw = box.get('offlineSongs');
  if (raw is! List || raw.isEmpty) return;

  var changed = false;
  final updated = <dynamic>[];
  for (final item in raw) {
    if (item is! Map) {
      updated.add(item);
      continue;
    }
    final song = Map<String, dynamic>.from(item);
    final ytid = song['ytid']?.toString() ?? '';
    if (ytid.isNotEmpty) {
      changed |= await _relocate(
        song,
        'audioPath',
        FilePaths.getAudioPath(ytid),
      );
      changed |= await _relocate(
        song,
        'artworkPath',
        FilePaths.getArtworkPath(ytid),
      );
    }
    updated.add(song);
  }
  if (changed) await box.put('offlineSongs', updated);
}

Future<void> markStorageMigrated(String newDir) =>
    File(p.join(newDir, _markerName))
        .writeAsString(DateTime.now().toIso8601String());

Future<bool> _relocate(
  Map<String, dynamic> song,
  String key,
  String target,
) async {
  final current = song[key]?.toString();
  if (current == null || current.isEmpty || p.equals(current, target)) {
    return false;
  }
  try {
    final destination = File(target);
    if (await destination.exists()) {
      song[key] = target; // already moved by an earlier, interrupted run
      return true;
    }
    final source = File(current);
    if (!await source.exists()) return false; // nothing to recover
    await destination.parent.create(recursive: true);
    await _moveFile(source, destination);
    song[key] = target;
    return true;
  } catch (e, stackTrace) {
    logger.log(
      'Storage migration: could not move $current',
      error: e,
      stackTrace: stackTrace,
    );
    Error.throwWithStackTrace(e, stackTrace);
  }
}

Future<File> _moveExistingTarget(File target) async {
  final basePath = '${target.path}.pre-migration';
  var backupPath = basePath;
  var suffix = 1;
  while (await File(backupPath).exists()) {
    backupPath = '$basePath.$suffix';
    suffix++;
  }
  return target.rename(backupPath);
}

Future<void> _moveFile(File source, File target) async {
  try {
    await source.rename(target.path);
  } on FileSystemException {
    await source.copy(target.path);
    await source.delete();
  }
}
