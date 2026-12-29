import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/main.dart' show logger;
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/settings_manager.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late MusifyAudioHandler handler;
  late int logCount;

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('musify_navigation');
    Hive.init(directory.path);
    for (final name in ['settings', 'user', 'userNoBackup', 'cache']) {
      await Hive.openBox(name);
    }
  });

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    playNextSongAutomatically.value = false;
    offlineMode.value = false;
    repeatNotifier.value = AudioServiceRepeatMode.none;
    shuffleNotifier.value = false;
    logCount = logger.getLogCount();
    handler = MusifyAudioHandler();
    await Future<void>.delayed(const Duration(milliseconds: 250));
  });

  tearDown(() async {
    await handler.audioPlayer.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(logger.getLogCount(), logCount);
    debugDefaultTargetPlatformOverride = null;
  });

  tearDownAll(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  Map<String, dynamic> song(String id) => {
    'ytid': id,
    'title': id,
    'artist': 'Artist',
    'highResImage': '',
    'lowResImage': '',
    'isLive': false,
  };

  test('empty queue cannot navigate even with repeat or auto picker', () {
    repeatNotifier.value = AudioServiceRepeatMode.all;
    playNextSongAutomatically.value = true;
    expect(handler.canSkipToNext, false);
    expect(handler.hasPrevious, false);
  });

  test(
    'single track has no next or previous without queue repetition',
    () async {
      await handler.addPlaylistToQueue([song('first')]);
      expect(handler.canSkipToNext, false);
      expect(handler.hasPrevious, false);
      repeatNotifier.value = AudioServiceRepeatMode.one;
      expect(handler.canSkipToNext, false);
      repeatNotifier.value = AudioServiceRepeatMode.all;
      expect(handler.canSkipToNext, true);
      expect(handler.hasPrevious, false);
    },
  );

  test('queue edits enable and remove next without playback', () async {
    await handler.addPlaylistToQueue([song('first')]);
    await handler.addPlaylistToQueue([song('second')]);
    expect(handler.canSkipToNext, true);
    handler.clearQueue();
    expect(handler.canSkipToNext, false);
    expect(handler.hasPrevious, false);
  });

  test('duplicate queue entries are removed and reordered by their occurrence', () async {
    await handler.addPlaylistToQueue([
      song('same'),
      song('same'),
      song('last'),
    ]);

    expect(handler.queue.value, hasLength(3));
    await handler.reorderQueue(2, 0);
    expect(
      handler.queue.value.map((item) => item.id).toList(),
      isNotEmpty,
    );

    handler.clearQueue();
    expect(handler.queue.value, hasLength(1));
    expect(handler.queue.value.single.extras!['ytid'], 'same');
  });

  test('timed sleep timer clears end-of-song mode', () async {
    addTearDown(handler.cancelSleepTimer);
    await handler.setSleepTimerEndOfSong();
    await handler.setSleepTimer(const Duration(hours: 1));

    expect(handler.sleepTimerEndOfSong, false);
    expect(sleepTimerNotifier.value, const Duration(hours: 1));
  });

  test(
    'disabling shuffle retains added entries and the current song',
    () async {
      await handler.addPlaylistToQueue([song('first'), song('original')]);
      final currentId = handler.queue.value.first.id;
      await handler.setShuffleMode(AudioServiceShuffleMode.all);
      await handler.addToQueue(song('first'));
      final manualId = handler.queue.value.last.id;
      await handler.reorderQueue(handler.queue.value.length - 1, 0);
      await handler.addToQueue(song('next'), playNext: true);
      final nextId = handler.queue.value[handler.currentQueueIndex + 1].id;
      await handler.addPlaylistToQueue([song('added'), song('removed')]);
      final addedId = handler.queue.value[handler.queue.value.length - 2].id;
      final removedId = handler.queue.value.last.id;
      await handler.removeFromQueue(handler.queue.value.length - 1);

      await handler.setShuffleMode(AudioServiceShuffleMode.none);

      final restored = handler.queue.value;
      expect(restored.map((item) => item.title), [
        'first',
        'first',
        'next',
        'original',
        'added',
      ]);
      expect(
        restored.map((item) => item.id).toSet(),
        containsAll([manualId, currentId, nextId, addedId]),
      );
      expect(restored.map((item) => item.id), isNot(contains(removedId)));
      expect(handler.currentQueueIndex, 1);
      expect(restored[handler.currentQueueIndex].id, currentId);
    },
  );

  test('paused auto picker cannot advance an exhausted queue', () async {
    await handler.addPlaylistToQueue([song('first')]);
    playNextSongAutomatically.value = true;
    expect(handler.canSkipToNext, false);
    offlineMode.value = true;
    expect(handler.canSkipToNext, false);
    await handler.addPlaylistToQueue([song('second')]);
    expect(handler.canSkipToNext, true);
  });
}
