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

import 'package:flutter/foundation.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/main.dart' show logger;
import 'package:musify/services/io_service.dart';

/// Up to 10.6.x the boxes lived directly in the documents folder; since 10.7.0
/// they live in its Musify subfolder. 10.7.2 dropped the move, so anyone who
/// updated from 10.6.x or older straight to 10.7.2+ opened an empty app while
/// the library, settings and downloads were still in the old folder.
const _legacyBoxes = ['settings', 'user', 'userNoBackup'];
const _markerName = '.storage_migrated';

/// Brings a library left in [oldDir] by an old version into [newDir]. Runs
/// after `Hive.init(newDir)` and before the boxes are opened, once per install.
Future<void> recoverLegacyStorage({
  required String oldDir,
  required String newDir,
}) async {
  final marker = File('$newDir/$_markerName');
  if (oldDir == newDir || await marker.exists()) return;

  for (final name in _legacyBoxes) {
    // Hive stores box files under the lower-cased name.
    final fileName = '${name.toLowerCase()}.hive';
    final source = File('$oldDir/$fileName');
    try {
      if (!await source.exists()) continue;
      final target = File('$newDir/$fileName');
      if (!await target.exists()) {
        await _moveFile(source, target);
        continue;
      }
      // The new folder already has a box, created when the newer version
      // first started: combine both instead of letting one hide the other.
      final legacyName = 'legacy_${name.toLowerCase()}';
      await _moveFile(source, File('$newDir/$legacyName.hive'));
      final legacy = await Hive.openBox(legacyName);
      final current = await Hive.openBox(name);
      await current.putAll(
        mergeLegacyBox(Map.of(legacy.toMap()), Map.of(current.toMap())),
      );
      await current.close();
      await legacy.deleteFromDisk();
    } catch (e, stackTrace) {
      logger.log(
        'Legacy storage: could not recover $fileName',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  final offline = await Hive.openBox('userNoBackup');
  final songs = offline.get('offlineSongs');
  if (songs is List && songs.isNotEmpty) {
    await offline.put('offlineSongs', await _relocateOfflineFiles(songs));
  }
  await offline.close();
  await marker.writeAsString(DateTime.now().toIso8601String());
}

/// Keys missing on one side are taken from the other. Lists are combined
/// (current entries first, as lists keep the newest entries first) and maps
/// merged; for anything else the value chosen in the newer version wins.
@visibleForTesting
Map<dynamic, dynamic> mergeLegacyBox(
  Map<dynamic, dynamic> legacy,
  Map<dynamic, dynamic> current,
) {
  final merged = Map<dynamic, dynamic>.of(legacy);
  current.forEach((key, value) {
    final old = legacy[key];
    if (value is List && old is List) {
      final seen = value.map(_identity).toSet();
      merged[key] = [...value, ...old.where((e) => seen.add(_identity(e)))];
    } else if (value is Map && old is Map) {
      merged[key] = {...old, ...value};
    } else {
      merged[key] = value;
    }
  });
  return merged;
}

Object? _identity(Object? entry) =>
    entry is Map && entry['ytid'] != null ? entry['ytid'] : entry.toString();

/// Moves each offline song's files next to the new boxes and rewrites the
/// absolute paths stored in its entry. Only files that Musify recorded are
/// touched, which matters on desktop where the old folder is the user's
/// whole Documents directory.
Future<List> _relocateOfflineFiles(List songs) async {
  final updated = [];
  for (final item in songs) {
    if (item is Map && (item['ytid']?.toString() ?? '').isNotEmpty) {
      final song = Map<dynamic, dynamic>.of(item);
      final ytid = song['ytid'].toString();
      await _relocate(song, 'audioPath', FilePaths.getAudioPath(ytid));
      await _relocate(song, 'artworkPath', FilePaths.getArtworkPath(ytid));
      updated.add(song);
    } else {
      updated.add(item);
    }
  }
  return updated;
}

Future<void> _relocate(Map song, String key, String target) async {
  final current = song[key]?.toString();
  if (current == null || current.isEmpty || current == target) return;
  try {
    final destination = File(target);
    if (!await destination.exists()) {
      final source = File(current);
      if (!await source.exists()) return;
      await destination.parent.create(recursive: true);
      await _moveFile(source, destination);
    }
    song[key] = target;
  } catch (e, stackTrace) {
    logger.log(
      'Legacy storage: could not move $current',
      error: e,
      stackTrace: stackTrace,
    );
  }
}

Future<void> _moveFile(File source, File target) async {
  try {
    await source.rename(target.path);
  } on FileSystemException {
    await source.copy(target.path);
    await source.delete();
  }
}
