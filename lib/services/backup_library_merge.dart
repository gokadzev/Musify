import 'package:musify/services/local_sync/sync_data.dart';

const backupLibraryKeys = [
  'likedSongs',
  'playlists',
  'likedPlaylists',
  'customPlaylists',
  'playlistFolders',
  'pinnedPlaylistIds',
];

const _deviceOnlyKeys = {
  'audioPath',
  'artworkPath',
  'artWorkPath',
  'filePath',
  'downloadPath',
  'localPath',
  'path',
  'downloadedAt',
  'isOffline',
  'hasLocalArtwork',
};

Object? _portable(Object? value) {
  if (value is Map) {
    return {
      for (final entry in value.entries)
        if (!_deviceOnlyKeys.contains(entry.key))
          entry.key: _portable(entry.value),
    };
  }
  if (value is List) return value.map(_portable).toList();
  return value;
}

String? _id(Object? item, String key) {
  final id = item is Map ? item[key]?.toString() : null;
  return id == null || id.isEmpty ? null : id;
}

List<dynamic> _list(Object? value, String key) {
  if (value == null) return [];
  if (value is! List) throw FormatException('Invalid $key in backup library');
  return List<dynamic>.from(value);
}

List<dynamic> _mergeSongs(Object? current, Object? incoming) {
  final result = _list(current, 'songs');
  final ids = result.map((song) => _id(song, 'ytid')).nonNulls.toSet();
  for (final song in _list(incoming, 'songs')) {
    if (song is! Map) throw const FormatException('Invalid song in backup');
    final id = _id(song, 'ytid');
    final portableSong = _portable(song);
    if (id == null
        ? !result.any((existing) => sameSyncValue(existing, portableSong))
        : ids.add(id)) {
      result.add(portableSong);
    }
  }
  return result;
}

List<dynamic> _mergeIds(Object? current, Object? incoming, String key) {
  final result = _list(current, key);
  final seen = result.toSet();
  for (final item in _list(incoming, key)) {
    if (item is! String) throw FormatException('Invalid $key in backup');
    if (seen.add(item)) result.add(item);
  }
  return result;
}

/// Adds backup favourites and playlists without overwriting local entries.
Map<String, dynamic> mergeBackupLibrary(
  Map<String, dynamic> current,
  Map<String, dynamic> incoming,
) {
  final result = <String, dynamic>{
    'likedSongs': _mergeSongs(current['likedSongs'], incoming['likedSongs']),
    for (final key in ['playlists', 'pinnedPlaylistIds'])
      key: _mergeIds(current[key], incoming[key], key),
  };

  final custom = _list(current['customPlaylists'], 'customPlaylists');
  final folders = _list(current['playlistFolders'], 'playlistFolders').map((
    folder,
  ) {
    if (folder is! Map) {
      throw const FormatException('Invalid local playlist folder');
    }
    return {
      ...folder,
      'playlists': _list(folder['playlists'], 'folder playlists'),
    };
  }).toList();
  final liked = _list(current['likedPlaylists'], 'likedPlaylists');

  void mergePlaylist(List<dynamic> destination, Map incomingPlaylist) {
    final id = _id(incomingPlaylist, 'ytid');
    if (id == null) {
      throw const FormatException('Backup playlist is missing an ID');
    }
    final collections = [
      custom,
      for (final folder in folders) folder['playlists'] as List<dynamic>,
    ];
    for (final collection in collections) {
      final index = collection.indexWhere((item) => _id(item, 'ytid') == id);
      if (index >= 0) {
        final existing = collection[index] as Map;
        collection[index] = {
          ...existing,
          'list': _mergeSongs(existing['list'], incomingPlaylist['list']),
        };
        return;
      }
    }
    destination.add({
      ..._portable(incomingPlaylist) as Map,
      'list': _mergeSongs(null, incomingPlaylist['list']),
    });
  }

  for (final item in _list(incoming['customPlaylists'], 'customPlaylists')) {
    if (item is! Map) throw const FormatException('Invalid backup playlist');
    mergePlaylist(custom, item);
  }
  for (final item in _list(incoming['playlistFolders'], 'playlistFolders')) {
    if (item is! Map) throw const FormatException('Invalid backup folder');
    final id = _id(item, 'id');
    if (id == null) {
      throw const FormatException('Backup folder is missing an ID');
    }
    final index = folders.indexWhere((folder) => _id(folder, 'id') == id);
    final Map folder;
    if (index < 0) {
      folder = {..._portable(item) as Map, 'playlists': <dynamic>[]};
      folders.add(folder);
    } else {
      folder = folders[index];
    }
    for (final playlist in _list(item['playlists'], 'folder playlists')) {
      if (playlist is! Map) {
        throw const FormatException('Invalid backup folder playlist');
      }
      mergePlaylist(folder['playlists'] as List<dynamic>, playlist);
    }
  }
  for (final item in _list(incoming['likedPlaylists'], 'likedPlaylists')) {
    if (item is! Map) throw const FormatException('Invalid liked playlist');
    final id = _id(item, 'ytid');
    if (id == null) {
      throw const FormatException('Backup liked playlist is missing an ID');
    }
    final index = liked.indexWhere((playlist) => _id(playlist, 'ytid') == id);
    if (index < 0) {
      liked.add({
        ..._portable(item) as Map,
        if (item['list'] is List) 'list': _mergeSongs(null, item['list']),
      });
    } else if (item['list'] is List) {
      final existing = liked[index] as Map;
      liked[index] = {
        ...existing,
        'list': _mergeSongs(existing['list'], item['list']),
      };
    }
  }

  result.addAll({
    'customPlaylists': custom,
    'playlistFolders': folders,
    'likedPlaylists': liked,
  });
  return {
    for (final entry in result.entries)
      if (!sameSyncValue(entry.value, current[entry.key] ?? []))
        entry.key: entry.value,
  };
}
