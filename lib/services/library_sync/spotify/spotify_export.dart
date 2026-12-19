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

import 'package:archive/archive.dart';
import 'package:musify/services/library_sync/sync_models.dart';

/// The JSON files of a Spotify data download (spotify.com/account/privacy),
/// read from the ZIP Spotify sends or from its unzipped folder.
///
/// The folder inside the ZIP changes name between exports, so files are
/// found by their base name only. This class knows nothing about what the
/// files mean: [SpotifyExport] reads the library from it, and listening
/// history files (`StreamingHistory*.json`, `Streaming_History_Audio_*.json`)
/// can be read from it the same way.
class SpotifyDataArchive {
  SpotifyDataArchive._(this._files);

  factory SpotifyDataArchive.fromZip(List<int> bytes) {
    final archive = ZipDecoder().decodeBytes(bytes);
    return SpotifyDataArchive._({
      for (final file in archive.files)
        if (file.isFile && file.name.toLowerCase().endsWith('.json'))
          file.name: file.content,
    });
  }

  factory SpotifyDataArchive.fromDirectory(String path) =>
      SpotifyDataArchive._({
        for (final entity in Directory(path).listSync(recursive: true))
          if (entity is File && entity.path.toLowerCase().endsWith('.json'))
            entity.path: entity.readAsBytesSync(),
      });

  /// JSON files keyed by their path, for files picked one by one.
  factory SpotifyDataArchive.fromFiles(Map<String, List<int>> files) =>
      SpotifyDataArchive._(Map.of(files));

  final Map<String, List<int>> _files;

  static String _baseName(String path) =>
      path.split(RegExp(r'[/\\]')).last.toLowerCase();

  /// Paths of the JSON files whose base name starts with [prefix], ignoring
  /// case, in name order (`Playlist1.json`, `Playlist2.json`…).
  List<String> find(String prefix) {
    final lower = prefix.toLowerCase();
    return _files.keys
        .where((p) => _baseName(p).startsWith(lower))
        .where((p) => _baseName(p).endsWith('.json'))
        .toList()
      ..sort((a, b) => _baseName(a).compareTo(_baseName(b)));
  }

  /// The decoded JSON of [path], or `null` when it is not valid JSON.
  /// Exports are sometimes written with a UTF-8 byte order mark.
  Object? readJson(String path) {
    final bytes = _files[path];
    if (bytes == null) return null;
    var text = utf8.decode(bytes, allowMalformed: true);
    if (text.startsWith('\uFEFF')) text = text.substring(1);
    try {
      return jsonDecode(text);
    } on FormatException {
      return null;
    }
  }
}

/// The library found in a Spotify "Account data" export, which anyone can
/// request, Premium or not: liked songs (`YourLibrary.json`) and playlists
/// (`Playlist*.json`). Listening history is not read here.
///
/// The export has no durations, and the library and playlist files name
/// their fields differently.
class SpotifyExport {
  const SpotifyExport({required this.likedTracks, required this.playlists});

  factory SpotifyExport.fromArchive(SpotifyDataArchive archive) {
    final liked = <RemoteTrack>[];
    final library = archive.find('yourlibrary');
    if (library.isNotEmpty) {
      final json = archive.readJson(library.first);
      for (final entry
          in (json is Map ? json['tracks'] as List? : null) ?? const []) {
        if (_track(entry) case final track?) liked.add(track);
      }
    }

    final playlists = <SpotifyExportPlaylist>[];
    for (final path in archive.find('playlist')) {
      final json = archive.readJson(path);
      for (final playlist
          in (json is Map ? json['playlists'] as List? : null) ?? const []) {
        if (playlist is! Map) continue;
        final title = playlist['name']?.toString().trim() ?? '';
        if (title.isEmpty) continue;
        final tracks = <RemoteTrack>[
          for (final item in (playlist['items'] as List? ?? const []))
            // Podcast episodes and local files have no catalogue entry.
            if (item is Map)
              if (_track(item['track']) case final track?) track,
        ];
        if (tracks.isNotEmpty) {
          playlists.add(SpotifyExportPlaylist(name: title, tracks: tracks));
        }
      }
    }

    return SpotifyExport(likedTracks: liked, playlists: playlists);
  }

  factory SpotifyExport.fromZip(List<int> bytes) =>
      SpotifyExport.fromArchive(SpotifyDataArchive.fromZip(bytes));

  factory SpotifyExport.fromFiles(Map<String, List<int>> files) =>
      SpotifyExport.fromArchive(SpotifyDataArchive.fromFiles(files));

  final List<RemoteTrack> likedTracks;
  final List<SpotifyExportPlaylist> playlists;

  bool get isEmpty => likedTracks.isEmpty && playlists.isEmpty;

  /// `YourLibrary.json` uses track/artist/uri, playlists use
  /// trackName/artistName/trackUri.
  static RemoteTrack? _track(Object? entry) {
    if (entry is! Map) return null;
    final title = (entry['track'] ?? entry['trackName'])?.toString().trim();
    if (title == null || title.isEmpty) return null;
    final artist = (entry['artist'] ?? entry['artistName'])?.toString().trim();
    final uri = (entry['uri'] ?? entry['trackUri'])?.toString() ?? '';
    final id = uri.startsWith('spotify:track:') ? uri.split(':').last : '';
    return RemoteTrack(
      // The same id as the Web API, so matches are shared with the sync.
      id: id.isNotEmpty ? id : 'nouri:${artist ?? ''}:$title',
      title: title,
      artists: [if (artist != null && artist.isNotEmpty) artist],
    );
  }
}

class SpotifyExportPlaylist {
  const SpotifyExportPlaylist({required this.name, required this.tracks});

  final String name;
  final List<RemoteTrack> tracks;

  /// Exports have no playlist ids: the name is the key.
  String get id => 'export:$name';
}

/// Serves an export to the sync engine. It can only be read, so the engine
/// must run it with [SyncDirection.remoteToLocal].
class SpotifyExportProvider implements LibrarySyncProvider {
  SpotifyExportProvider(this.export);

  final SpotifyExport export;

  @override
  String get id => 'spotify-export';

  @override
  Future<List<RemoteTrack>> fetchLikedTracks() async => export.likedTracks;

  @override
  Future<List<RemotePlaylist>> fetchPlaylists() async => [
    for (final p in export.playlists)
      RemotePlaylist(
        id: p.id,
        name: p.name,
        isOwnedByUser: true,
        trackCount: p.tracks.length,
      ),
  ];

  @override
  Future<List<RemoteTrack>> fetchPlaylistTracks(String playlistId) async =>
      export.playlists
          .firstWhere(
            (p) => p.id == playlistId,
            orElse: () => const SpotifyExportPlaylist(name: '', tracks: []),
          )
          .tracks;

  Never _readOnly() =>
      throw UnsupportedError('A Spotify data export is read-only');

  @override
  Future<void> addLikedTracks(List<String> remoteIds) async => _readOnly();

  @override
  Future<void> removeLikedTracks(List<String> remoteIds) async => _readOnly();

  @override
  Future<void> addPlaylistTracks(String playlistId, List<String> ids) async =>
      _readOnly();

  @override
  Future<void> removePlaylistTracks(
    String playlistId,
    List<String> ids,
  ) async => _readOnly();

  @override
  Future<RemotePlaylist> createPlaylist(String name) async => _readOnly();

  @override
  Future<RemoteTrack?> findTrack(LocalTrack track) async => null;
}
