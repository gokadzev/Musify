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

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/services/io_service.dart';
import 'package:path/path.dart' as p;

/// Audio files kept on this device and played from it. They stay apart from
/// the online library on purpose: no downloads, playlists, likes, recap,
/// history, backups or Local Sync reach them, and the player never looks them
/// up online. Their ids start with [localSongPrefix], which is how the rest of
/// the app tells them apart.
///
/// Each file is copied into the app's own storage when it is added. The
/// picker's paths point at its temporary cache, which Android may clear, so
/// the copy is what keeps the song playable.
const localSongPrefix = 'local:';

const _storageKey = 'localFiles';

const _audioExtensions = {'mp3', 'm4a', 'aac', 'flac', 'ogg', 'opus', 'wav'};

bool isLocalSongId(Object? ytid) =>
    ytid is String && ytid.startsWith(localSongPrefix);

bool isLocalSong(Map? song) => song != null && isLocalSongId(song['ytid']);

/// The local files the user added, newest last. Kept in the device-only box,
/// which backups and Local Sync never read.
final localFiles = ValueNotifier<List<Map>>(_load());

List<Map> _readStoredFiles() {
  final raw = Hive.box('userNoBackup').get(_storageKey);
  if (raw == null) return [];
  if (raw is! List || raw.any((item) => item is! Map)) {
    throw const FormatException('Invalid local files list');
  }
  return List<Map>.from(raw);
}

List<Map> _load() {
  try {
    return _readStoredFiles();
  } catch (_) {
    return [];
  }
}

Future<void> _queue = Future.value();

/// Runs [action] after every earlier change to the list. Adding, removing and
/// the startup cleanup all read and then write the list, so they run one at a
/// time: none can overwrite what another just saved.
Future<T> _serialized<T>(Future<T> Function() action) {
  final result = _queue.then((_) => action());
  _queue = result.then<void>((_) {}, onError: (_) {});
  return result;
}

Directory _storageDirectory() =>
    Directory(p.join(applicationDirPath, localFilesDirName));

String _pathKey(String path) {
  final normalized = p.normalize(p.absolute(path));
  return Platform.isWindows ? normalized.toLowerCase() : normalized;
}

/// Whether [path] is one of our copies, which are ours to delete.
bool _isKeptCopy(String path) =>
    p.dirname(_pathKey(path)) == _pathKey(_storageDirectory().path);

List<String> _pathParts(String path) => path.split(RegExp(r'[\\/]'));

String? _audioExtensionOf(String path) {
  final name = _pathParts(path).last;
  final dot = name.lastIndexOf('.');
  if (dot <= 0 || dot >= name.length - 1) return null;
  final extension = name.substring(dot + 1).toLowerCase();
  return _audioExtensions.contains(extension) ? extension : null;
}

final _copyName = RegExp(r'^[a-f0-9]{40}\.[a-z0-9]+$');

String? _audioPath(Map file) {
  final saved = file['audioPath'];
  if (saved is! String || saved.isEmpty) return null;
  if (_isKeptCopy(saved)) return saved;
  final parts = _pathParts(saved);
  final name = parts.last;
  if (parts.length >= 2 &&
      parts[parts.length - 2] == localFilesDirName &&
      _copyName.hasMatch(name)) {
    // The app's data directory can change, for example after a container move.
    return p.join(_storageDirectory().path, name);
  }
  return saved;
}

String _coverPath(String audioPath) => '$audioPath.cover';

String? localFileArtworkPath(Map file) {
  final path = _audioPath(file);
  return path != null && file['hasLocalArtwork'] == true
      ? _coverPath(path)
      : null;
}

/// What makes two entries the same song: the content digest they were stored
/// with. Entries from earlier builds have none, so their id stands in.
String _digestKey(Map file) => (file['digest'] ?? file['ytid']).toString();

typedef _StagedCopy = ({String partial, String digest});

