import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:just_audio/just_audio.dart';
import 'package:musify/services/listening_stats_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/utilities/listening_stats_utils.dart';

void main() {
  group('buffering', _bufferingTests);
  group('end of queue', _endOfQueueTests);
}

void _bufferingTests() {
  late Directory dir;
  late DateTime now;
  late ListeningStatsService stats;
  final song = {'ytid': 'track', 'title': 'Track', 'duration': 300};
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('zenify_stats_gaps');
    Hive.init(dir.path);
    await Hive.openBox('settings');
    await Hive.openBox('user');
    wrappedEnabled.value = true;
    now = DateTime(2026, 10, 29, 12);
    stats = ListeningStatsService(now: () => now);
  });
  tearDown(() async {
    await stats.flush();
    await Hive.close();
    await dir.delete(recursive: true);
  });
  int seconds() => stats.monthStats('2026-10')?['totalSeconds'] as int? ?? 0;
  void advance(int seconds) => now = now.add(Duration(seconds: seconds));
  void state(bool playing, ProcessingState processing) =>
      stats.handlePlayerStateForListeningStats(
        PlayerState(playing, processing),
        currentSong: song,
      );

  test(
    'buffering/loading never count, even at explicit playback checkpoints',
    () {
      stats.startListeningSession(song);
      state(true, ProcessingState.ready);
      advance(10);
      state(true, ProcessingState.buffering);
      expect(seconds(), 10);
      advance(100);
      stats.recordListeningSessionProgress(wasPlaying: true);
      expect(seconds(), 10);
      state(true, ProcessingState.loading);
      advance(20);
      stats.recordListeningSessionProgress(wasPlaying: true);
      expect(seconds(), 10);
      state(true, ProcessingState.ready);
      advance(5);
      state(false, ProcessingState.ready);
      expect(seconds(), 15);
      advance(60);
      stats.finishListeningSession(countCurrentTick: true, wasPlaying: true);
      expect(seconds(), 15);
    },
  );

  test(
    'a prepared paused source waits for actual playback before counting',
    () {
      stats.startListeningSession(song, isPlaying: false);
      advance(90);
      stats.recordListeningSessionProgress(wasPlaying: true);
      expect(seconds(), 0);
      state(true, ProcessingState.ready);
      advance(12);
      state(true, ProcessingState.completed);
      expect(seconds(), 12);
      advance(100);
      stats.finishListeningSession(countCurrentTick: true, wasPlaying: true);
      expect(seconds(), 12);
    },
  );

  test('a track already ready and playing when its session starts counts', () {
    final ready = PlayerState(true, ProcessingState.ready);
    // The ready event can arrive while the previous session is still active.
    state(ready.playing, ready.processingState);
    stats
      ..finishListeningSession(countCurrentTick: true)
      ..startListeningSession(
        song,
        isPlaying:
            ready.playing && ready.processingState == ProcessingState.ready,
      );
    advance(45);
    stats.recordListeningSessionProgress(wasPlaying: true);
    expect(seconds(), 45);
    expect(stats.monthStats('2026-10')!['songs']['track']['playCount'], 1);
  });
}

/// Regression test for gokadzev/Musify#953: after the last song in the queue
/// completes, just_audio keeps `playing == true`, and the resulting
/// `PlayerState(playing: true, completed)` event must not start a new
/// listening session that keeps counting idle wall-clock time.
void _endOfQueueTests() {
  late Directory dir;
  final song = {'ytid': 'aaa', 'title': 'A', 'artist': 'x', 'duration': 5};

  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('musify_stats_test');
    Hive.init(dir.path);
    await Hive.openBox('settings');
    await Hive.openBox('user');
    wrappedEnabled.value = true;
  });

  tearDownAll(() async {
    await Hive.close();
    await dir.delete(recursive: true);
  });

  int monthTotal(ListeningStatsService service) {
    final month = service.monthStats(listeningStatsMonthKey(DateTime.now()));
    return monthTotalSeconds(Map<String, dynamic>.from(month ?? const {}));
  }

  Future<void> tick() => Future<void>.delayed(const Duration(seconds: 1));

  test('idle time after the queue ends is not counted', () async {
    final service = ListeningStatsService()
      ..startListeningSession(song, duration: const Duration(seconds: 5))
      ..handlePlayerStateForListeningStats(
        PlayerState(true, ProcessingState.ready),
        currentSong: song,
      );
    await tick();

    // processingStateStream -> completed (audio_service finishes the session).
    service.finishListeningSession(countCurrentTick: true, wasPlaying: true);
    final listened = monthTotal(service);
    expect(listened, greaterThanOrEqualTo(1));

    // playerStateStream -> (playing: true, completed).
    service.handlePlayerStateForListeningStats(
      PlayerState(true, ProcessingState.completed),
      currentSong: song,
    );
    await tick();
    await tick();

    // App backgrounded / paused while the player still reports playing.
    service
      ..recordListeningSessionProgress(wasPlaying: true)
      ..handlePlayerStateForListeningStats(
        PlayerState(false, ProcessingState.completed),
        currentSong: song,
      );

    expect(monthTotal(service), listened);
  });

  test(
    'a completed event before the session is finished stops counting',
    () async {
      final service = ListeningStatsService();
      final before = monthTotal(service);

      service.startListeningSession(song, duration: const Duration(seconds: 5));
      await tick();

      // Completed arrives while the session is still open: counts the final
      // tick, then the session must stay frozen until it is finished.
      service.handlePlayerStateForListeningStats(
        PlayerState(true, ProcessingState.completed),
        currentSong: song,
      );
      final afterCompleted = monthTotal(service);
      expect(afterCompleted, greaterThanOrEqualTo(before + 1));

      await tick();
      await tick();
      service.finishListeningSession(countCurrentTick: true);

      expect(monthTotal(service), afterCompleted);
    },
  );

  test('replaying after completion starts counting again', () async {
    final service = ListeningStatsService();
    final before = monthTotal(service);

    service.handlePlayerStateForListeningStats(
      PlayerState(true, ProcessingState.completed),
      currentSong: song,
    );
    await tick();
    expect(monthTotal(service), before);

    // playAgain(): new session, then the player reports ready + playing.
    service
      ..startListeningSession(song, duration: const Duration(seconds: 5))
      ..handlePlayerStateForListeningStats(
        PlayerState(true, ProcessingState.ready),
        currentSong: song,
      );
    await tick();
    service.recordListeningSessionProgress();

    expect(monthTotal(service), greaterThanOrEqualTo(before + 1));
  });
}
