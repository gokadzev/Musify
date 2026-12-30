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

import 'dart:convert';
import 'dart:io';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:local_audio_android/local_audio_android.dart';
import 'package:musify/services/io_service.dart';
import 'package:path/path.dart' as p;

/// Prefix that separates device-local tracks from online library entries.
const localSongPrefix = 'local:';

const _storageKey = 'localFiles';
const _linksKey = 'localFileLinks';
const _coverCacheDirName = 'local_file_covers';
const _maxCoverBytes = 8 * 1024 * 1024;

const _audioExtensions = {'mp3', 'm4a', 'aac', 'flac', 'ogg', 'opus', 'wav'};

/// Base temp directory for extracted cover images (falls back to app dir in tests).
String? localFilesCacheDirPath;

typedef LocalAudioSelection = ({
  String source,
  String? name,
  String? mimeType,
  bool persisted,
});

bool isLocalSongId(Object? ytid) =>
    ytid is String && ytid.startsWith(localSongPrefix);

bool isLocalSong(Map? song) => song != null && isLocalSongId(song['ytid']);

bool isLocalContentUri(String? source) =>
    source != null && source.startsWith('content://');

/// Device-only local audio entries stored outside backups and Local Sync.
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

/// Serializes mutations to [localFiles] so concurrent writes do not race.
Future<T> _serialized<T>(Future<T> Function() action) {
  final result = _queue.then((_) => action());
  _queue = result.then<void>((_) {}, onError: (_) {});
  return result;
}

Directory _coverCacheDirectory() => Directory(
  p.join(localFilesCacheDirPath ?? applicationDirPath, _coverCacheDirName),
);

List<String> _pathParts(String path) => path.split(RegExp(r'[\\/]'));

String _normalizeFilePath(String path) => p.normalize(p.absolute(path));

String _sourceKey(String source) {
  if (isLocalContentUri(source)) return source;
  final normalized = _normalizeFilePath(source);
  return Platform.isWindows ? normalized.toLowerCase() : normalized;
}

String _idHashForSource(String source) =>
    sha1.convert(utf8.encode(_sourceKey(source))).toString();

String _coverKeyForId(String id) {
  final raw = id.startsWith(localSongPrefix)
      ? id.substring(localSongPrefix.length)
      : id;
  if (RegExp(r'^[a-f0-9]{40}$').hasMatch(raw)) return raw;
  return sha1.convert(utf8.encode(id)).toString();
}

String _coverPathForKey(String key) =>
    p.join(_coverCacheDirectory().path, '$key.cover');

String? _fileExtensionOf(String nameOrPath) {
  final name = _pathParts(nameOrPath).last;
  final dot = name.lastIndexOf('.');
  if (dot <= 0 || dot >= name.length - 1) return null;
  return name.substring(dot + 1).toLowerCase();
}

String? _audioExtensionOf(String nameOrPath) {
  final extension = _fileExtensionOf(nameOrPath);
  if (extension == null) return null;
  return _audioExtensions.contains(extension) ? extension : null;
}

bool _isSupportedContentSelection(LocalAudioSelection selection) {
  final name = selection.name?.trim() ?? '';
  if (name.isNotEmpty) {
    final extension = _fileExtensionOf(name);
    if (extension != null) {
      return _audioExtensions.contains(extension);
    }
  }
  final mime = selection.mimeType?.trim().toLowerCase() ?? '';
  return mime.startsWith('audio/');
}

String _fallbackTitle(String source, String? name) {
  final candidate = (name != null && name.trim().isNotEmpty)
      ? _pathParts(name.trim()).last
      : isLocalContentUri(source)
      ? (Uri.tryParse(source)?.pathSegments.lastOrNull ?? '')
      : _pathParts(source).last;
  final cleaned = candidate.trim();
  if (cleaned.isEmpty) return 'Audio';
  final dot = cleaned.lastIndexOf('.');
  if (dot > 0) return cleaned.substring(0, dot);
  return cleaned;
}

