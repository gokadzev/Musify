import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:dbus/dbus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:media_kit/media_kit.dart';
import 'package:musify/constants/clients.dart';
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/common_services.dart';
import 'package:musify/services/linux_media_controls.dart';
import 'package:musify/services/listening_stats_service.dart';
import 'package:musify/services/offline_downloads_service.dart';
import 'package:musify/services/playlist_download_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/utilities/listening_stats_utils.dart';
import 'package:musify/utilities/platform_utils.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

import '../support/audio_fixture.dart';

class _DelayedAudioHandler extends MusifyAudioHandler {
  String? delayedSongId;
  String? invalidSourceSongId;
  bool interceptSponsorBlock = false;
  int sponsorBlockLookups = 0;
  Future<AudioSource?>? sponsorBlockResponse;
  final sourceRequested = Completer<void>();
  final releaseSource = Completer<void>();

  @override
  Future<AudioSource?> buildAudioSource(
    Map song,
    String songUrl,
    bool isOffline, {
    Map<String, String>? headers,
  }) async {
    if (song['ytid'] == invalidSourceSongId) return null;
    if (song['ytid'] == delayedSongId) {
      sourceRequested.complete();
      await releaseSource.future;
    }
    return super.buildAudioSource(song, songUrl, isOffline, headers: headers);
  }

  @override
  Future<AudioSource?> checkIfSponsorBlockIsAvailable(
    UriAudioSource audioSource,
    String songId, {
    Duration? songDuration,
  }) {
    sponsorBlockLookups++;
    if (sponsorBlockResponse != null) return sponsorBlockResponse!;
    if (interceptSponsorBlock) return Future.value();
    return super.checkIfSponsorBlockIsAvailable(
      audioSource,
      songId,
      songDuration: songDuration,
    );
  }
}

