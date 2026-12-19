import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/crossfade.dart';
import 'package:musify/services/settings_manager.dart';

/// A fake just_audio platform that records what the app asks the player to do.
///
/// It behaves like ExoPlayer for a playlist: when more than one source is in
/// the player playlist, reaching the end of the current item advances the
/// current index in the same player. Only a one-item playlist reaches
/// [ProcessingStateMessage.completed].
class _FakeJustAudioPlatform extends JustAudioPlatform {
  final List<_FakePlayer> players = [];

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    final player = _FakePlayer(request.id);
    players.add(player);
    return player;
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(DisposePlayerRequest request) =>
      Future.value(DisposePlayerResponse());

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(
    DisposeAllPlayersRequest request,
  ) => Future.value(DisposeAllPlayersResponse());
}

class _FakePlayer extends AudioPlayerPlatform {
  _FakePlayer(super.id);

  final StreamController<PlaybackEventMessage> _events =
      StreamController<PlaybackEventMessage>.broadcast();
  final StreamController<PlayerDataMessage> _data =
      StreamController<PlayerDataMessage>.broadcast();
  final List<AudioSourceMessage> children = [];
  final List<int> insertIndices = [];
  int loadCalls = 0;
  int playCalls = 0;
  int currentIndex = 0;
  Duration position = Duration.zero;
  Duration duration = const Duration(seconds: 2);
  bool disposed = false;

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  @override
  Stream<PlayerDataMessage> get playerDataMessageStream => _data.stream;