String? localFileSourcePath(Map file) {
  final saved = file['audioPath'];
  if (saved is! String || saved.isEmpty) return null;
  return saved;
}

String? localFileArtworkPath(Map file) {
  if (file['hasLocalArtwork'] != true) return null;
  final id = file['ytid']?.toString();
  if (id == null || id.isEmpty) return null;
  return _coverPathForKey(_coverKeyForId(id));
}

typedef _LocalMetadata = ({String? title, String? artist, bool hasArtwork});

/// Reads embedded tags and extracts the cover image into temp cache.
Future<_LocalMetadata> _readDesktopMetadata(
  ({String source, String? coverPath}) job,
) async {
  try {
    final metadata = readMetadata(
      File(job.source),
      getImage: job.coverPath != null,
    );
    final title = metadata.title?.trim();
    final artist = metadata.artist?.trim();
    var hasArtwork = false;
    final coverPath = job.coverPath;
    if (coverPath != null) {
      final images = metadata.pictures.where(
        (image) =>
            image.bytes.isNotEmpty && image.bytes.length <= _maxCoverBytes,
      );
      final image =
          images
              .where((image) => image.pictureType == PictureType.coverFront)
              .firstOrNull ??
          images.firstOrNull;
      if (image != null) {
        final cover = File(coverPath);
        final partial = File(
          '$coverPath.$pid-${DateTime.now().microsecondsSinceEpoch}.part',
        );
        try {
          await cover.parent.create(recursive: true);
          await partial.writeAsBytes(image.bytes, flush: true);
          await partial.rename(cover.path);
          hasArtwork = true;
        } catch (_) {
          await _deleteQuietly(partial);
        }
      }
    }
    return (
      title: title == null || title.isEmpty ? null : title,
      artist: artist == null || artist.isEmpty ? null : artist,
      hasArtwork: hasArtwork,
    );
  } catch (_) {
    return (title: null, artist: null, hasArtwork: false);
  }
}

/// Opens the native audio picker (Android SAF or desktop FilePicker).
Future<({List<LocalAudioSelection> selections, int unreadableCount})>
pickLocalAudioFiles() async {
  if (Platform.isAndroid) {
    final picked = await LocalAudioAndroid.pickAudioFiles();
    return (
      selections: [
        for (final file in picked)
          (
            source: file.uri,
            name: file.name,
            mimeType: file.mimeType,
            persisted: file.persisted,
          ),
      ],
      unreadableCount: 0,
    );
  }

  final picked = await FilePicker.pickFiles(type: FileType.audio);
  final selections = <LocalAudioSelection>[];
  var unreadableCount = 0;
  for (final file in picked) {
    final path = file.path;
    if (path == null || path.isEmpty) {
      unreadableCount++;
      continue;
    }
    selections.add((
      source: path,
      name: file.name,
      mimeType: null,
      persisted: true,
    ));
  }
  return (selections: selections, unreadableCount: unreadableCount);
}

/// Adds filesystem audio paths directly by reference without copying.
Future<({int added, int failed})> addLocalFiles(Iterable<String> paths) =>
    addLocalAudioSelections([
      for (final path in paths)
        (source: path, name: null, mimeType: null, persisted: true),
    ]);