void main() {
  final library = Platform.environment['MUSIFY_TEST_LIBMPV'];
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late File wav;
  late _DelayedAudioHandler handler;
  LinuxMediaControls? controls;
  DBusServer? bus;
  DBusClient? observer;
  DBusRemoteObject? remote;
  late List<Object> errors;
  const playerInterface = LinuxMediaControls.playerInterface;

  Future<void> waitFor(bool Function() condition) async {
    final timeout = DateTime.now().add(const Duration(seconds: 5));
    while (!condition()) {
      if (DateTime.now().isAfter(timeout)) fail('Player state did not settle');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Future<void> navigate(String command) async {
    if (remote != null) {
      await remote!.callMethod(
        playerInterface,
        command,
        [],
        replySignature: DBusSignature(''),
      );
    } else if (command == 'Next') {
      await handler.skipToNext(playWhenReady: handler.shouldContinuePlayback);
    } else {
      await handler.skipToPrevious(
        playWhenReady: handler.shouldContinuePlayback,
      );
    }
  }

  Future<void> loadQueue() async {
    Map<String, dynamic> song(String id) => {
      'ytid': id,
      'title': id,
      'artist': 'Native test',
      'audioPath': wav.path,
      'highResImage': '',
      'lowResImage': '',
      'isLive': false,
    };
    await handler.addPlaylistToQueue([song('first'), song('second')]);
    await handler.skipToSong(0);
    await waitFor(() => handler.audioPlayer.playing);
    await handler.pause();
    await waitFor(() => !handler.playbackState.value.playing);
  }

  void delaySource(String songId) {
    final previousSponsorBlock = sponsorBlockSupport.value;
    sponsorBlockSupport.value = false;
    handler.delayedSongId = songId;
    addTearDown(() {
      sponsorBlockSupport.value = previousSponsorBlock;
      if (!handler.releaseSource.isCompleted) {
        handler.releaseSource.complete();
      }
    });
  }

  Future<bool> playTestRadio() => handler.playRadioStream(
    id: 'station',
    name: 'Radio station',
    streamUrl: wav.uri.toString(),
    image: '',
  );

  ({Future<void> started, void Function() release}) delayManifest(String id) {
    final oldManifestOf = manifestOf;
    final oldOfflineMode = offlineMode.value;
    final started = Completer<void>();
    final response = Completer<StreamManifestWithHeaders?>();
    offlineMode.value = false;
    manifestOf = (songId) {
      expect(songId, id);
      started.complete();
      return response.future;
    };
    addTearDown(() {
      manifestOf = oldManifestOf;
      offlineMode.value = oldOfflineMode;
      if (!response.isCompleted) response.complete(null);
    });
    return (
      started: started.future,
      release: () => response.complete((
        manifest: StreamManifest([
          AudioOnlyStreamInfo.fromJson({
            'videoId': {'value': id},
            'tag': 140,
            'url': 'https://example.com/audio',
            'container': {'name': 'mp4'},
            'size': {'totalBytes': 100},
            'bitrate': {'bitsPerSecond': 128000},
            'audioCodec': 'mp4a',
            'qualityLabel': 'AUDIO_QUALITY_MEDIUM',
            'fragments': [],
            'codec': 'audio/mp4',
            'audioTrack': null,
          }),
        ]),
        headers: <String, String>{},
      )),
    );
  }

  group(
    'real desktop handler',
    () {
      setUpAll(() async {
        NativePlayer.test = true;
        JustAudioMediaKit.ensureInitialized(libmpv: library);
        directory = await Directory.systemTemp.createTemp(
          'musify_native_handler',
        );
        Hive.init(directory.path);
        for (final name in ['settings', 'user', 'userNoBackup', 'cache']) {
          await Hive.openBox(name);
        }
        wav = File('${directory.path}/silence.wav');
        await wav.writeAsBytes(silentWav(size: 320000));
      });
      tearDownAll(() async {
        await Future<void>.delayed(const Duration(seconds: 2));
        await Hive.close();
        await directory.delete(recursive: true);
      });
      setUp(() async {
        debugDefaultTargetPlatformOverride = isWindowsPlatform
            ? TargetPlatform.windows
            : TargetPlatform.linux;
        offlineMode.value = true;
        playNextSongAutomatically.value = false;
        repeatNotifier.value = AudioServiceRepeatMode.none;
        handler = _DelayedAudioHandler();
        await handler.setVolume(0);
        errors = [];
        if (isLinuxPlatform) {
          bus = DBusServer();
          final address = await bus!.listenAddress(
            DBusAddress.unix(dir: directory),
          );
          observer = DBusClient(address);
          controls = LinuxMediaControls(
            handler: handler,
            skipToNext: () => handler.skipToNext(
              playWhenReady: handler.shouldContinuePlayback,
            ),
            skipToPrevious: () => handler.skipToPrevious(
              playWhenReady: handler.shouldContinuePlayback,
            ),
            bus: DBusClient(address),
            name: 'org.mpris.MediaPlayer2.musify.native',
            volume: () => handler.volume,
            volumeStream: handler.volumeStream,
            setVolume: handler.setVolume,
            canGoNext: () => handler.canSkipToNext,
            canGoPrevious: () => handler.hasPrevious,
            position: () => handler.audioPlayer.position,
            onError: (error, _) => errors.add(error),
          );
          await controls!.start();
          remote = DBusRemoteObject(
            observer!,
            name: controls!.name,
            path: controls!.path,
          );
        }
        await loadQueue();
      });
      tearDown(() async {
        await controls?.dispose();
        await observer?.close();
        await bus?.close();
        controls = null;
        observer = null;
        bus = null;
        remote = null;
        await handler.stop();
        await handler.audioPlayer.dispose();
        debugDefaultTargetPlatformOverride = null;
        expect(errors, isEmpty);
      });

      test(
        'an auto-marked playlist plays past malformed offline entries',
        () async {
          final previousSongs = userOfflineSongs.value;
          final previousPlaylists =
              offlinePlaylistService.offlinePlaylists.value;
          userOfflineSongs.value = [
            42,
            {'ytid': 'offline-song', 'audioPath': wav.path},
          ];
          addTearDown(() {
            userOfflineSongs.value = previousSongs;
            offlinePlaylistService.offlinePlaylists.value = previousPlaylists;
          });

          offlinePlaylistService.checkAndAutoMarkOffline({
            'ytid': 'offline-playlist',
            'title': 'Offline playlist',
            'list': [
              {
                'ytid': 'offline-song',
                'title': 'Offline song',
                'artist': 'Native test',
                'highResImage': '',
                'lowResImage': '',
                'isLive': false,
              },
            ],
          });
          final playlist = offlinePlaylistService.getOfflinePlaylist(
            'offline-playlist',
          );
          expect(playlist, isNotNull);

          await handler.playPlaylistSong(playlist: playlist, songIndex: 0);
          await waitFor(
            () =>
                handler.mediaItem.value?.title == 'Offline song' &&
                handler.audioPlayer.playing,
          );
        },
      );

      test('paused Next and Previous never start playback', () async {
        final playing = <bool>[];
        final states = handler.audioPlayer.playingStream.listen(playing.add);
        addTearDown(states.cancel);
        await navigate('Next');
        expect(handler.currentQueueIndex, 1);
        expect(handler.mediaItem.value!.title, 'second');
        expect(handler.audioPlayer.playing, false);
        await navigate('Previous');
        expect(handler.currentQueueIndex, 0);
        expect(handler.mediaItem.value!.title, 'first');
        expect(handler.audioPlayer.playing, false);
        expect(playing, isNot(contains(true)));
        await handler.play();
        await waitFor(() => handler.audioPlayer.playing);
        expect(handler.currentQueueIndex, 0);
      });

      test('playing Next and Previous continue playback', () async {
        await handler.play();
        await waitFor(() => handler.audioPlayer.playing);
        await navigate('Next');
        expect(handler.currentQueueIndex, 1);
        expect(handler.audioPlayer.playing, true);
        await navigate('Previous');
        expect(handler.currentQueueIndex, 0);
        expect(handler.audioPlayer.playing, true);
      });

      test('pause during an automatic advance stays paused', () async {
        await handler.play();
        await waitFor(() => handler.audioPlayer.playing);
        delaySource('second');
        final advance = handler.skipToNext();
        await handler.sourceRequested.future.timeout(
          const Duration(seconds: 5),
        );
        await handler.pause();
        handler.releaseSource.complete();
        await advance;

        await waitFor(
          () =>
              handler.audioPlayer.processingState == ProcessingState.ready &&
              !handler.audioPlayer.playing,
        );
        expect(handler.currentQueueIndex, 1);
        expect(handler.mediaItem.value!.title, 'second');
      });

      test(
        'current song keeps playing while the next source is prepared',
        () async {
          await handler.play();
          await waitFor(() => handler.audioPlayer.playing);
          delaySource('second');
          final next = handler.skipToNext();
          await handler.sourceRequested.future.timeout(
            const Duration(seconds: 5),
          );

          final position = handler.audioPlayer.position;
          await waitFor(() => handler.audioPlayer.position > position);
          expect(handler.audioPlayer.playing, isTrue);
          expect(
            (handler.audioPlayer.sequenceState.currentSource!.tag as MediaItem)
                .title,
            'first',
          );

          handler.releaseSource.complete();
          await next;
          await waitFor(
            () =>
                handler.audioPlayer.playing &&
                (handler.audioPlayer.sequenceState.currentSource!.tag
                            as MediaItem)
                        .title ==
                    'second',
          );
        },
      );

      test('radio skips SponsorBlock lookups', () async {
        final oldSponsorBlock = sponsorBlockSupport.value;
        sponsorBlockSupport.value = true;
        handler.interceptSponsorBlock = true;
        addTearDown(() => sponsorBlockSupport.value = oldSponsorBlock);

        await handler.buildAudioSource(
          {'ytid': 'station', 'isRadio': true, 'isLive': true},
          'https://example.com/radio',
          false,
        );
        expect(handler.sponsorBlockLookups, 0);

        await handler.buildAudioSource(
          {'ytid': 'song', 'isLive': false},
          'https://example.com/song',
          false,
        );
        expect(handler.sponsorBlockLookups, 1);
      });

      test(
        'slow SponsorBlock lookup falls back to the original source',
        () async {
          final oldSponsorBlock = sponsorBlockSupport.value;
          sponsorBlockSupport.value = true;
          final response = Completer<AudioSource?>();
          handler.sponsorBlockResponse = response.future;
          addTearDown(() {
            sponsorBlockSupport.value = oldSponsorBlock;
            if (!response.isCompleted) response.complete();
          });

          final source = await handler
              .buildAudioSource(
                {'ytid': 'song', 'isLive': false},
                'https://example.com/song',
                false,
              )
              .timeout(const Duration(seconds: 3));
          expect(source, isA<UriAudioSource>());
          expect(handler.sponsorBlockLookups, 1);
        },
      );

      test(
        'direct lookup keeps the current song playing until stopped',
        () async {
          await handler.play();
          await waitFor(() => handler.audioPlayer.playing);
          const id = 'pending0003';
          final delayed = delayManifest(id);
          final song = handler.playSong({
            'ytid': id,
            'title': 'Pending song',
            'artist': 'Native test',
            'isLive': false,
          });
          await delayed.started.timeout(const Duration(seconds: 5));

          final position = handler.audioPlayer.position;
          await waitFor(() => handler.audioPlayer.position > position);
          expect(handler.audioPlayer.playing, isTrue);
          await handler.audioPlayer.seek(const Duration(milliseconds: 19500));
          await waitFor(
            () =>
                handler.audioPlayer.processingState ==
                ProcessingState.completed,
          );
          expect(handler.completionAdvancePendingForTesting, isFalse);
          expect(handler.currentQueueIndex, 0);
          await handler.stop();
          delayed.release();
          expect(await song, isFalse);
          expect(handler.audioPlayer.playing, isFalse);
        },
      );

      test('current song keeps playing while radio is prepared', () async {
        await handler.play();
        await waitFor(() => handler.audioPlayer.playing);
        delaySource('station');
        final radio = playTestRadio();
        await handler.sourceRequested.future.timeout(
          const Duration(seconds: 5),
        );

        final position = handler.audioPlayer.position;
        await waitFor(() => handler.audioPlayer.position > position);
        expect(handler.audioPlayer.playing, isTrue);
        await handler.pause();
        handler.releaseSource.complete();
        expect(await radio, isTrue);
        expect(handler.audioPlayer.playing, isFalse);
      });

      test('end-of-song timer stops a pending direct transition', () async {
        await handler.play();
        await waitFor(() => handler.audioPlayer.playing);
        await handler.setSleepTimerEndOfSong();
        const id = 'pending0004';
        final delayed = delayManifest(id);
        final song = handler.playSong({
          'ytid': id,
          'title': 'Pending song',
          'artist': 'Native test',
          'isLive': false,
        });
        await delayed.started.timeout(const Duration(seconds: 5));
        await handler.audioPlayer.seek(const Duration(milliseconds: 19500));
        await waitFor(() => handler.sleepTimerExpired);
        delayed.release();

        expect(await song, isFalse);
        expect(handler.audioPlayer.playing, isFalse);
      });

      test('play during an automatic advance starts the loaded song', () async {
        await handler.play();
        await waitFor(() => handler.audioPlayer.playing);
        await handler.pause();
        delaySource('second');
        final advance = handler.skipToNext();
        await handler.sourceRequested.future.timeout(
          const Duration(seconds: 5),
        );
        await handler.play();
        handler.releaseSource.complete();
        await advance;

        await waitFor(() => handler.audioPlayer.playing);
        expect(handler.currentQueueIndex, 1);
        expect(handler.mediaItem.value!.title, 'second');
      });

      test('latest play choice wins during a queue load', () async {
        delaySource('second');
        final pending = handler.skipToSong(1);
        await handler.sourceRequested.future.timeout(
          const Duration(seconds: 5),
        );
        await handler.pause();
        await handler.play();
        await handler.pause();
        handler.releaseSource.complete();
        await pending;

        expect(handler.mediaItem.value!.title, 'second');
        expect(handler.audioPlayer.playing, false);
        await handler.play();
        await waitFor(() => handler.audioPlayer.playing);
      });

      test('queue selection replaces an automatic advance', () async {
        await handler.play();
        await waitFor(() => handler.audioPlayer.playing);
        delaySource('second');
        final advance = handler.skipToNext();
        await handler.sourceRequested.future.timeout(
          const Duration(seconds: 5),
        );
        await handler.skipToSong(0);
        handler.releaseSource.complete();
        await advance;

        await waitFor(() => handler.audioPlayer.playing);
        expect(handler.currentQueueIndex, 0);
        expect(handler.mediaItem.value!.title, 'first');
      });

      test('replay replaces a pending automatic advance', () async {
        await handler.play();
        await waitFor(() => handler.audioPlayer.playing);
        delaySource('second');
        final advance = handler.skipToNext();
        await handler.sourceRequested.future.timeout(
          const Duration(seconds: 5),
        );
        await handler.playAgain();
        handler.releaseSource.complete();
        await advance;

        await waitFor(() => handler.audioPlayer.playing);
        expect(handler.currentQueueIndex, 0);
        expect(handler.mediaItem.value!.title, 'first');
      });

      test('Next at queue end cancels a pending advance', () async {
        await handler.play();
        await waitFor(() => handler.audioPlayer.playing);
        delaySource('second');
        unawaited(handler.skipToSong(1));
        await handler.sourceRequested.future.timeout(
          const Duration(seconds: 5),
        );
        unawaited(handler.skipToNext());
        handler.releaseSource.complete();
        await Future<void>.delayed(const Duration(milliseconds: 100));

        expect(handler.audioPlayer.playing, false);
        expect(handler.currentQueueIndex, 1);
      });

      test('paused repeat-all wraps without playing', () async {
        repeatNotifier.value = AudioServiceRepeatMode.all;
        await navigate('Next');
        await navigate('Next');
        expect(handler.currentQueueIndex, 0);
        expect(handler.audioPlayer.playing, false);
      });

      test(
        'pause during a playing track change prevents automatic resume',
        () async {
          await handler.play();
          await waitFor(() => handler.audioPlayer.playing);
          var pausedDuringLoad = false;
          final subscription = handler.audioPlayer.processingStateStream.listen(
            (state) {
              if (state.name == 'loading' && !pausedDuringLoad) {
                expect(handler.shouldContinuePlayback, true);
                pausedDuringLoad = true;
                handler.pause();
              }
            },
          );
          addTearDown(subscription.cancel);
          await navigate('Next');
          expect(pausedDuringLoad, true);
          expect(handler.currentQueueIndex, 1);
          expect(handler.audioPlayer.playing, false);
        },
      );

      test('app navigation retains its existing autoplay default', () async {
        await handler.skipToNext();
        expect(handler.currentQueueIndex, 1);
        expect(handler.audioPlayer.playing, true);
      });

      test('automatic completion advances to the next song', () async {
        await handler.play();
        await waitFor(() => handler.audioPlayer.playing);
        await handler.seek(const Duration(seconds: 19));
        await waitFor(() => handler.currentQueueIndex == 1);
        await waitFor(() => handler.audioPlayer.playing);
        expect(handler.mediaItem.value!.title, 'second');
      });

      test('repeat-one keeps play/pause in sync across natural ends', () async {
        await handler.setRepeatMode(AudioServiceRepeatMode.one);
        await handler.play();
        await waitFor(() => handler.playbackState.value.playing);
        for (var cycle = 0; cycle < 3; cycle++) {
          final completed = handler.audioPlayer.processingStateStream
              .firstWhere((state) => state == ProcessingState.completed);
          await handler.seek(const Duration(seconds: 15));
          await completed.timeout(const Duration(seconds: 8));
          await waitFor(
            () =>
                handler.playbackState.value.processingState ==
                    AudioProcessingState.ready &&
                handler.playbackState.value.playing &&
                handler.audioPlayer.position < const Duration(seconds: 2),
          );
          expect(handler.currentQueueIndex, 0);
          expect(handler.mediaItem.value!.title, 'first');
          expect(
            handler.playbackState.value.controls,
            contains(MediaControl.pause),
          );

          // Let the repeated song advance so a mistaken restart is detectable.
          await waitFor(
            () => handler.audioPlayer.position >= const Duration(seconds: 1),
          );
          await handler.pause();
          await waitFor(() => !handler.playbackState.value.playing);
          final pausedPosition = handler.audioPlayer.position;
          expect(
            handler.playbackState.value.processingState,
            AudioProcessingState.ready,
          );
          expect(
            handler.playbackState.value.controls,
            contains(MediaControl.play),
          );
          await Future<void>.delayed(const Duration(milliseconds: 150));
          expect(
            (handler.audioPlayer.position - pausedPosition).abs(),
            lessThan(const Duration(milliseconds: 100)),
          );

          await handler.play();
          await waitFor(() => handler.playbackState.value.playing);
          expect(
            (handler.audioPlayer.position - pausedPosition).abs(),
            lessThan(const Duration(milliseconds: 250)),
          );
          await waitFor(
            () =>
                handler.audioPlayer.position >
                pausedPosition + const Duration(milliseconds: 250),
          );
        }
      });

      test('rapid completion events replace only one advance', () async {
        await handler.play();
        await waitFor(() => handler.audioPlayer.playing);
        handler
          ..handleProcessingStateChangeForTesting(ProcessingState.completed)
          ..handleProcessingStateChangeForTesting(ProcessingState.completed);
        expect(handler.completionAdvancePendingForTesting, true);
        final firstGeneration = handler.completionAdvanceGenerationForTesting;

        handler
          ..handleProcessingStateChangeForTesting(ProcessingState.ready)
          ..handleProcessingStateChangeForTesting(ProcessingState.completed);

        expect(
          handler.completionAdvanceGenerationForTesting,
          greaterThan(firstGeneration),
        );
        await handler.stop();
      });

      test('queue rebuild replaces a pending load', () async {
        await handler.play();
        await waitFor(() => handler.audioPlayer.playing);
        delaySource('second');
        final pending = handler.skipToSong(1);
        await handler.sourceRequested.future.timeout(
          const Duration(seconds: 5),
        );

        await handler.addPlaylistToQueue(
          [
            {
              'ytid': 'rebuilt',
              'title': 'rebuilt',
              'artist': 'Native test',
              'audioPath': wav.path,
              'isLive': false,
            },
          ],
          replace: true,
          startIndex: 0,
        );
        handler.releaseSource.complete();
        await pending;

        await waitFor(() => handler.audioPlayer.playing);
        expect(handler.mediaItem.value!.title, 'rebuilt');
      });

      test('shuffle follows a pending loading entry', () async {
        await handler.play();
        await waitFor(() => handler.audioPlayer.playing);
        delaySource('second');
        final pending = handler.skipToSong(1);
        await handler.sourceRequested.future.timeout(
          const Duration(seconds: 5),
        );

        await handler.shuffleQueue();
        handler.releaseSource.complete();
        await pending;

        await waitFor(() => handler.audioPlayer.playing);
        expect(handler.mediaItem.value!.title, 'second');
      });

      test('removing a pending loading entry cancels its load', () async {
        await handler.play();
        await waitFor(() => handler.audioPlayer.playing);
        delaySource('second');
        final pending = handler.skipToSong(1);
        await handler.sourceRequested.future.timeout(
          const Duration(seconds: 5),
        );

        await handler.removeFromQueue(1);
        handler.releaseSource.complete();
        await pending;

        expect(handler.mediaItem.value!.title, 'first');
        expect(handler.currentQueueIndex, 0);
      });

      test('reordering a pending loading entry follows it', () async {
        await handler.play();
        await waitFor(() => handler.audioPlayer.playing);
        delaySource('second');
        final pending = handler.skipToSong(1);
        await handler.sourceRequested.future.timeout(
          const Duration(seconds: 5),
        );

        await handler.reorderQueue(1, 0);
        handler.releaseSource.complete();
        await pending;

        await waitFor(() => handler.audioPlayer.playing);
        expect(handler.mediaItem.value!.title, 'second');
        expect(handler.currentQueueIndex, 0);
      });

      test('repeat-all at queue end wraps to the first song', () async {
        repeatNotifier.value = AudioServiceRepeatMode.all;
        await handler.skipToSong(1);
        await waitFor(() => handler.audioPlayer.playing);
        await handler.seek(const Duration(seconds: 19));
        await waitFor(() => handler.currentQueueIndex == 0);
        await waitFor(() => handler.audioPlayer.playing);
        expect(handler.mediaItem.value!.title, 'first');
      });

      test('replay while loading retains the current source', () async {
        await handler.play();
        await waitFor(() => handler.audioPlayer.playing);
        await handler.pause();
        delaySource('second');
        final pending = handler.skipToSong(1);
        await handler.sourceRequested.future.timeout(
          const Duration(seconds: 5),
        );

        await handler.playAgain();
        handler.releaseSource.complete();
        await pending;

        await waitFor(() => handler.audioPlayer.playing);
        expect(handler.mediaItem.value!.title, 'first');
      });

      test('invalid source leaves the queue on the failed song', () async {
        handler.invalidSourceSongId = 'broken';
        await handler.play();
        await waitFor(() => handler.audioPlayer.playing);
        final success = await handler.playSong({
          'ytid': 'broken',
          'title': 'broken',
          'artist': 'Native test',
          'audioPath': wav.path,
          'isLive': false,
        });

        expect(success, false);
        expect(handler.mediaItem.value!.title, 'broken');
      });

      test('stop cancels a direct song while its stream resolves', () async {
        const id = 'pending0001';
        final delayed = delayManifest(id);
        final song = handler.playSong({
          'ytid': id,
          'title': 'Pending song',
          'artist': 'Native test',
          'isLive': false,
        });
        await delayed.started.timeout(const Duration(seconds: 5));
        await handler.stop();
        delayed.release();

        expect(await song, false);
        expect(handler.audioPlayer.playing, false);
        expect(handler.mediaItem.value!.title, 'first');
        expect(
          (handler.audioPlayer.sequenceState.currentSource!.tag as MediaItem)
              .title,
          'first',
        );
      });

      test('pause during a direct song load remains in effect', () async {
        delaySource('pending');
        final song = handler.playSong({
          'ytid': 'pending',
          'title': 'Pending song',
          'artist': 'Native test',
          'audioPath': wav.path,
          'isLive': false,
        });
        await handler.sourceRequested.future.timeout(
          const Duration(seconds: 5),
        );
        await handler.pause();
        handler.releaseSource.complete();

        expect(await song, true);
        expect(handler.mediaItem.value!.title, 'Pending song');
        expect(handler.audioPlayer.playing, false);
      });

      test('a queue song supersedes a direct song while it resolves', () async {
        const id = 'pending0002';
        final delayed = delayManifest(id);
        final song = handler.playSong({
          'ytid': id,
          'title': 'Pending song',
          'artist': 'Native test',
          'isLive': false,
        });
        await delayed.started.timeout(const Duration(seconds: 5));
        await handler.skipToSong(1);
        await waitFor(() => handler.audioPlayer.playing);
        delayed.release();

        expect(await song, false);
        expect(handler.mediaItem.value!.title, 'second');
        expect(
          (handler.audioPlayer.sequenceState.currentSource!.tag as MediaItem)
              .title,
          'second',
        );
        expect(handler.audioPlayer.playing, true);
      });

      test('radio supersedes a pending direct song load', () async {
        delaySource('pending');
        final song = handler.playSong({
          'ytid': 'pending',
          'title': 'Pending song',
          'artist': 'Native test',
          'audioPath': wav.path,
          'isLive': false,
        });
        await handler.sourceRequested.future.timeout(
          const Duration(seconds: 5),
        );

        final radio = playTestRadio();
        await waitFor(() => handler.audioPlayer.playing);
        handler.releaseSource.complete();

        expect(await song, false);
        expect(await radio, true);
        expect(handler.mediaItem.value!.title, 'Radio station');
        expect(
          (handler.audioPlayer.sequenceState.currentSource!.tag as MediaItem)
              .title,
          'Radio station',
        );
        expect(handler.audioPlayer.playing, true);
      });

      test('radio supersedes a pending queue load', () async {
        delaySource('second');
        final song = handler.skipToSong(1);
        await handler.sourceRequested.future.timeout(
          const Duration(seconds: 5),
        );

        final radio = playTestRadio();
        await waitFor(() => handler.audioPlayer.playing);
        handler.releaseSource.complete();
        await song;

        expect(await radio, true);
        expect(handler.mediaItem.value!.title, 'Radio station');
        expect(
          (handler.audioPlayer.sequenceState.currentSource!.tag as MediaItem)
              .title,
          'Radio station',
        );
        expect(handler.audioPlayer.playing, true);
      });

      test('a newer song supersedes a pending radio load', () async {
        delaySource('station');
        final radio = playTestRadio();
        await handler.sourceRequested.future.timeout(
          const Duration(seconds: 5),
        );
        await handler.skipToSong(1);
        await waitFor(() => handler.audioPlayer.playing);
        handler.releaseSource.complete();

        expect(await radio, false);
        expect(handler.mediaItem.value!.title, 'second');
        expect(
          (handler.audioPlayer.sequenceState.currentSource!.tag as MediaItem)
              .title,
          'second',
        );
        expect(handler.audioPlayer.playing, true);
      });

      test('stop cancels a pending radio load', () async {
        delaySource('station');
        final radio = playTestRadio();
        await handler.sourceRequested.future.timeout(
          const Duration(seconds: 5),
        );
        await handler.stop();
        handler.releaseSource.complete();

        expect(await radio, false);
        expect(handler.audioPlayer.playing, false);
        expect(
          (handler.audioPlayer.sequenceState.currentSource!.tag as MediaItem)
              .title,
          'first',
        );
      });

      test('pause during a radio load remains in effect', () async {
        delaySource('station');
        final radio = playTestRadio();
        await handler.sourceRequested.future.timeout(
          const Duration(seconds: 5),
        );
        await handler.pause();
        handler.releaseSource.complete();

        expect(await radio, true);
        expect(handler.mediaItem.value!.title, 'Radio station');
        expect(handler.audioPlayer.playing, false);
      });

      test('enabling listening stats tracks the playing shared song', () async {
        final oldWrapped = wrappedEnabled.value;
        final oldSponsorBlock = sponsorBlockSupport.value;
        addTearDown(() {
          wrappedEnabled.value = oldWrapped;
          sponsorBlockSupport.value = oldSponsorBlock;
          listeningStatsService.reload();
        });
        wrappedEnabled.value = false;
        sponsorBlockSupport.value = false;
        handler.resetListeningStatsSession();
        await listeningStatsService.clearStats();

        expect(
          await handler.playSong({
            'ytid': 'shared',
            'title': 'Shared song',
            'artist': 'Native test',
            'duration': 2,
            'audioPath': wav.path,
            'isLive': false,
          }),
          true,
        );
        await waitFor(
          () =>
              handler.audioPlayer.playing &&
              handler.audioPlayer.processingState == ProcessingState.ready,
        );
        wrappedEnabled.value = true;
        listeningStatsService.reload();
        handler.startListeningStatsSessionIfNeeded();
        await handler.pause();
        await handler.play();
        await waitFor(() => handler.audioPlayer.playing);
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        await handler.pause();

        final stats = listeningStatsService.monthStats(
          listeningStatsMonthKey(DateTime.now()),
        )!;
        expect((stats['songs'] as Map).keys, contains('shared'));
        expect((stats['songs'] as Map).keys, isNot(contains('first')));
      });

      test('replaying a shared song credits it instead of the queue', () async {
        final oldWrapped = wrappedEnabled.value;
        final oldSponsorBlock = sponsorBlockSupport.value;
        addTearDown(() {
          wrappedEnabled.value = oldWrapped;
          sponsorBlockSupport.value = oldSponsorBlock;
          listeningStatsService.reload();
        });
        wrappedEnabled.value = true;
        sponsorBlockSupport.value = false;
        handler.resetListeningStatsSession();
        await listeningStatsService.clearStats();
        final shortWav = File('${directory.path}/short.wav');
        await shortWav.writeAsBytes(silentWav());

        expect(
          await handler.playSong({
            'ytid': 'replayed-shared',
            'title': 'Shared song',
            'artist': 'Native test',
            'duration': 2,
            'audioPath': shortWav.path,
            'isLive': false,
          }),
          true,
        );
        await waitFor(
          () =>
              handler.audioPlayer.playing &&
              handler.audioPlayer.processingState == ProcessingState.ready,
        );
        await handler.playAgain();
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        await handler.pause();

        final stats = listeningStatsService.monthStats(
          listeningStatsMonthKey(DateTime.now()),
        )!;
        final songs = stats['songs'] as Map;
        expect(songs['replayed-shared']['playCount'], 1);
        expect(songs.keys, isNot(contains('first')));
      });

      test('clearing stats restarts the playing shared live song', () async {
        final oldWrapped = wrappedEnabled.value;
        final oldSponsorBlock = sponsorBlockSupport.value;
        addTearDown(() {
          wrappedEnabled.value = oldWrapped;
          sponsorBlockSupport.value = oldSponsorBlock;
          listeningStatsService.reload();
        });
        wrappedEnabled.value = true;
        sponsorBlockSupport.value = false;
        handler.resetListeningStatsSession();
        await listeningStatsService.clearStats();

        expect(
          await handler.playSong({
            'ytid': 'shared-live',
            'title': 'Shared live song',
            'artist': 'Native test',
            'duration': 2,
            'audioPath': wav.path,
            'isLive': true,
          }),
          true,
        );
        await waitFor(
          () =>
              handler.audioPlayer.playing &&
              handler.audioPlayer.processingState == ProcessingState.ready,
        );
        handler.resetListeningStatsSession(flushStats: false);
        await listeningStatsService.clearStats();
        handler.startListeningStatsSessionIfNeeded();
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        await handler.pause();

        final stats = listeningStatsService.monthStats(
          listeningStatsMonthKey(DateTime.now()),
        )!;
        expect((stats['songs'] as Map).keys, contains('shared-live'));
        expect((stats['songs'] as Map).keys, isNot(contains('first')));
      });

      test('enabling listening stats during radio does not count it', () async {
        final oldWrapped = wrappedEnabled.value;
        final oldSponsorBlock = sponsorBlockSupport.value;
        addTearDown(() {
          wrappedEnabled.value = oldWrapped;
          sponsorBlockSupport.value = oldSponsorBlock;
          listeningStatsService.reload();
        });
        wrappedEnabled.value = false;
        sponsorBlockSupport.value = false;
        handler.resetListeningStatsSession();
        await listeningStatsService.clearStats();

        final radio = handler.playRadioStream(
          id: 'first',
          name: 'Radio station',
          streamUrl: wav.uri.toString(),
          image: '',
        );
        await waitFor(
          () =>
              handler.audioPlayer.playing &&
              handler.audioPlayer.processingState == ProcessingState.ready,
        );
        wrappedEnabled.value = true;
        listeningStatsService.reload();
        handler.startListeningStatsSessionIfNeeded();
        await handler.pause();
        await handler.play();
        await waitFor(() => handler.audioPlayer.playing);
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        await handler.pause();
        expect(await radio, true);

        final stats = listeningStatsService.monthStats(
          listeningStatsMonthKey(DateTime.now()),
        )!;
        expect(stats['totalSeconds'], 0);
        expect(stats['songs'] as Map, isEmpty);
      });

      test('end-of-song sleep timer stops after the current track', () async {
        addTearDown(handler.cancelSleepTimer);
        await handler.play();
        await waitFor(() => handler.audioPlayer.playing);
        await handler.setSleepTimerEndOfSong();
        await handler.seek(const Duration(seconds: 19));
        await waitFor(
          () =>
              !handler.audioPlayer.playing && sleepTimerNotifier.value == null,
        );
        expect(handler.currentQueueIndex, 0);
      });

      test('timed sleep timer replaces end-of-song mode', () async {
        addTearDown(handler.cancelSleepTimer);
        await handler.setSleepTimerEndOfSong();
        await handler.setSleepTimer(const Duration(seconds: 3));

        expect(handler.sleepTimerEndOfSong, false);
        expect(sleepTimerNotifier.value, const Duration(seconds: 3));

        await handler.seek(const Duration(milliseconds: 19500));
        await handler.play();
        await waitFor(
          () =>
              handler.currentQueueIndex == 1 &&
              handler.mediaItem.valueOrNull?.title == 'second' &&
              handler.audioPlayer.playing,
        );
        expect(handler.audioPlayer.playing, true);

        await waitFor(() => sleepTimerNotifier.value == null);
        expect(handler.audioPlayer.playing, false);
      });

      test(
        'rate reaches native player and the published playback state',
        () async {
          for (final speed in [0.25, 1.5, 3.0]) {
            if (remote != null) {
              await remote!.setProperty(
                playerInterface,
                'Rate',
                DBusDouble(speed),
              );
            } else {
              await handler.setSpeed(speed);
            }
            await waitFor(() => handler.playbackState.value.speed == speed);
            expect(handler.audioPlayer.speed, speed);
            expect(handler.audioPlayer.playing, false);
            if (remote != null) {
              expect(
                (await remote!.getProperty(playerInterface, 'Rate')).asDouble(),
                speed,
              );
            }
          }
        },
      );

      test('MPRIS zero rate pauses and invalid rates are rejected', () async {
        await handler.play();
        await waitFor(() => handler.audioPlayer.playing);
        await remote!.setProperty(playerInterface, 'Rate', const DBusDouble(0));
        expect(handler.audioPlayer.playing, false);
        for (final speed in [-1.0, 0.1, 3.1, double.nan, double.infinity]) {
          await expectLater(
            remote!.setProperty(playerInterface, 'Rate', DBusDouble(speed)),
            throwsA(isA<DBusMethodResponseException>()),
          );
        }
        expect(handler.audioPlayer.speed, 1);
      }, skip: library == null || !Platform.isLinux);
    },
    skip: library == null
        ? 'Set MUSIFY_TEST_LIBMPV to test the real desktop handler'
        : false,
  );
}
