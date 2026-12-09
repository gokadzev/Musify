import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify/services/library_sync/spotify/spotify_export.dart';
import 'package:musify/services/library_sync/sync_engine.dart';
import 'package:musify/services/library_sync/sync_models.dart';
import 'package:musify/services/library_sync/track_matcher.dart';

import 'sync_engine_test.dart' show FakeLibrary;

List<int> _json(Object value, {bool bom = false}) =>
    utf8.encode('${bom ? '﻿' : ''}${jsonEncode(value)}');

final _library = {
  'tracks': [
    {
      'artist': 'Daft Punk',
      'album': 'Discovery',
      'track': 'One More Time',
      'uri': 'spotify:track:0DiWol3AO6WpXZgp0goxAV',
    },
    {'artist': 'Someone', 'track': 'No URI'},
    {'artist': 'Nobody', 'track': ''},
  ],
};

final _playlists = {
  'playlists': [
    {
      'name': 'Road trip',
      'items': [
        {
          'track': {
            'trackName': 'Harder, Better, Faster, Stronger',
            'artistName': 'Daft Punk',
            'trackUri': 'spotify:track:5W3cjX2J3tjhG8zb6u0qHn',
          },
          'episode': null,
          'localTrack': null,
        },
        {
          'track': null,
          'episode': {'episodeName': 'A podcast'},
        },
      ],
    },
    {
      'name': 'Only podcasts',
      'items': [
        {'track': null},
      ],
    },
  ],
};

void main() {
  test('reads a ZIP whatever its folder is called', () {
    final archive = Archive()
      ..addFile(
        ArchiveFile.bytes(
          'Spotify Account Data/YourLibrary.json',
          _json(_library, bom: true),
        ),
      )
      ..addFile(
        ArchiveFile.bytes(
          'Spotify Account Data/Playlist1.json',
          _json(_playlists),
        ),
      )
      ..addFile(
        ArchiveFile.bytes('Spotify Account Data/Userdata.json', _json({})),
      );
    final export = SpotifyExport.fromZip(ZipEncoder().encodeBytes(archive));

    expect(export.likedTracks.map((t) => t.id), [
      '0DiWol3AO6WpXZgp0goxAV',
      'nouri:Someone:No URI',
    ]);
    expect(export.likedTracks.first.artists, ['Daft Punk']);
    // Podcasts are skipped, and a playlist left empty is dropped.
    expect(export.playlists.map((p) => p.name), ['Road trip']);
    expect(export.playlists.single.tracks.single.title, startsWith('Harder'));
    expect(export.playlists.single.id, 'export:Road trip');
  });

  test('the archive finds files by base name, in order, BOM or not', () {
    final archive = SpotifyDataArchive.fromFiles({
      'export/Playlist2.json': _json({'n': 2}),
      'other/folder/playlist1.json': _json({'n': 1}, bom: true),
      'export/StreamingHistory_music_0.json': _json([]),
      'export/notes.txt': utf8.encode('x'),
    });
    final playlists = archive.find('Playlist');
    expect(playlists, ['other/folder/playlist1.json', 'export/Playlist2.json']);
    expect(archive.readJson(playlists.first), {'n': 1});
    expect(archive.find('StreamingHistory'), hasLength(1));
    expect(archive.readJson('missing.json'), isNull);
  });

  test('a file without a library is empty', () {
    final export = SpotifyExport.fromFiles({
      'StreamingHistory0.json': _json([]),
    });
    expect(export.isEmpty, isTrue);
  });

  test('importing again follows Spotify and keeps Musify removals', () async {
    final library = FakeLibrary();
    final store = MemorySyncStore();
    Future<(SyncReport, List<SyncCollection>)> import(
      Map<String, Object> yourLibrary,
    ) {
      final export = SpotifyExport.fromFiles({
        'YourLibrary.json': _json(yourLibrary),
      });
      return LibrarySyncEngine(
        provider: SpotifyExportProvider(export),
        library: library,
        store: store,
        direction: SyncDirection.remoteToLocal,
        searchLocal: (track) async => {'ytid': 'yt-${track.id}'},
      ).run([const SyncCollection.liked()]);
    }

    Map<String, Object> likes(List<String> ids) => {
      'tracks': [
        for (final id in ids)
          {'artist': 'A', 'track': id, 'uri': 'spotify:track:$id'},
      ],
    };
    List<String> liked() =>
        library.liked.map((s) => s['ytid'] as String).toList();

    await import(likes(['a', 'b', 'c']));
    expect(liked(), unorderedEquals(['yt-a', 'yt-b', 'yt-c']));

    // Unliked in Musify, then a newer export where c was unliked on
    // Spotify and d was liked.
    library.liked.removeWhere((s) => s['ytid'] == 'yt-a');
    final (report, _) = await import(likes(['a', 'b', 'd']));
    expect(liked(), unorderedEquals(['yt-b', 'yt-d']));
    expect(report.addedLocal, 1);
    expect(report.removedLocal, 1);
  });
}