/// Adds selected local audio references (paths or Android content URIs).
Future<({int added, int failed})> addLocalAudioSelections(
  Iterable<LocalAudioSelection> selections,
) => _serialized(() async {
  final items = selections.toList(growable: false);
  final List<Map> current;
  try {
    current = localFiles.value.isEmpty ? _readStoredFiles() : localFiles.value;
  } catch (_) {
    return (added: 0, failed: items.length);
  }

  final updated = List<Map>.of(current);
  final existingKeys = <String>{
    for (final file in updated)
      if (localFileSourcePath(file) case final String source)
        _sourceKey(source),
  };
  final existingContentCount = updated
      .where((file) => isLocalContentUri(localFileSourcePath(file)))
      .length;
  final hasNewContentSelection = items.any((item) {
    final raw = item.source.trim();
    return isLocalContentUri(raw) && !existingKeys.contains(_sourceKey(raw));
  });
  int? contentLimit;
  if (hasNewContentSelection) {
    try {
      contentLimit = (await LocalAudioAndroid.getPersistedGrantQuota())?.limit;
    } catch (_) {
      contentLimit = null;
    }
  }

  final added = <Map>[];
  final createdCovers = <String>[];
  final persistedNewUris = <String>[];
  var failed = 0;

  for (final selection in items) {
    final rawSource = selection.source.trim();
    if (rawSource.isEmpty) {
      failed++;
      continue;
    }

    final isContent = isLocalContentUri(rawSource);
    final storedSource = isContent ? rawSource : _normalizeFilePath(rawSource);
    final key = _sourceKey(storedSource);

    // Duplicates share the existing grant; skip without releasing it.
    if (existingKeys.contains(key)) continue;

    if (isContent) {
      if (!selection.persisted) {
        failed++;
        continue;
      }
      if (contentLimit != null &&
          existingContentCount + persistedNewUris.length >= contentLimit) {
        await _releaseGrantQuietly(storedSource);
        failed++;
        continue;
      }
      if (!_isSupportedContentSelection(selection)) {
        await _releaseGrantQuietly(storedSource);
        failed++;
        continue;
      }
    } else if (_audioExtensionOf(selection.name ?? rawSource) == null) {
      failed++;
      continue;
    }

    final hash = _idHashForSource(storedSource);
    final id = '$localSongPrefix$hash';
    final coverPath = _coverPathForKey(hash);

    try {
      final _LocalMetadata metadata;
      if (isContent) {
        await _coverCacheDirectory().create(recursive: true);
        final androidMeta = await LocalAudioAndroid.readMetadata(
          storedSource,
          coverPath: coverPath,
        );
        if (androidMeta == null) {
          await _releaseGrantQuietly(storedSource);
          failed++;
          continue;
        }
        metadata = (
          title: androidMeta.title,
          artist: androidMeta.artist,
          hasArtwork: androidMeta.hasArtwork,
        );
      } else {
        final stat = await File(storedSource).stat();
        if (stat.type != FileSystemEntityType.file) {
          failed++;
          continue;
        }
        metadata = await compute(_readDesktopMetadata, (
          source: storedSource,
          coverPath: coverPath,
        ));
      }

      if (metadata.hasArtwork) {
        createdCovers.add(coverPath);
      }
      if (isContent) {
        persistedNewUris.add(storedSource);
      }

      final entry = {
        'id': id,
        'ytid': id,
        'title': metadata.title ?? _fallbackTitle(storedSource, selection.name),
        'artist': metadata.artist ?? '',
        'audioPath': storedSource,
        'hasLocalArtwork': metadata.hasArtwork,
      };
      existingKeys.add(key);
      updated.add(entry);
      added.add(entry);
    } catch (_) {
      await _deleteQuietly(File(coverPath));
      if (isContent) {
        await _releaseGrantQuietly(storedSource);
      }
      failed++;
    }
  }

  if (added.isNotEmpty) {
    try {
      await Hive.box('userNoBackup').put(_storageKey, updated);
      localFiles.value = updated;
    } catch (_) {
      for (final path in createdCovers) {
        await _deleteQuietly(File(path));
      }
      for (final uri in persistedNewUris) {
        await _releaseGrantQuietly(uri);
      }
      return (added: 0, failed: failed + added.length);
    }
  }

  return (added: added.length, failed: failed);
});

Map? localFileById(String id) {
  for (final file in localFiles.value) {
    if (file['ytid'] == id) return file;
  }
  return null;
}

Map<String, String> _readLinks() {
  try {
    final raw = Hive.box('userNoBackup').get(_linksKey);
    if (raw is! Map) return {};
    return {
      for (final MapEntry(:key, :value) in raw.entries)
        if (key is String && value is String) key: value,
    };
  } catch (_) {
    return {};
  }
}

