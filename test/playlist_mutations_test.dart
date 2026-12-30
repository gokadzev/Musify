import 'dart:io';

import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/localization/app_localizations_en.dart';
import 'package:musify/main.dart' as app;
import 'package:musify/screens/playlist_page.dart';
import 'package:musify/screens/user_songs_page.dart';
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/common_services.dart';
import 'package:musify/services/offline_downloads_service.dart';
import 'package:musify/services/playlist_download_service.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/utilities/playlist_utils.dart';
import 'package:musify/widgets/song_bar.dart';
import 'package:rxdart/rxdart.dart';

class _MatchingSongTitles extends AppLocalizationsEn {
  @override
  String get likedSongs => 'Songs';
  @override
  String get offlineSongs => 'Songs';
  @override
  String get recentlyPlayed => 'Songs';
}

class _MatchingSongTitlesDelegate
    extends LocalizationsDelegate<AppLocalizations> {
  const _MatchingSongTitlesDelegate();

  @override
  bool isSupported(Locale locale) => locale.languageCode == 'en';

  @override
  Future<AppLocalizations> load(Locale locale) async => _MatchingSongTitles();

  @override
  bool shouldReload(_MatchingSongTitlesDelegate old) => false;
}

class _RecordingAudioHandler extends Fake implements MusifyAudioHandler {
  @override
  final mediaItem = BehaviorSubject<MediaItem?>.seeded(null);

  int? selectedIndex;
  Map? selectedPlaylist;
  List<Map>? queuedSongs;
  bool? queueReplace;
  bool? queueShuffle;

  @override
  Future<void> playPlaylistSong({
    Map<dynamic, dynamic>? playlist,
    required int songIndex,
    bool? shuffle,
  }) async {
    selectedIndex = songIndex;
    selectedPlaylist = playlist;
  }

  @override
  Future<void> addPlaylistToQueue(
    List<Map> songs, {
    bool replace = false,
    int? startIndex,
    bool? shuffle,
  }) async {
    queuedSongs = songs;
    queueReplace = replace;
    queueShuffle = shuffle;
  }
}

