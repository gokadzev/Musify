import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/services/io_service.dart';
import 'package:musify/services/offline_downloads_service.dart';
import 'package:musify/services/playlist_download_service.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/widgets/playlist_page/add_to_playlist_button.dart';
import 'package:musify/widgets/playlist_page/download_button.dart';

class _UnmountedContext extends Fake implements BuildContext {
  @override
  bool get mounted => false;
}

void main() {
  late Directory directory;
  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp(
      'musify_partial_playlist',
    );
    applicationDirPath = directory.path;
    Hive.init(directory.path);
    for (final name in ['user', 'userNoBackup', 'settings', 'cache']) {
      await Hive.openBox(name);
    }
  });
  tearDownAll(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  final partial = {
    'ytid': 'playlist',
    'playlistSongsIncomplete': true,
    'list': [
      {'ytid': 'song'},
    ],
  };

  Widget app(Widget child) => MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(body: Center(child: child)),
  );

  testWidgets('copying a partial playlist asks before opening the picker', (
    tester,
  ) async {
    await tester.pumpWidget(
      app(PlaylistAddToPlaylistButton(resolvePlaylist: () async => partial)),
    );
    await tester.tap(find.byType(IconButton));
    await tester.pumpAndSettle();
    expect(find.textContaining('Some songs may be missing'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);

    await tester.tap(find.byType(IconButton));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Some songs may be missing'), findsNothing);
    expect(find.byType(AlertDialog), findsOneWidget);
  });

  testWidgets('cancelling the partial download does not start it', (
    tester,
  ) async {
    await tester.pumpWidget(
      app(
        PlaylistDownloadButton(
          playlistId: 'playlist',
          resolvePlaylist: () async => partial,
        ),
      ),
    );
    await tester.tap(find.byType(IconButton));
    await tester.pumpAndSettle();
    expect(find.textContaining('Some songs may be missing'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(offlinePlaylistService.isPlaylistDownloading('playlist'), isFalse);
    expect(offlinePlaylistService.isPlaylistDownloaded('playlist'), isFalse);
  });

  testWidgets('a complete playlist opens the picker without a warning', (
    tester,
  ) async {
    final complete = Map<String, dynamic>.from(partial)
      ..remove('playlistSongsIncomplete');
    await tester.pumpWidget(
      app(PlaylistAddToPlaylistButton(resolvePlaylist: () async => complete)),
    );
    await tester.tap(find.byType(IconButton));
    await tester.pumpAndSettle();
    expect(find.textContaining('Some songs may be missing'), findsNothing);
    expect(find.byType(AlertDialog), findsOneWidget);
  });

  test('a partial list is not automatically marked fully offline', () {
    userOfflineSongs.value = [
      {'ytid': 'song'},
    ];
    offlinePlaylistService.checkAndAutoMarkOffline(partial);
    expect(offlinePlaylistService.isPlaylistDownloaded('playlist'), isFalse);
    userOfflineSongs.value = [];
  });

  test('automatic offline marking rejects invalid song IDs', () {
    userOfflineSongs.value = [
      42,
      {'title': 'missing ID'},
      {'ytid': ''},
      {'ytid': '42'},
      {'ytid': 99},
      {'ytid': 'valid', 'audioPath': '/valid'},
    ];
    addTearDown(() {
      userOfflineSongs.value = [];
      offlinePlaylistService.offlinePlaylists.value = [];
    });

    for (final (id, songs) in [
      (
        'missing',
        [
          {'title': 'missing ID'},
        ],
      ),
      (
        'empty-id',
        [
          {'ytid': ''},
        ],
      ),
      ('invalid-song', [42]),
      ('empty-list', []),
      (
        'numeric-song-id',
        [
          {'ytid': 42},
        ],
      ),
      (
        'numeric-offline-id',
        [
          {'ytid': '99'},
        ],
      ),
    ]) {
      offlinePlaylistService.checkAndAutoMarkOffline({
        'ytid': id,
        'list': songs,
      });
      expect(offlinePlaylistService.isPlaylistDownloaded(id), isFalse);
    }

    expect(isSongAlreadyOffline(42), isFalse);
    expect(isSongAlreadyOffline('99'), isFalse);
    expect(getOfflineSongByYtid('valid')['audioPath'], '/valid');

    for (final id in [null, '', 42]) {
      offlinePlaylistService.checkAndAutoMarkOffline({
        'ytid': id,
        'list': [
          {'ytid': 'valid'},
        ],
      });
    }
    offlinePlaylistService.checkAndAutoMarkOffline({
      'ytid': 'invalid-list',
      'list': 'not a list',
    });
    expect(offlinePlaylistService.offlinePlaylists.value, isEmpty);

    offlinePlaylistService.checkAndAutoMarkOffline({
      'ytid': 'valid',
      'list': [
        {'ytid': 'valid'},
      ],
    });
    expect(offlinePlaylistService.isPlaylistDownloaded('valid'), isTrue);
  });

  test('a failed song does not mark the playlist offline', () async {
    userOfflineSongs.value = [
      {'ytid': 'first', 'audioPath': '/first', 'artworkPath': '/first.jpg'},
      {'ytid': 'second', 'audioPath': '/second', 'artworkPath': '/second.jpg'},
    ];
    addTearDown(() {
      userOfflineSongs.value = [];
      offlinePlaylistService.offlinePlaylists.value = [];
    });

    await offlinePlaylistService.downloadPlaylist(_UnmountedContext(), {
      'ytid': 'failed-download',
      'list': [
        <String, dynamic>{'ytid': 'first'},
        <String, dynamic>{'ytid': 'second'},
        <String, dynamic>{},
      ],
    });

    expect(
      offlinePlaylistService.isPlaylistDownloaded('failed-download'),
      isFalse,
    );
    expect(userOfflineSongs.value.map((song) => song['ytid']), [
      'first',
      'second',
    ]);
  });

  test('a playlist is marked offline when all songs succeed', () async {
    userOfflineSongs.value = [
      {'ytid': 'first', 'audioPath': '/first', 'artworkPath': '/first.jpg'},
      {'ytid': 'second', 'audioPath': '/second', 'artworkPath': '/second.jpg'},
    ];
    addTearDown(() {
      userOfflineSongs.value = [];
      offlinePlaylistService.offlinePlaylists.value = [];
    });

    await offlinePlaylistService.downloadPlaylist(_UnmountedContext(), {
      'ytid': 'complete-download',
      'list': [
        <String, dynamic>{'ytid': 'first'},
        <String, dynamic>{'ytid': 'second'},
      ],
    });

    expect(
      offlinePlaylistService.isPlaylistDownloaded('complete-download'),
      isTrue,
    );
    expect(
      offlinePlaylistService.isPlaylistDownloading('complete-download'),
      isFalse,
    );
    await Future<void>.delayed(Duration.zero);
    final stored = Hive.box('userNoBackup').get('offlinePlaylists') as List;
    expect(
      stored.any((playlist) => playlist['ytid'] == 'complete-download'),
      isTrue,
    );
  });

  test('partial download marks other complete playlists offline', () async {
    userOfflineSongs.value = [
      {'ytid': 'first', 'audioPath': '/first', 'artworkPath': '/first.jpg'},
      {'ytid': 'second', 'audioPath': '/second', 'artworkPath': '/second.jpg'},
    ];
    final previousCustom = userCustomPlaylists.value;
    userCustomPlaylists.value = [
      {
        'ytid': 'complete-other',
        'list': [
          {'ytid': 'first'},
          {'ytid': 'second'},
        ],
      },
      {
        'ytid': 'partial-other',
        'playlistSongsIncomplete': true,
        'list': [
          {'ytid': 'first'},
        ],
      },
      {
        'ytid': 'missing-other',
        'list': [
          {'ytid': 'missing'},
        ],
      },
    ];
    addTearDown(() {
      userCustomPlaylists.value = previousCustom;
      userOfflineSongs.value = [];
      offlinePlaylistService.offlinePlaylists.value = [];
    });

    await offlinePlaylistService.downloadPlaylist(_UnmountedContext(), {
      'ytid': 'partial-download',
      'playlistSongsIncomplete': true,
      'list': [
        <String, dynamic>{'ytid': 'first'},
        <String, dynamic>{'ytid': 'second'},
      ],
    });

    expect(
      offlinePlaylistService.isPlaylistDownloaded('partial-download'),
      isFalse,
    );
    expect(
      offlinePlaylistService.isPlaylistDownloaded('complete-other'),
      isTrue,
    );
    expect(
      offlinePlaylistService.isPlaylistDownloaded('partial-other'),
      isFalse,
    );
    expect(
      offlinePlaylistService.isPlaylistDownloaded('missing-other'),
      isFalse,
    );
    await Future<void>.delayed(Duration.zero);
    final stored = Hive.box('userNoBackup').get('offlinePlaylists') as List;
    expect(
      stored.any((playlist) => playlist['ytid'] == 'complete-other'),
      isTrue,
    );
  });

  test(
    'batch offline marking skips invalid and incomplete playlists',
    () async {
      userOfflineSongs.value = [
        42,
        {'title': 'missing ID'},
        {'ytid': ''},
        {'ytid': '42'},
        {'ytid': 99},
        {'ytid': 'first'},
      ];
      final previousCustom = userCustomPlaylists.value;
      final previousFolders = userPlaylistFolders.value;
      offlinePlaylistService.offlinePlaylists.value = [
        42,
        {'ytid': 'download', 'title': 'old'},
        {'ytid': 'already-downloaded', 'title': 'original'},
      ];
      userCustomPlaylists.value = [
        {'ytid': 'invalid-list', 'list': 'not a list'},
        {
          'ytid': 42,
          'list': [
            {'ytid': 'first'},
          ],
        },
        {
          'ytid': '',
          'list': [
            {'ytid': 'first'},
          ],
        },
        {
          'ytid': 'already-downloaded',
          'title': 'replacement',
          'list': [
            {'ytid': 'first'},
          ],
        },
        {
          'ytid': 'invalid-song',
          'list': [42],
        },
        {
          'ytid': 'missing-id',
          'list': [
            {'title': 'missing ID'},
          ],
        },
        {
          'ytid': 'empty-id',
          'list': [
            {'ytid': ''},
          ],
        },
        {
          'ytid': 'partial',
          'playlistSongsIncomplete': true,
          'list': [
            {'ytid': 'first'},
          ],
        },
        {
          'ytid': 'numeric-song-id',
          'list': [
            {'ytid': 42},
          ],
        },
        {
          'ytid': 'numeric-offline-id',
          'list': [
            {'ytid': '99'},
          ],
        },
        {
          'ytid': 'valid',
          'list': [
            {'ytid': 'first'},
          ],
        },
      ];
      userPlaylistFolders.value = [
        {'id': 'invalid-folder', 'playlists': 'not a list'},
        {
          'id': 'mixed-folder',
          'playlists': [
            42,
            {
              'ytid': 'folder-valid',
              'list': [
                {'ytid': 'first'},
              ],
            },
          ],
        },
      ];
      addTearDown(() {
        userCustomPlaylists.value = previousCustom;
        userPlaylistFolders.value = previousFolders;
        userOfflineSongs.value = [];
        offlinePlaylistService.offlinePlaylists.value = [];
      });

      await offlinePlaylistService.downloadPlaylist(_UnmountedContext(), {
        'ytid': 'download',
        'list': [
          <String, dynamic>{'ytid': 'first'},
        ],
      });

      expect(
        offlinePlaylistService.offlinePlaylists.value.whereType<Map>().map(
          (p) => p['ytid'],
        ),
        ['download', 'already-downloaded', 'valid', 'folder-valid'],
      );
      expect(offlinePlaylistService.offlinePlaylists.value.first, 42);
      expect(
        offlinePlaylistService
            .getOfflinePlaylist('download')!['list']
            .single['ytid'],
        'first',
      );
      expect(
        offlinePlaylistService.getOfflinePlaylist(
          'already-downloaded',
        )!['title'],
        'original',
      );
      await Future<void>.delayed(Duration.zero);
      final stored = Hive.box('userNoBackup').get('offlinePlaylists') as List;
      expect(stored.whereType<Map>().map((p) => p['ytid']), [
        'download',
        'already-downloaded',
        'valid',
        'folder-valid',
      ]);
    },
  );

  test('a playlist changed during download is not marked offline', () async {
    userOfflineSongs.value = [
      {'ytid': 'first', 'audioPath': '/first', 'artworkPath': '/first.jpg'},
      {'ytid': 'second', 'audioPath': '/second', 'artworkPath': '/second.jpg'},
    ];
    final songs = <Map<String, dynamic>>[
      {'ytid': 'first'},
      {'ytid': 'second'},
    ];
    final progress = offlinePlaylistService.getProgressNotifier(
      'changed-download',
    );
    var changed = false;
    void changePlaylist() {
      if (!changed && progress.value.completed == 1) {
        changed = true;
        songs[1] = {'ytid': 'not-downloaded'};
      }
    }

    progress.addListener(changePlaylist);
    addTearDown(() {
      progress.removeListener(changePlaylist);
      userOfflineSongs.value = [];
      offlinePlaylistService.offlinePlaylists.value = [];
    });

    await offlinePlaylistService.downloadPlaylist(_UnmountedContext(), {
      'ytid': 'changed-download',
      'list': songs,
    });

    expect(changed, isTrue);
    expect(
      offlinePlaylistService.isPlaylistDownloaded('changed-download'),
      isFalse,
    );
  });

  test('removing an offline playlist keeps songs shared by another playlist', () async {
    userOfflineSongs.value = [
      {'ytid': 'first', 'audioPath': '/first', 'artworkPath': '/first.jpg'},
      {'ytid': 'shared', 'audioPath': '/shared', 'artworkPath': '/shared.jpg'},
    ];
    offlinePlaylistService.offlinePlaylists.value = [
      {
        'ytid': 'playlist-a',
        'list': [
          {'ytid': 'first'},
          {'ytid': 'shared'},
        ],
      },
      {
        'ytid': 'playlist-b',
        'list': [
          {'ytid': 'shared'},
        ],
      },
    ];
    addTearDown(() {
      userOfflineSongs.value = [];
      offlinePlaylistService.offlinePlaylists.value = [];
    });

    await offlinePlaylistService.removeOfflinePlaylist('playlist-a');

    expect(
      offlinePlaylistService.offlinePlaylists.value
          .map((playlist) => playlist['ytid']),
      ['playlist-b'],
    );
    expect(userOfflineSongs.value.map((song) => song['ytid']), ['shared']);
  });
}