/// Returns the local track chosen to play in place of the online song [ytid].
Map? linkedLocalFile(Object? ytid) {
  if (ytid is! String || ytid.isEmpty || isLocalSongId(ytid)) return null;
  final localId = _readLinks()[ytid];
  return localId == null ? null : localFileById(localId);
}

/// Plays the local track [localId] in place of the online song [ytid], for
/// songs that are no longer available. A null [localId] removes the link.
Future<void> setLinkedLocalFile(String ytid, String? localId) =>
    _serialized(() async {
      final links = _readLinks();
      if (localId == null) {
        if (links.remove(ytid) == null) return;
      } else {
        links[ytid] = localId;
      }
      await Hive.box('userNoBackup').put(_linksKey, links);
    });

/// Returns the stored path or content URI for a listed local track.
String? localFileSourceById(String id) {
  final file = localFileById(id);
  return file == null ? null : localFileSourcePath(file);
}

/// Checks whether a referenced local audio source is currently readable.
Future<bool> isLocalFileAvailable(String source) async {
  if (source.isEmpty) return false;
  if (isLocalContentUri(source)) {
    try {
      return await LocalAudioAndroid.canReadUri(source);
    } catch (_) {
      return false;
    }
  }
  try {
    final stat = await File(source).stat();
    return stat.type == FileSystemEntityType.file;
  } catch (_) {
    return false;
  }
}

/// Re-extracts a cached cover image if the OS cleared temp storage.
Future<bool> ensureLocalFileArtwork(Map file) async {
  final coverPath = localFileArtworkPath(file);
  final source = localFileSourcePath(file);
  if (coverPath == null || source == null) return false;
  if (await File(coverPath).exists()) return false;
  if (!await isLocalFileAvailable(source)) return false;

  if (isLocalContentUri(source)) {
    try {
      await _coverCacheDirectory().create(recursive: true);
      final meta = await LocalAudioAndroid.readMetadata(
        source,
        coverPath: coverPath,
      );
      return meta?.hasArtwork ?? false;
    } catch (_) {
      return false;
    }
  }

  final meta = await compute(_readDesktopMetadata, (
    source: source,
    coverPath: coverPath,
  ));
  return meta.hasArtwork;
}

/// Restores any evicted cached covers for listed tracks.
Future<void> refreshLocalFileArtworks() async {
  final snapshot = List<Map>.of(localFiles.value);
  var restoredAny = false;
  for (final file in snapshot) {
    if (await ensureLocalFileArtwork(file)) {
      restoredAny = true;
    }
  }
  if (restoredAny) {
    localFiles.value = List<Map>.of(localFiles.value);
  }
}

/// Removes an entry without touching the original file on the device.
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

  final links = _readLinks();
  final linkCount = links.length;
  links.removeWhere((_, localId) => localId == id);
  if (links.length != linkCount) {
    try {
      await Hive.box('userNoBackup').put(_linksKey, links);
    } catch (_) {
      // A link to a removed track is ignored when resolving playback.
    }
  }

  final keptCovers = {
    for (final file in updated)
      if (localFileArtworkPath(file) case final String cover) cover,
  };
  final keptSources = {
    for (final file in updated)
      if (localFileSourcePath(file) case final String source)
        _sourceKey(source),
  };

  for (final file in removed) {
    final cover = localFileArtworkPath(file);
    if (cover != null && !keptCovers.contains(cover)) {
      await _deleteQuietly(File(cover));
    }
    final source = localFileSourcePath(file);
    if (source != null &&
        isLocalContentUri(source) &&
        !keptSources.contains(_sourceKey(source))) {
      await _releaseGrantQuietly(source);
    }
  }
});

Future<void> _releaseGrantQuietly(String uri) async {
  try {
    await LocalAudioAndroid.releaseUriPermission(uri);
  } catch (_) {
    // Releasing a grant is best-effort.
  }
}

Future<void> _deleteQuietly(File file) async {
  try {
    if (await file.exists()) await file.delete();
  } catch (_) {
    // Cached cover cleanup is best-effort.
  }
}