/// Hashes the same chunks written to the staged copy. Both disk I/O and hashing
/// run on a worker so a large import does not compete with rendering.
Future<_StagedCopy> _stageCopy(({String source, String directory}) job) async {
  final source = File(job.source);
  final before = await source.stat();
  if (before.type != FileSystemEntityType.file) {
    throw const FileSystemException('Selected audio is unavailable');
  }
  final partial = File(
    p.join(
      job.directory,
      'import-$pid-${DateTime.now().microsecondsSinceEpoch}.part',
    ),
  );
  try {
    final output = partial.openSync(mode: FileMode.write);
    var length = 0;
    final Digest digest;
    try {
      digest = await sha1
          .bind(
            source.openRead().map((bytes) {
              output.writeFromSync(bytes);
              length += bytes.length;
              return bytes;
            }),
          )
          .first;
      output.flushSync();
    } finally {
      output.closeSync();
    }

    final after = await source.stat();
    if (length != before.size ||
        length != after.size ||
        before.modified != after.modified) {
      throw const FileSystemException('Selected audio changed during import');
    }
    return (partial: partial.path, digest: digest.toString());
  } catch (_) {
    await _deleteQuietly(partial);
    rethrow;
  }
}

Future<_StagedCopy> _stageLocalCopy(String source) async {
  final directory = await _storageDirectory().create(recursive: true);
  return compute(_stageCopy, (source: source, directory: directory.path));
}

Future<String> _finishCopy(_StagedCopy staged, String extension) async {
  final target = p.join(
    _storageDirectory().path,
    '${staged.digest}.$extension',
  );
  await File(staged.partial).rename(target);
  return target;
}

/// Embedded covers are optional: unsupported or damaged tags leave the track
/// playable with the default artwork.
Future<bool> _extractCover(String path) async {
  final cover = File(_coverPath(path));
  final partial = File('${cover.path}.part');
  try {
    final images = readMetadata(File(path), getImage: true).pictures.where(
      (image) =>
          image.bytes.isNotEmpty && image.bytes.length <= 8 * 1024 * 1024,
    );
    final image =
        images
            .where((image) => image.pictureType == PictureType.coverFront)
            .firstOrNull ??
        images.firstOrNull;
    if (image == null) return false;
    await partial.writeAsBytes(image.bytes, flush: true);
    await partial.rename(cover.path);
    return true;
  } catch (_) {
    await _deleteQuietly(partial);
    return false;
  }
}

/// Imports new audio and repairs missing copies when the same content is
/// picked again. Repaired entries retain their id and position in the list.
Future<({int added, int failed})> addLocalFiles(
  Iterable<String> paths,
) => _serialized(() async {
  final List<Map> current;
  try {
    current = localFiles.value.isEmpty ? _readStoredFiles() : localFiles.value;
  } catch (_) {
    return (added: 0, failed: paths.length);
  }
  final updated = List<Map>.of(current);
  final byDigest = {
    for (var index = 0; index < updated.length; index++)
      _digestKey(updated[index]): index,
  };
  var added = 0;
  var failed = 0;
  for (final path in paths) {
    final extension = _audioExtensionOf(path);
    if (extension == null) {
      failed++;
      continue;
    }
    _StagedCopy? staged;
    try {
      staged = await _stageLocalCopy(path);
      final key = staged.digest;
      final index = byDigest[key];
      final existing = index == null ? null : updated[index];
      final existingPath = existing == null ? null : _audioPath(existing);
      if (existingPath != null && await File(existingPath).exists()) continue;

      final copy = await _finishCopy(staged, extension);
      final name = _pathParts(path).last;
      final id = '$localSongPrefix$key';
      final entry = {
        'id': id,
        'ytid': id,
        'digest': key,
        'title': name.substring(0, name.lastIndexOf('.')),
        'artist': '',
        ...?existing,
        'audioPath': copy,
        'hasLocalArtwork': await compute(_extractCover, copy),
      };
      if (index == null) {
        byDigest[key] = updated.length;
        updated.add(entry);
      } else {
        updated[index] = entry;
      }
      added++;
    } catch (_) {
      failed++;
    } finally {
      if (staged != null) await _deleteQuietly(File(staged.partial));
    }
  }
  if (added > 0) {
    try {
      await Hive.box('userNoBackup').put(_storageKey, updated);
      localFiles.value = updated;
    } catch (_) {
      return (added: 0, failed: failed + added);
    }
  }
  return (added: added, failed: failed);
});

Map? localFileById(String id) {
  for (final file in localFiles.value) {
    final aliases = file['aliases'];
    if (file['ytid'] == id || (aliases is List && aliases.contains(id))) {
      return file;
    }
  }
  return null;
}

