import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/services/common_services.dart';
import 'package:musify/services/io_service.dart';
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