  void emitEvent({
    required ProcessingStateMessage state,
    int? index,
    Duration? at,
  }) {
    if (disposed) return;
    _events.add(
      PlaybackEventMessage(
        processingState: state,
        updateTime: DateTime.now(),
        updatePosition: at ?? position,
        bufferedPosition: duration,
        duration: duration,
        icyMetadata: null,
        currentIndex: index ?? currentIndex,
        androidAudioSessionId: null,
      ),
    );
  }

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    loadCalls++;
    final source = request.audioSourceMessage;
    children
      ..clear()
      ..addAll(
        source is ConcatenatingAudioSourceMessage ? source.children : [source],
      );
    currentIndex = request.initialIndex ?? 0;
    if (currentIndex >= children.length && children.isNotEmpty) {
      currentIndex = children.length - 1;
    }
    position = request.initialPosition ?? Duration.zero;
    final index = currentIndex;
    final at = position;
    unawaited(
      Future<void>.microtask(
        () => emitEvent(
          state: ProcessingStateMessage.ready,
          index: index,
          at: at,
        ),
      ),
    );
    return LoadResponse(duration: duration);
  }

  @override
  Future<ConcatenatingInsertAllResponse> concatenatingInsertAll(
    ConcatenatingInsertAllRequest request,
  ) async {
    insertIndices.add(request.index);
    children.insertAll(request.index, request.children);
    return ConcatenatingInsertAllResponse();
  }

  @override
  Future<ConcatenatingRemoveRangeResponse> concatenatingRemoveRange(
    ConcatenatingRemoveRangeRequest request,
  ) async {
    if (request.startIndex < children.length) {
      final end = request.endIndex > children.length
          ? children.length
          : request.endIndex;
      children.removeRange(request.startIndex, end);
    }
    if (children.isNotEmpty && currentIndex >= children.length) {
      currentIndex = children.length - 1;
    }
    return ConcatenatingRemoveRangeResponse();
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async {
    playCalls++;
    unawaited(
      Future<void>.microtask(() {
        if (disposed) return;
        _data.add(PlayerDataMessage(playing: true));
        emitEvent(state: ProcessingStateMessage.ready);
      }),
    );
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    unawaited(
      Future<void>.microtask(() {
        if (disposed) return;
        _data.add(PlayerDataMessage(playing: false));
        emitEvent(state: ProcessingStateMessage.ready);
      }),
    );
    return PauseResponse();
  }

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    if (request.index != null) currentIndex = request.index!;
    if (request.position != null) position = request.position!;
    final index = currentIndex;
    final at = position;
    unawaited(
      Future<void>.microtask(
        () => emitEvent(
          state: ProcessingStateMessage.ready,
          index: index,
          at: at,
        ),
      ),
    );
    return SeekResponse();
  }

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) async =>
      SetVolumeResponse();

  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) async =>
      SetSpeedResponse();

  @override
  Future<SetPitchResponse> setPitch(SetPitchRequest request) async =>
      SetPitchResponse();

  @override
  Future<SetSkipSilenceResponse> setSkipSilence(
    SetSkipSilenceRequest request,
  ) async => SetSkipSilenceResponse();

  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest request) async =>
      SetLoopModeResponse();

  @override
  Future<SetShuffleModeResponse> setShuffleMode(
    SetShuffleModeRequest request,
  ) async => SetShuffleModeResponse();

  @override
  Future<SetShuffleOrderResponse> setShuffleOrder(
    SetShuffleOrderRequest request,
  ) async => SetShuffleOrderResponse();

  @override
  Future<SetAutomaticallyWaitsToMinimizeStallingResponse>
  setAutomaticallyWaitsToMinimizeStalling(
    SetAutomaticallyWaitsToMinimizeStallingRequest request,
  ) async => SetAutomaticallyWaitsToMinimizeStallingResponse();

  @override
  Future<SetAndroidAudioAttributesResponse> setAndroidAudioAttributes(
    SetAndroidAudioAttributesRequest request,
  ) async => SetAndroidAudioAttributesResponse();

  @override
  Future<DisposeResponse> dispose(DisposeRequest request) async {
    disposed = true;
    await _events.close();
    await _data.close();
    return DisposeResponse();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late File firstFile;
  late File secondFile;
  late _FakeJustAudioPlatform fake;
  late MusifyAudioHandler handler;

  Future<void> waitFor(
    bool Function() condition, {
    Duration timeout = const Duration(seconds: 2),
    String reason = 'Condition was not met',
  }) async {
    final end = DateTime.now().add(timeout);
    while (!condition()) {
      if (DateTime.now().isAfter(end)) fail(reason);
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('musify_gapless');
    Hive.init(directory.path);
    for (final name in ['settings', 'user', 'userNoBackup', 'cache']) {
      await Hive.openBox(name);
    }
    firstFile = File('${directory.path}/first.m4a');
    secondFile = File('${directory.path}/second.m4a');
    await firstFile.writeAsBytes([0, 1, 2]);
    await secondFile.writeAsBytes([0, 1, 2]);
  });

  tearDownAll(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    fake = _FakeJustAudioPlatform();
    JustAudioPlatform.instance = fake;
    offlineMode.value = true;
    playNextSongAutomatically.value = false;
    repeatNotifier.value = AudioServiceRepeatMode.none;
    shuffleNotifier.value = false;
    crossfadeEnabled.value = true;
    sleepTimerNotifier.value = null;
    handler = MusifyAudioHandler();
    await Future<void>.delayed(const Duration(milliseconds: 100));
  });

  tearDown(() async {
    await handler.audioPlayer.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    debugDefaultTargetPlatformOverride = null;
  });

  Map<String, dynamic> song(String ytid, String title, File file) => {
    'ytid': ytid,
    'title': title,
    'artist': 'Album Artist',
    'audioPath': file.path,
    'highResImage': '',
    'lowResImage': '',
    'isLive': false,
  };

  Map<String, dynamic> album() => {
    'ytid': 'MPREgaplessAlbum',
    'title': 'Running Together',
    'artist': 'Album Artist',
    'isAlbum': true,
    'source': 'youtube-album',
    'list': [
      song('first', 'First', firstFile),
      song('second', 'Second', secondFile),
    ],
  };

  test('grouping comes from the album the user pressed play on', () {
    final group = albumGaplessGroup(album());
    expect(group, isNotNull);
    expect(group, albumGaplessGroup(album()));
    expect(group, isNot(albumGaplessGroup({'title': 'A playlist'})));

    final first = song('first', 'First', firstFile)..['gaplessGroup'] = group;
    final second = song('second', 'Second', secondFile)
      ..['gaplessGroup'] = group;
    final unrelated = song('third', 'Third', secondFile)
      ..['gaplessGroup'] = 'another-album';
    expect(isGaplessPair(fromSong: first, toSong: second), true);
    expect(isGaplessPair(fromSong: second, toSong: unrelated), false);
  });

  test('next album track is in the same player playlist before the current one '
      'ends, so the hand-over needs no reload and no new play request', () async {
    await handler.playPlaylistSong(
      playlist: album(),
      songIndex: 0,
      shuffle: false,
    );
    await waitFor(
      () => fake.players.isNotEmpty && fake.players.single.playCalls >= 1,
      reason: 'The first track did not start',
    );
    final player = fake.players.single;

    // Give the handler time to add the next album track to the playlist
    // while track one is still playing.
    await waitFor(
      () => player.children.length > 1,
      timeout: const Duration(milliseconds: 800),
      reason:
          'The next album track was never added to the playing playlist '
          'before the current track ended (children=${player.children.length})',
    );
    expect(player.children.length, 2);
    expect(player.insertIndices, contains(1));
    expect(player.loadCalls, 1);

    // ExoPlayer reaches the end of item 0 and moves to item 1 itself.
    player
      ..position = Duration.zero
      ..currentIndex = 1
      ..emitEvent(
        state: ProcessingStateMessage.ready,
        index: 1,
        at: Duration.zero,
      );

    await waitFor(
      () => handler.currentQueueIndex == 1,
      reason: 'The handler did not follow the player to the second track',
    );
    expect(handler.mediaItem.value?.title, 'Second');
    expect(
      player.loadCalls,
      1,
      reason:
          'The player was reloaded between two album tracks (this is the gap)',
    );
    expect(
      player.playCalls,
      1,
      reason: 'Playback was restarted between two album tracks',
    );
    expect(fake.players.length, 1);
  });
}