/// The current copy for a listed track, including ids saved in older queues.
String? localFileCopyPath(String id) {
  final file = localFileById(id);
  return file == null ? null : _audioPath(file);
}

/// Extracts covers for files imported before the app stored artwork.
Future<void> loadLocalFileArtwork() => _serialized(() async {
  final snapshot = localFiles.value;
  final updated = List<Map>.of(snapshot);
  var changed = false;
  for (var index = 0; index < snapshot.length; index++) {
    final file = snapshot[index];
    if (file.containsKey('hasLocalArtwork')) continue;
    final path = _audioPath(file);
    if (path == null || !_isKeptCopy(path) || !await File(path).exists())
      continue;
    updated[index] = {
      ...file,
      'hasLocalArtwork': await compute(_extractCover, path),
    };
    changed = true;
  }
  if (changed) {
    await Hive.box('userNoBackup').put(_storageKey, updated);
    localFiles.value = updated;
  }
});

/// Finishes what a removal or an import left behind: the copies a removal
/// could not delete (Windows keeps a playing file open) and the temporary
/// files of an interrupted copy. A finished copy is never deleted just
/// because the list does not name it, so a list that was lost or could not be
/// read costs the user no file.
Future<void> removeLocalFileLeftovers() => _serialized(() async {
  final List<Map> stored;
  try {
    stored = _readStoredFiles();
  } catch (_) {
    return;
  }
  final box = Hive.box('userNoBackup');
  if (box.get(_pendingKey) != null) {
    final listed = _ownedCopyKeys(stored);
    final stillPending = <String>[];
    for (final path in _pendingDeletes()) {
      if (!_isKeptCopy(path) || listed.contains(_pathKey(path))) continue;
      await _deleteQuietly(File(path));
      if (await File(path).exists()) stillPending.add(path);
    }
    await _savePendingDeletes(stillPending);
  }
  final directory = _storageDirectory();
  if (!await directory.exists()) return;
  await for (final entity in directory.list(followLinks: false)) {
    if (entity is File && entity.path.endsWith('.part')) {
      await _deleteQuietly(entity);
    }
  }
});

const _pendingKey = 'localFilesPendingDelete';

List<String> _pendingDeletes() {
  try {
    final raw = Hive.box('userNoBackup').get(_pendingKey);
    if (raw is List)
      return [
        for (final path in raw)
          if (path is String) path,
      ];
  } catch (_) {
    // A broken note means nothing is pending.
  }
  return const [];
}

Future<void> _savePendingDeletes(List<String> paths) async {
  try {
    final box = Hive.box('userNoBackup');
    if (paths.isEmpty) {
      await box.delete(_pendingKey);
    } else {
      await box.put(_pendingKey, paths);
    }
  } catch (_) {
    // The next start tries again from what is on disk.
  }
}

Set<String> _ownedCopyKeys(Iterable<Map> files) => {
  for (final file in files)
    if (_audioPath(file) case final String path when _isKeptCopy(path)) ...[
      _pathKey(path),
      _pathKey(_coverPath(path)),
    ],
};

/// Takes a file out of the list. Its copy in the app's storage is deleted;
/// the original file the user picked is left alone.
Future<void> removeLocalFile(String id) => _serialized(() async {
  final removed = [
    for (final file in localFiles.value)
      if (file['ytid'] == id) file,
  ];
  if (removed.isEmpty) return;
  final updated = [
    for (final file in localFiles.value)
      if (file['ytid'] != id) file,
  ];
  try {
    await Hive.box('userNoBackup').put(_storageKey, updated);
    localFiles.value = updated;
  } catch (_) {
    return;
  }
  final kept = _ownedCopyKeys(updated);
  for (final file in removed) {
    final path = _audioPath(file);
    if (path != null && _isKeptCopy(path) && !kept.contains(_pathKey(path))) {
      for (final target in [path, _coverPath(path)]) {
        await _deleteQuietly(File(target));
        if (await File(target).exists()) {
          await _savePendingDeletes({..._pendingDeletes(), target}.toList());
        }
      }
    }
  }
});

Future<void> _deleteQuietly(File file) async {
  try {
    if (await file.exists()) await file.delete();
  } catch (_) {
    // A copy that cannot be deleted is harmless: it is not listed any more.
  }
}