void main() {
  late Directory directory;

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp(
      'musify_playlist_mutations',
    );
    Hive.init(directory.path);
    for (final name in ['user', 'userNoBackup', 'settings', 'cache']) {
      await Hive.openBox(name);
    }
  });

  setUp(() {
    userCustomPlaylists.value = [];
    userLikedPlaylists.value = [];
    userPlaylistFolders.value = [];
    userPlaylists.value = [];
    pinnedPlaylistIds.value = [];
    userLikedSongsList.value = [];
  });

  tearDownAll(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  test('duplicate removal and indexed removal preserve other copies', () {
    final playlist = {
      'ytid': 'mix',
      'title': 'Mix',
      'source': 'user-created',
      'list': [
        {'ytid': 'a'},
        {'ytid': 'a'},
        {'ytid': 'b'},
      ],
    };
    userCustomPlaylists.value = [playlist];

    final firstPlace = playlistSongPlaceAt(playlist, 0);
    expect(firstPlace, isNotNull);
    expect(firstPlace!.copies, 2);

    expect(
      removeSongFromPlaylist(playlist, firstPlace.song, removeOneAtIndex: 0),
      isTrue,
    );
    expect((playlist['list'] as List).map((song) => song['ytid']), ['a', 'b']);

    expect(restoreSongsInPlaylist(playlist, [firstPlace]), 1);
    expect((playlist['list'] as List).map((song) => song['ytid']), [
      'a',
      'a',
      'b',
    ]);

    expect(restoreSongsInPlaylist(playlist, [firstPlace]), 0);
  });

  test('wrong indexed removal is rejected', () {
    final playlist = {
      'ytid': 'mix',
      'source': 'user-created',
      'list': [
        {'ytid': 'a'},
        {'ytid': 'b'},
      ],
    };
    userCustomPlaylists.value = [playlist];

    expect(
      removeSongFromPlaylist(playlist, {'ytid': 'a'}, removeOneAtIndex: 1),
      isFalse,
    );
    expect((playlist['list'] as List).map((song) => song['ytid']), ['a', 'b']);
  });

  test('editing preserves stored songs and updates offline metadata', () async {
    final songs = [
      {'ytid': 'b'},
      {'ytid': 'a'},
    ];
    userCustomPlaylists.value = [
      {'ytid': 'mix', 'title': 'Old', 'source': 'user-created', 'list': songs},
    ];
    offlinePlaylistService.offlinePlaylists.value = [
      {
        'ytid': 'mix',
        'title': 'Old',
        'source': 'user-created',
        'list': [
          {'ytid': 'offline-song'},
        ],
      },
    ];
    addTearDown(() => offlinePlaylistService.offlinePlaylists.value = []);

    final updated = updateCustomPlaylist({
      'ytid': 'mix',
      'title': 'New',
      'image': 'artwork',
      'source': 'user-created',
      'list': songs.reversed.toList(),
    });

    expect(updated!['list'], songs);
    expect(userCustomPlaylists.value.single['list'], songs);
    expect(
      offlinePlaylistService.offlinePlaylists.value.single['title'],
      'New',
    );
    expect(offlinePlaylistService.offlinePlaylists.value.single['list'], [
      {'ytid': 'offline-song'},
    ]);
    await Future<void>.delayed(Duration.zero);
    final stored = Hive.box('user').get('customPlaylists') as List;
    expect(stored.single['title'], 'New');
    expect(stored.single['list'], songs);
  });

  test('editing a folder playlist keeps earlier snapshots intact', () async {
    final original = {
      'id': 'folder',
      'playlists': [
        'invalid',
        {
          'ytid': 'mix',
          'title': 'Old',
          'source': 'user-created',
          'list': [
            {'ytid': 'song'},
          ],
        },
      ],
    };
    userPlaylistFolders.value = [original];

    expect(
      updateCustomPlaylist({
        'ytid': 'mix',
        'title': 'New',
        'source': 'user-created',
        'list': [],
      }),
      isNotNull,
    );

    final playlists = userPlaylistFolders.value.single['playlists'] as List;
    expect(playlists.first, 'invalid');
    expect(playlists[1]['title'], 'New');
    expect(playlists[1]['list'], [
      {'ytid': 'song'},
    ]);
    expect((original['playlists'] as List)[1]['title'], 'Old');
    await Future<void>.delayed(Duration.zero);
    final stored = Hive.box('user').get('playlistFolders') as List;
    expect(stored.single['playlists'][1]['title'], 'New');
  });

  test('editing a missing playlist leaves the library unchanged', () {
    final folders = [
      {'id': 'folder', 'playlists': <Map>[]},
    ];
    userPlaylistFolders.value = folders;

    expect(updateCustomPlaylist({'ytid': 'missing'}), isNull);
    expect(userCustomPlaylists.value, isEmpty);
    expect(userPlaylistFolders.value, same(folders));
  });

  testWidgets('song pages use their own library when titles match', (
    tester,
  ) async {
    final handler = _RecordingAudioHandler();
    app.audioHandler = handler;
    addTearDown(handler.mediaItem.close);
    final oldOfflineMode = offlineMode.value;
    final oldOfflineSort = offlineSortSetting;
    offlineMode.value = true;
    offlineSortSetting = 'title';
    addTearDown(() {
      offlineMode.value = oldOfflineMode;
      offlineSortSetting = oldOfflineSort;
      userLikedSongsList.value = [];
      userOfflineSongs.value = [];
      userRecentlyPlayed.value = [];
    });

    final artwork = '${Directory.current.path}/assets/icons/musify_icon.png';
    final first = {
      'ytid': 'first',
      'title': 'A Song',
      'artist': 'Band',
      'artworkPath': artwork,
    };
    final second = {
      'ytid': 'second',
      'title': 'B Song',
      'artist': 'Band',
      'artworkPath': artwork,
    };
    userLikedSongsList.value = [first];
    userOfflineSongs.value = [second, first];
    userRecentlyPlayed.value = [second];
    tester.view.physicalSize = const Size(1200, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    for (final (page, displayed, shuffled) in [
      ('liked', [first], [first]),
      ('offline', [first, second], [second, first]),
      ('recents', [second], [second]),
    ]) {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [
            _MatchingSongTitlesDelegate(),
            ...AppLocalizations.localizationsDelegates,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: UserSongsPage(page: page),
        ),
      );
      await tester.pumpAndSettle();

      final rows = tester.widgetList<SongBar>(find.byType(SongBar)).toList();
      expect(rows.map((row) => row.song), displayed);
      expect(
        rows.every((row) => row.isFromLikedSongs == (page == 'liked')),
        isTrue,
      );
      expect(
        rows.every((row) => row.isRecentSong == (page == 'recents')),
        isTrue,
      );
      expect(
        find.byIcon(FluentIcons.delete_24_regular),
        page == 'recents' ? findsOneWidget : findsNothing,
      );
      expect(
        find.byType(FilterChip),
        page == 'offline' ? findsWidgets : findsNothing,
      );

      await tester.tap(find.text('Play'));
      expect(handler.selectedIndex, 0);
      expect(handler.selectedPlaylist!['list'], displayed);
      await tester.tap(find.text('Shuffle'));
      expect(handler.queuedSongs, shuffled);
      expect(handler.queueReplace, isTrue);
      expect(handler.queueShuffle, isTrue);

      if (page == 'liked') {
        userLikedSongsList.value = [second];
        await tester.pumpAndSettle();
        expect(tester.widget<SongBar>(find.byType(SongBar)).song, second);
        await tester.tap(find.text('Play'));
        expect(handler.selectedPlaylist!['list'], [second]);
      }
    }
  });

  testWidgets('song screens play the selected duplicate after filtering', (
    tester,
  ) async {
    final handler = _RecordingAudioHandler();
    app.audioHandler = handler;
    addTearDown(handler.mediaItem.close);
    final oldOfflineMode = offlineMode.value;
    final oldPlaylistSort = playlistSortSetting;
    final oldOfflineSort = offlineSortSetting;
    offlineMode.value = true;
    playlistSortSetting = 'title';
    offlineSortSetting = 'title';
    addTearDown(() {
      offlineMode.value = oldOfflineMode;
      playlistSortSetting = oldPlaylistSort;
      offlineSortSetting = oldOfflineSort;
      userOfflineSongs.value = [];
    });

    final duplicate = {'ytid': 'same', 'title': 'B Song', 'artist': 'Band'};
    final songs = [
      duplicate,
      {'ytid': 'intro', 'title': 'A Intro', 'artist': 'Other'},
      duplicate,
    ];
    userOfflineSongs.value = songs;
    final playlist = {
      'ytid': 'mix',
      'title': 'Mix',
      'source': 'user-created',
      'list': songs,
    };

    tester.view.physicalSize = const Size(1200, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    for (final screen in [
      PlaylistPage(playlistData: playlist),
      const UserSongsPage(page: 'offline'),
    ]) {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: screen,
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(SearchBar), 'band');
      await tester.pumpAndSettle();

      expect(find.byType(SongBar), findsNWidgets(2));
      handler.selectedIndex = null;
      await tester.tap(find.byType(SongBar).last);
      expect(handler.selectedIndex, 2);
      expect((handler.selectedPlaylist!['list'] as List)[2], same(duplicate));

      await tester.enterText(find.byType(SearchBar), '');
      await tester.pumpAndSettle();
      expect(find.byType(SongBar), findsNWidgets(3));
      handler.selectedIndex = null;
      await tester.tap(find.byType(SongBar).last);
      expect(handler.selectedIndex, 2);
    }
  });

  testWidgets('removing a reversed duplicate preserves its original position', (
    tester,
  ) async {
    final handler = _RecordingAudioHandler();
    app.audioHandler = handler;
    addTearDown(handler.mediaItem.close);
    final oldOfflineMode = offlineMode.value;
    final oldPlaylistSort = playlistSortSetting;
    offlineMode.value = true;
    playlistSortSetting = 'dateAdded';
    addTearDown(() {
      offlineMode.value = oldOfflineMode;
      playlistSortSetting = oldPlaylistSort;
      userOfflineSongs.value = [];
    });

    final duplicate = {
      'ytid': 'same',
      'title': 'Same',
      'artist': 'Band',
      'artworkPath': '${Directory.current.path}/assets/icons/musify_icon.png',
    };
    final middle = {
      'ytid': 'middle',
      'title': 'Middle',
      'artist': 'Band',
      'artworkPath': '${Directory.current.path}/assets/icons/musify_icon.png',
    };
    userOfflineSongs.value = [duplicate, middle];
    final playlist = {
      'ytid': 'mix',
      'title': 'Mix',
      'source': 'user-created',
      'list': [duplicate, middle, duplicate],
    };
    userCustomPlaylists.value = [playlist];
    tester.view.physicalSize = const Size(1200, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          snackBarTheme: const SnackBarThemeData(
            behavior: SnackBarBehavior.floating,
          ),
        ),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: PlaylistPage(playlistData: playlist),
      ),
    );
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      tester.widget<SongBar>(find.byType(SongBar).first).onRemove!();
      await Future<void>.delayed(Duration.zero);
      await Hive.box('user').flush();
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    final remaining = userCustomPlaylists.value.single['list'] as List;
    expect(remaining, [duplicate, middle]);
    expect(
      (Hive.box('user').get('customPlaylists') as List).single['list'],
      [duplicate, middle],
    );
    await tester.runAsync(() async {
      tester.widget<SnackBarAction>(find.byType(SnackBarAction)).onPressed();
      await Future<void>.delayed(Duration.zero);
      await Hive.box('user').flush();
    });
    await tester.pumpAndSettle();
    expect(userCustomPlaylists.value.single['list'], [
      duplicate,
      middle,
      duplicate,
    ]);
    expect(
      (Hive.box('user').get('customPlaylists') as List).single['list'],
      [duplicate, middle, duplicate],
    );
  });

  test('playlist folder lifecycle moves and restores playlists', () {
    expect(createPlaylistFolder('  Rock  '), 'Added successfully');
    final folder = userPlaylistFolders.value.single;
    final folderId = folder['id'] as String;
    expect(folder['name'], 'Rock');

    expect(
      renamePlaylistFolder(folderId, 'Rock mix'),
      'Folder updated successfully',
    );
    expect(renamePlaylistFolder(folderId, ''), 'Please enter a folder name');

    final custom = {
      'ytid': 'custom',
      'title': 'Custom',
      'source': 'user-created',
      'list': <dynamic>[],
    };
    userCustomPlaylists.value = [custom];

    expect(createPlaylistFolder('Jazz'), 'Added successfully');

    expect(renamePlaylistFolder(folderId, 'Jazz'), 'Folder already exists');

    expect(getPlaylistsInFolder(folderId), isEmpty);
    expect(deletePlaylistFolder(folderId), 'Folder deleted successfully');
  });

  test('removing a pinned custom playlist removes every library reference', () {
    final custom = {
      'ytid': 'custom',
      'title': 'Custom',
      'source': 'user-created',
      'list': <dynamic>[],
    };
    userCustomPlaylists.value = [custom];
    userLikedPlaylists.value = [custom];
    pinnedPlaylistIds.value = ['custom'];
    userPlaylistFolders.value = [
      {
        'id': 'folder',
        'name': 'Folder',
        'playlists': [custom],
      },
    ];

    removeUserCustomPlaylist(custom);

    expect(userCustomPlaylists.value, isEmpty);
    expect(userLikedPlaylists.value, isEmpty);
    expect(pinnedPlaylistIds.value, isEmpty);
    expect(userPlaylistFolders.value.single['playlists'], isEmpty);
  });

  test('liking existing songs and playlists removes duplicate IDs', () async {
    userLikedSongsList.value = [
      {'ytid': 'song', 'title': 'first'},
      {'ytid': 'song', 'title': 'duplicate'},
      {'ytid': 'other'},
    ];
    userLikedPlaylists.value = [
      {'ytid': 'playlist', 'title': 'first'},
      {'ytid': 'playlist', 'title': 'duplicate'},
      {'ytid': 'other'},
    ];

    await updateSongLikeStatus('song', true, songData: {'ytid': 'song'});
    await updatePlaylistLikeStatus(
      'playlist',
      true,
      playlistData: {'ytid': 'playlist'},
    );

    expect(userLikedSongsList.value.map((song) => song['ytid']), [
      'song',
      'other',
    ]);
    expect(userLikedSongsList.value.first['title'], 'first');
    expect(userLikedPlaylists.value.map((playlist) => playlist['ytid']), [
      'playlist',
      'other',
    ]);
    expect(userLikedPlaylists.value.first['title'], 'first');
  });

  test('import duplicate detection compares title and ordered song IDs', () {
    final playlist = {'title': 'Mix'};
    final existing = [
      {
        'title': 'Mix',
        'list': [
          {'ytid': 'a'},
          {'ytid': 42},
          {'ytid': null},
        ],
      },
    ];

    expect(
      PlaylistUtils.playlistExists(playlist, ['a', '42'], existing),
      isTrue,
    );
    expect(
      PlaylistUtils.playlistExists(playlist, ['42', 'a'], existing),
      isFalse,
    );
    expect(PlaylistUtils.playlistExists(playlist, ['a'], existing), isFalse);
    expect(
      PlaylistUtils.playlistExists({'title': 'Other'}, ['a', '42'], existing),
      isFalse,
    );
  });

  test(
    'offline library filtering excludes only playlists already in folders',
    () {
      final offline = [
        {'ytid': 'inside'},
        {'ytid': 'outside'},
        {'ytid': 42},
        {'title': 'no id'},
      ];
      final folders = [
        {
          'playlists': [
            {'ytid': 'inside'},
            42,
          ],
        },
      ];

      final visible = PlaylistUtils.filterOfflinePlaylistsNotInFolders(
        offline,
        folders,
      );
      expect(visible, [offline[1], offline[3]]);
      expect(
        PlaylistUtils.excludePlaylistsWithIds(
          [
            {'ytid': 'outside'},
            {'ytid': 'other'},
          ],
          visible
              .map((playlist) => playlist['ytid']?.toString())
              .whereType<String>()
              .toSet(),
        ),
        [
          {'ytid': 'other'},
        ],
      );
    },
  );

  testWidgets('a missing destination leaves the source folder untouched', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(),
      ),
    );
    final context = tester.element(find.byType(Scaffold));
    final playlist = {
      'ytid': 'custom',
      'source': 'user-created',
      'list': <dynamic>[],
    };
    final folders = <Map>[
      {
        'id': 'source',
        'name': 'Source',
        'playlists': [playlist],
      },
    ];
    userPlaylistFolders.value = folders;
    await tester.runAsync(
      () => Hive.box('user').put('playlistFolders', folders),
    );

    expect(
      movePlaylistToFolder(playlist, 'missing', context),
      AppLocalizations.of(context)!.error,
    );

    expect(userPlaylistFolders.value.single['playlists'], [playlist]);
    expect(folders.single['playlists'], [playlist]);
    expect(
      (Hive.box('user').get('playlistFolders') as List).single['playlists'],
      [playlist],
    );
  });

  testWidgets(
    'moving a playlist uses its current contents without mutating snapshots',
    (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(),
        ),
      );
      final context = tester.element(find.byType(Scaffold));
      final stored = {
        'ytid': 'custom',
        'source': 'user-created',
        'list': [
          {'ytid': 'new-song'},
        ],
      };
      final stale = {...stored, 'list': <Map>[]};
      final previous = <Map>[
        {
          'id': 'source',
          'name': 'Source',
          'playlists': [stored],
        },
        {'id': 'target', 'name': 'Target', 'playlists': <Map>[]},
      ];
      userPlaylistFolders.value = previous;

      final result = await tester.runAsync(() async {
        final result = movePlaylistToFolder(stale, 'target', context);
        await Future<void>.delayed(Duration.zero);
        await Hive.box('user').flush();
        return result;
      });
      expect(result, 'Added successfully!');

      expect(previous.first['playlists'], [stored]);
      expect(previous.last['playlists'], isEmpty);
      expect(userPlaylistFolders.value.first['playlists'], isEmpty);
      expect(userPlaylistFolders.value.last['playlists'], [stored]);
      final persisted = Hive.box('user').get('playlistFolders') as List;
      expect(persisted.first['playlists'], isEmpty);
      expect(persisted.last['playlists'], [stored]);
    },
  );

  testWidgets('a YouTube playlist can move into a folder and back', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(),
      ),
    );
    final context = tester.element(find.byType(Scaffold));
    final playlist = {'ytid': 'youtube-id', 'source': 'user-youtube'};
    userPlaylists.value = ['youtube-id'];
    userPlaylistFolders.value = [
      {'id': 'folder', 'name': 'Folder', 'playlists': <Map>[]},
    ];

    await tester.runAsync(() async {
      movePlaylistToFolder(playlist, 'folder', context);
      await Future<void>.delayed(Duration.zero);
      await Hive.box('user').flush();
    });
    expect(userPlaylists.value, isEmpty);
    expect(userPlaylistFolders.value.single['playlists'], [playlist]);

    await tester.runAsync(() async {
      movePlaylistToFolder(playlist, null, context);
      await Future<void>.delayed(Duration.zero);
      await Hive.box('user').flush();
    });
    expect(userPlaylists.value, ['youtube-id']);
    expect(userPlaylistFolders.value.single['playlists'], isEmpty);
    expect(Hive.box('user').get('playlists'), ['youtube-id']);
  });

  test(
    'renaming and removing playlists leave earlier folder snapshots intact',
    () {
      final playlist = {
        'ytid': 'custom',
        'source': 'user-created',
        'list': <dynamic>[],
      };
      final original = <Map>[
        {
          'id': 'folder',
          'name': 'Before',
          'playlists': [playlist],
        },
      ];
      userPlaylistFolders.value = original;

      expect(
        renamePlaylistFolder('folder', 'After'),
        'Folder updated successfully',
      );
      expect(original.single['name'], 'Before');
      final renamed = userPlaylistFolders.value;
      removeUserCustomPlaylist(playlist);
      expect(renamed.single['playlists'], [playlist]);
      expect(userPlaylistFolders.value.single['playlists'], isEmpty);
    },
  );
}
