import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/services/audio_service_android_auto.dart';
import 'package:musify/services/common_services.dart';
import 'package:musify/services/offline_downloads_service.dart';
import 'package:musify/services/settings_manager.dart';

void main() {
  late Directory temporaryDirectory;
  late _FakeAndroidAutoHost host;
  late AndroidAutoBrowser browser;

  setUpAll(() async {
    temporaryDirectory = await Directory.systemTemp.createTemp(
      'musify_android_auto_test',
    );
    Hive.init(temporaryDirectory.path);
    await Hive.openBox('user');
    await Hive.openBox('userNoBackup');
    await Hive.openBox('settings');
  });

  setUp(() {
    host = _FakeAndroidAutoHost();
    browser = AndroidAutoBrowser(host);
    userLikedSongsList.value = [];
    userOfflineSongs.value = [];
    userRecentlyPlayed.value = [];
    offlineMode.value = false;
  });

  tearDownAll(() async {
    await Hive.close();
    await temporaryDirectory.delete(recursive: true);
  });

  test('browsable root exposes the expected categories', () async {
    final children = await browser.children(AudioService.browsableRootId);

    expect(children.map((item) => item.id), [
      'current_queue',
      'liked_songs',
      'playlists',
      'offline_songs',
      'recently_played',
    ]);
    expect(children.every((item) => item.playable == false), isTrue);
  });

  test('queue item media IDs resolve back to their song', () async {
    host.queue.add(_song());

    final queueItems = await browser.children('current_queue');
    expect(queueItems, hasLength(1));
    expect(queueItems.single.id, 'song:current_queue:entry-1');
    expect(queueItems.single.playable, isTrue);

    final resolved = await browser.mediaItemForId(queueItems.single.id);
    expect(resolved?.id, 'song:current_queue:entry-1');
    expect(resolved?.title, 'Song');
  });

  test('prepareFromId publishes the resolved item through the host', () async {
    host.queue.add(_song());

    await browser.prepareFromId('song:current_queue:entry-1');

    expect(host.preparedItem?.id, 'song:current_queue:entry-1');
    expect(host.preparedItem?.title, 'Song');
  });

  test(
    'duplicate playlist songs have distinct IDs and play by occurrence',
    () async {
      userLikedSongsList.value = [
        _song(),
        {..._song(), 'title': 'Second occurrence'},
      ];

      final children = await browser.children('liked_songs');
      expect(children, hasLength(2));
      expect(children[0].id, isNot(children[1].id));

      final resolved = await browser.mediaItemForId(children[1].id);
      expect(resolved?.title, 'Second occurrence');
      expect(resolved?.id, children[1].id);
      expect(await browser.playFromMediaId(children[1].id), isTrue);
      expect(host.playedSongIndex, 1);
    },
  );
}

Map<String, dynamic> _song() => {
  'ytid': 'video-1',
  'id': 'video-1',
  'title': 'Song',
  'artist': 'Artist',
  'highResImage': 'https://example.com/song.jpg',
  'lowResImage': 'https://example.com/song-small.jpg',
  'isLive': false,
};

class _FakeAndroidAutoHost implements AndroidAutoHost {
  final List<Map> queue = [];
  MediaItem? preparedItem;
  int? playedSongIndex;

  @override
  List<Map> get browserQueue => queue;

  @override
  Stream<List<MediaItem>> get browserQueueStream => const Stream.empty();

  @override
  Map? latestResumableSong() => queue.isEmpty ? null : queue.first;

  @override
  Map<String, dynamic>? normaliseResumableSong(Map song) {
    final ytid = song['ytid']?.toString();
    if (ytid == null || ytid.isEmpty) return null;
    return {
      ...Map<String, dynamic>.from(song),
      'id': ytid,
      'ytid': ytid,
      'highResImage': song['highResImage'] ?? song['lowResImage'] ?? '',
      'lowResImage': song['lowResImage'] ?? song['highResImage'] ?? '',
      'isLive': song['isLive'] ?? false,
    };
  }

  @override
  Future<void> playResumableSong(Map song) =>
      playBrowserPlaylist([song], songIndex: 0);

  @override
  String ensureBrowserQueueEntryId(Map song) => 'entry-1';

  @override
  void logBrowserError(
    String message, {
    Object? error,
    StackTrace? stackTrace,
  }) {}

  @override
  Future<void> resumeAudio() async {}

  @override
  Future<void> skipToQueueItem(int index) async {}

  @override
  Future<void> playBrowserPlaylist(
    List<Map> songs, {
    required int songIndex,
  }) async {
    playedSongIndex = songIndex;
  }

  @override
  void publishPreparedBrowserItem(MediaItem item) {
    preparedItem = item;
  }
}
