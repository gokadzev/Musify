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

import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:just_audio/just_audio.dart';
import 'package:musify/constants/clients.dart';
import 'package:musify/main.dart';
import 'package:musify/models/position_data.dart';
import 'package:musify/services/audio_service_android_auto.dart';
import 'package:musify/services/common_services.dart';
import 'package:musify/services/crossfade.dart';
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/listening_stats_service.dart';
import 'package:musify/services/local_files_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/utilities/map_utils.dart';
import 'package:musify/utilities/media_duration.dart';
import 'package:musify/utilities/mediaitem.dart';
import 'package:musify/utilities/platform_utils.dart';
import 'package:musify/utilities/queue_entry_utils.dart';
import 'package:rxdart/rxdart.dart';

class MusifyAudioHandler extends BaseAudioHandler implements AndroidAutoHost {
  MusifyAudioHandler() {
    final (player, equalizer) = _createPlayer();
    _activePlayer = player;
    _androidEqualizer = equalizer;

    _androidAutoBrowser = AndroidAutoBrowser(this);
    _setupEventSubscriptions();
    if (isAndroidPlatform) {
      _androidAutoBrowser.setupMediaBrowserSubscriptions();
    }
    _updatePlaybackState();

    _initialize();
  }

  // Player and service collaborators.
  AndroidEqualizer? _androidEqualizer;
  late AudioPlayer _activePlayer;
  AudioPlayer get audioPlayer => _activePlayer;
  late final AndroidAutoBrowser _androidAutoBrowser;
  bool _equalizerInitialized = false;
  Future<bool>? _equalizerInitFuture;
  DateTime _equalizerRetryNotBefore = DateTime.fromMillisecondsSinceEpoch(0);

  // Queue contents and active positions.
  final List<Map> _queueList = [];
  final List<Map> _originalQueueList = [];
  final Map<String, Map> _originalQueueEntriesById = {};
  final List<Map> _historyList = [];
  final BehaviorSubject<List<Map>> _queueMapStream =
      BehaviorSubject<List<Map>>.seeded([]);
  final QueueEntryIdManager _queueEntryIds = QueueEntryIdManager();
  int _currentQueueIndex = 0;
  int _currentLoadingIndex = -1;
  int _currentLoadingTransitionId = -1;

  // Gapless album playback: the active player's playlist holds the playing
  // song and up to [_gaplessLookahead] upcoming tracks of the same album.
  // Each playlist index maps to the queue entry id it was loaded from.
  final List<String> _gaplessEntryIds = [];
  int _gaplessGeneration = 0;
  bool _gaplessAppending = false;
  bool _gaplessAppendRequested = false;
  static const int _gaplessLookahead = 2;

  // Playback transition and state-update coordination.
  bool _isUpdatingState = false;
  bool _pendingPlaybackStateUpdate = false;
  bool _pendingForcedPlaybackStateUpdate = false;
  int _songTransitionCounter = 0;
  bool _queuePlayWhenReady = true;
  bool _completionEventPending = false;
  bool _completionHandlerLoadStarted = false;
  String? _lastError;
  void Function()? onLocalFileUnavailable;
  int _consecutiveErrors = 0;

  // Music blending (crossfade): one extra player exists only while a fade
  // runs, then it is disposed.
  bool _crossfadeActive = false;
  bool _crossfadeRampRunning = false;
  bool _crossfadePromoting = false;
  bool _crossfadeFromSkip = false;
  int? _crossfadeTargetIndex;
  AudioPlayer? _crossfadePlayer;
  AndroidEqualizer? _crossfadeEqualizer;
  // Cancelled in _resetCrossfadeState and _finishCrossfade.
  // ignore: cancel_subscriptions
  StreamSubscription<PlayerException>? _crossfadeErrorSubscription;
  Timer? _crossfadeTimer;
  Stopwatch? _crossfadeStopwatch;
  Duration _crossfadeLength = Duration.zero;
  String? _crossfadeSuppressedSongId;

  // User volume, kept apart from the fade volumes applied to the players.
  double _baseVolume = 1;
  // Timers and sleep-timer state.
  Timer? _sleepTimer;
  Timer? _debounceTimer;
  bool sleepTimerExpired = false;
  bool sleepTimerEndOfSong = false;

  // Background stream preload state.
  int _activePreloadCount = 0;
  final Set<String> _preloadingYtIds = <String>{};
  final Set<String> _preloadedYtIds = <String>{};

  // Playback, history, and timing limits.
  static const int _maxConsecutiveErrors = 3;
  static const int _maxHistorySize = 50;
  static const int _queueLookahead = 3;
  static const int _maxConcurrentPreloads = 2;
  static const Duration _errorRetryDelay = Duration(seconds: 2);
  static const Duration _songTransitionTimeout = Duration(seconds: 30);
  static const Duration _debounceInterval = Duration(milliseconds: 150);
  static const Duration _positionDataThreshold = Duration(milliseconds: 250);
  static const Duration _playbackStateHeartbeat = Duration(seconds: 1);
  static const Duration _crossfadeTickInterval = Duration(milliseconds: 50);

  // Stable output streams. They follow the active player, including after a
  // blend hands playback over to the player that faded in.
  final StreamController<PositionData> _positionDataController =
      StreamController<PositionData>.broadcast();
  final StreamController<double> _volumeController =
      StreamController<double>.broadcast();
  PositionData? _lastEmittedPositionData;
  final List<StreamSubscription<dynamic>> _playerStreamSubscriptions = [];

  Stream<PositionData> get positionDataStream => _positionDataController.stream;

  Stream<double> get volumeStream => _volumeController.stream;
  double get volume => _baseVolume;

  /// Current snapshot, for listeners that subscribe while paused and would
  /// otherwise see nothing until the next position event.
  PositionData get currentPositionData => PositionData(
    audioPlayer.position,
    audioPlayer.bufferedPosition,
    audioPlayer.duration ?? Duration.zero,
  );

  late final Stream<PlaybackState> _playbackStateStream = playbackState
      .distinct((prev, curr) {
        final prevPositionBucket =
            prev.updatePosition.inMilliseconds ~/
            _positionDataThreshold.inMilliseconds;
        final currPositionBucket =
            curr.updatePosition.inMilliseconds ~/
            _positionDataThreshold.inMilliseconds;
        return prev.playing == curr.playing &&
            prev.processingState == curr.processingState &&
            prev.queueIndex == curr.queueIndex &&
            prev.speed == curr.speed &&
            prevPositionBucket == currPositionBucket;
      })
      .asBroadcastStream();

  Stream<PlaybackState> get playbackStateStream => _playbackStateStream;
  Stream<List<Map>> get queueAsMapStream => _queueMapStream.stream;
  int get currentQueueIndex => _currentQueueIndex;
  bool get _hasCurrentQueueIndex =>
      _currentQueueIndex >= 0 && _currentQueueIndex < _queueList.length;

  Map? get currentSong =>
      _hasCurrentQueueIndex ? _queueList[_currentQueueIndex] : null;

  bool get hasNext =>
      _hasCurrentQueueIndex && _currentQueueIndex < _queueList.length - 1;

  bool get shouldContinuePlayback =>
      _currentLoadingIndex >= 0 ? _queuePlayWhenReady : audioPlayer.playing;

  bool get hasPrevious => _currentQueueIndex > 0 || _historyList.isNotEmpty;

  bool get canSkipToNext =>
      _hasCurrentQueueIndex &&
      (hasNext ||
          repeatNotifier.value == AudioServiceRepeatMode.all ||
          (playNextSongAutomatically.value &&
              audioPlayer.playing &&
              !offlineMode.value &&
              repeatNotifier.value == AudioServiceRepeatMode.none &&
              _currentLoadingIndex == -1));

  List<MediaControl> _controls(bool playing) {
    final hasMultipleTracks = _queueList.length > 1;

    return [
      if (hasMultipleTracks)
        MediaControl.skipToPrevious
      else
        MediaControl.rewind,
      if (playing) MediaControl.pause else MediaControl.play,
      MediaControl.stop,
      if (hasMultipleTracks)
        MediaControl.skipToNext
      else
        MediaControl.fastForward,
    ];
  }

  final _processingStateMap = {
    ProcessingState.idle: AudioProcessingState.idle,
    ProcessingState.loading: AudioProcessingState.loading,
    ProcessingState.buffering: AudioProcessingState.buffering,
    ProcessingState.ready: AudioProcessingState.ready,
    ProcessingState.completed: AudioProcessingState.completed,
  };

  void _logStreamError(String message, Object error, StackTrace stackTrace) {
    logger.log(message, error: error, stackTrace: stackTrace);
  }

  /// Builds one audio player. The active player and the short-lived blend
  /// player get the same setup, because the blend player becomes the active
  /// player when the fade ends. Audio focus is held by the app's shared audio
  /// session, so the second player never takes focus from the first.
  (AudioPlayer, AndroidEqualizer?) _createPlayer() {
    final equalizer = isAndroidPlatform ? AndroidEqualizer() : null;
    final player = AudioPlayer(
      handleInterruptions: isMobilePlatform,
      handleAudioSessionActivation: isMobilePlatform,
      audioPipeline: equalizer == null
          ? null
          : AudioPipeline(androidAudioEffects: [equalizer]),
      audioLoadConfiguration: const AudioLoadConfiguration(
        androidLoadControl: AndroidLoadControl(
          maxBufferDuration: Duration(seconds: 60),
          bufferForPlaybackDuration: Duration(milliseconds: 500),
          bufferForPlaybackAfterRebufferDuration: Duration(seconds: 3),
        ),
      ),
    );
    if (isAndroidPlatform) {
      player.setAndroidAudioAttributes(
        const AndroidAudioAttributes(
          contentType: AndroidAudioContentType.music,
          usage: AndroidAudioUsage.media,
        ),
      );
    }
    return (player, equalizer);
  }

  void _setupEventSubscriptions() {
    _bindPlayerStreams();
  }

  /// Binds every listener to the active player. A blend hands playback over
  /// to the incoming player, so these listeners move with it.
  void _bindPlayerStreams() {
    for (final subscription in _playerStreamSubscriptions) {
      unawaited(subscription.cancel());
    }
    _playerStreamSubscriptions.clear();
    _lastEmittedPositionData = null;

    final player = audioPlayer;
    void bind(StreamSubscription<dynamic> subscription) {
      _playerStreamSubscriptions.add(subscription);
    }

    bind(
      player.playbackEventStream
          .throttleTime(const Duration(milliseconds: 100))
          .listen(
            (event) {
              _updatePlaybackState();
            },
            onError: (error, stackTrace) {
              _logStreamError('Playback event stream error', error, stackTrace);
            },
          ),
    );

    bind(
      player.processingStateStream.distinct().listen(
        _handleProcessingStateChange,
        onError: (error, stackTrace) {
          _logStreamError('Processing state stream error', error, stackTrace);
        },
      ),
    );

    bind(
      player.durationStream.listen(
        (duration) {
          if (_currentQueueIndex >= 0 &&
              _currentQueueIndex < _queueList.length &&
              duration != null &&
              _playerSourceMatchesCurrentSong()) {
            _updateCurrentMediaItemWithDuration(
              duration,
              preserveLongerKnown: _currentPlayerSourceIsClipped(),
            );
          }
          _emitPositionData();
        },
        onError: (error, stackTrace) {
          _logStreamError('Duration stream error', error, stackTrace);
        },
      ),
    );

    bind(
      player.playerStateStream.distinct().listen(
        (state) {
          listeningStatsService.handlePlayerStateForListeningStats(
            state,
            currentSong: currentSong,
          );
          if (state.processingState == ProcessingState.idle &&
              !state.playing &&
              _lastError != null) {
            Future.microtask(_handlePlaybackError);
          }
          _debouncedStateUpdate();
        },
        onError: (error, stackTrace) {
          _logStreamError('Player state stream error', error, stackTrace);
        },
      ),
    );

    bind(
      Rx.combineLatest2(
            player.currentIndexStream.distinct(),
            player.sequenceStateStream.distinct(),
            (index, sequence) => {'index': index, 'sequence': sequence},
          )
          .throttleTime(const Duration(milliseconds: 100))
          .listen(
            (_) => _debouncedStateUpdate(),
            onError: (error, stackTrace) {
              _logStreamError('Current index stream error', error, stackTrace);
            },
          ),
    );

    bind(
      player.positionStream.listen(
        (position) {
          _emitPositionData();
          _maybeStartEndCrossfade(position);
        },
        onError: (error, stackTrace) {
          _logStreamError('Position stream error', error, stackTrace);
        },
      ),
    );

    bind(
      player.bufferedPositionStream.listen(
        (_) => _emitPositionData(),
        onError: (error, stackTrace) {
          _logStreamError('Buffered position stream error', error, stackTrace);
        },
      ),
    );

    bind(
      player.currentIndexStream.distinct().listen(
        (index) => _handlePlayerIndexChanged(player, index),
        onError: (error, stackTrace) {
          _logStreamError('Current index stream error', error, stackTrace);
        },
      ),
    );
  }

  // Gapless album playback.
  //
  // The active player is a playlist: the playing song first, then up to
  // [_gaplessLookahead] following tracks of the same album. ExoPlayer moves
  // to the next playlist item itself, so the next track starts in the same
  // player without a reload, a new play request, or a new audio session.
  // [_gaplessEntryIds] maps each player playlist index to its queue entry id,
  // because queue edits can shift queue positions.

  String _entryIdForSong(Map song) => _queueEntryIds.ensureId(song);

  int _queueIndexOfEntryId(String entryId) {
    for (var i = 0; i < _queueList.length; i++) {
      if (_queueEntryIds.ensureId(_queueList[i]) == entryId) return i;
    }
    return -1;
  }

  bool get _gaplessAllowed {
    if (_crossfadeActive || _crossfadePromoting) return false;
    if (sleepTimerEndOfSong || sleepTimerExpired) return false;
    if (repeatNotifier.value == AudioServiceRepeatMode.one) return false;
    if (!_hasCurrentQueueIndex) return false;
    if (_queueList[_currentQueueIndex]['isLive'] == true) return false;
    return true;
  }

  /// Stops any lookahead and forgets the playlist mapping before the player
  /// source is replaced.
  void _beginGaplessReplace() {
    _gaplessGeneration++;
    _gaplessEntryIds.clear();
  }

  void _markGaplessSourceStarted() {
    _gaplessEntryIds.clear();
    if (_hasCurrentQueueIndex) {
      _gaplessEntryIds.add(_entryIdForSong(_queueList[_currentQueueIndex]));
    }
    _scheduleGaplessLookahead();
  }

  bool _playerIsOnCurrentQueueEntry() {
    if (!_hasCurrentQueueIndex) return false;
    final player = audioPlayer;
    final playerIndex = player.currentIndex;
    if (playerIndex == null || playerIndex < 0) return false;
    if (player.audioSources.length != _gaplessEntryIds.length) return false;
    if (playerIndex >= _gaplessEntryIds.length) return false;
    return _gaplessEntryIds[playerIndex] ==
        _entryIdForSong(_queueList[_currentQueueIndex]);
  }

  void _scheduleGaplessLookahead() {
    if (!_gaplessAllowed) return;
    if (_gaplessAppending) {
      _gaplessAppendRequested = true;
      return;
    }
    unawaited(_runGaplessLookahead());
  }

  Future<void> _runGaplessLookahead() async {
    _gaplessAppending = true;
    try {
      do {
        _gaplessAppendRequested = false;
        await _appendGaplessTracks();
      } while (_gaplessAppendRequested && _gaplessAllowed);
    } finally {
      _gaplessAppending = false;
    }
  }

  Future<void> _appendGaplessTracks() async {
    try {
      while (true) {
        if (!_gaplessAllowed) return;
        if (!_playerIsOnCurrentQueueEntry()) return;
        final player = audioPlayer;
        final sources = player.audioSources;
        final playerIndex = player.currentIndex!;
        final ahead = sources.length - playerIndex - 1;
        if (ahead >= _gaplessLookahead) return;
        if (_gaplessEntryIds.isEmpty) return;

        final lastEntryId = _gaplessEntryIds.last;
        final lastQueueIndex = _queueIndexOfEntryId(lastEntryId);
        if (lastQueueIndex < 0) return;
        final nextQueueIndex = lastQueueIndex + 1;
        if (nextQueueIndex >= _queueList.length) return;
        if (lastQueueIndex < _currentQueueIndex) return;

        final fromSong = _queueList[lastQueueIndex];
        final nextSong = _queueList[nextQueueIndex];
        if (fromSong['isLive'] == true || nextSong['isLive'] == true) return;
        if (!isGaplessPair(fromSong: fromSong, toSong: nextSong)) return;

        final generation = _gaplessGeneration;
        final nextEntryId = _entryIdForSong(nextSong);
        final songData = cloneMap(nextSong);
        final playback = await _resolvePlaybackSource(songData);
        if (playback == null) return;
        final source = await buildAudioSource(
          songData,
          playback.songUrl,
          playback.isOffline,
        );
        if (source == null) return;

        if (generation != _gaplessGeneration) return;
        if (!identical(player, audioPlayer)) return;
        if (!_gaplessAllowed) return;
        if (!_playerIsOnCurrentQueueEntry()) return;
        if (_gaplessEntryIds.isEmpty || _gaplessEntryIds.last != lastEntryId) {
          return;
        }
        final lastNow = _queueIndexOfEntryId(lastEntryId);
        if (lastNow < 0 || lastNow + 1 >= _queueList.length) return;
        if (_entryIdForSong(_queueList[lastNow + 1]) != nextEntryId) return;
        if (player.audioSources.length != _gaplessEntryIds.length) return;

        await player.addAudioSource(source);
        if (generation != _gaplessGeneration) {
          if (identical(player, audioPlayer)) {
            unawaited(_trimGaplessLookahead());
          }
          return;
        }
        _gaplessEntryIds.add(nextEntryId);
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error adding the next album track to the player playlist',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  void _adoptGaplessAdvance(int newQueueIndex) {
    if (!_hasCurrentQueueIndex) return;
    final previousIndex = _currentQueueIndex;
    if (newQueueIndex <= previousIndex || newQueueIndex >= _queueList.length) {
      return;
    }
    final previousSong = _queueList[previousIndex];
    final newSong = _queueList[newQueueIndex];

    _songTransitionCounter++;
    _addToHistory(previousSong);
    _currentQueueIndex = newQueueIndex;
    _currentLoadingIndex = -1;
    _currentLoadingTransitionId = -1;
    _queuePlayWhenReady = audioPlayer.playing;
    _lastError = null;
    _crossfadeSuppressedSongId = null;

    _updateQueueMediaItems();
    _updatePlaybackState(force: true);

    listeningStatsService
      ..finishListeningSession(countCurrentTick: true, wasPlaying: true)
      ..startListeningSession(
        newSong,
        duration: audioPlayer.duration,
        isPlaying:
            audioPlayer.playing &&
            audioPlayer.processingState == ProcessingState.ready,
      );
    unawaited(updateRecentlyPlayed(newSong['ytid'], songFallback: newSong));
    _scheduleGaplessLookahead();
    Future.delayed(const Duration(seconds: 2), _preloadUpcomingSongs);
  }

  void _handlePlayerIndexChanged(AudioPlayer player, int? playerIndex) {
    if (!identical(player, audioPlayer)) return;
    if (!_hasCurrentQueueIndex) return;
    if (playerIndex == null || playerIndex < 0) return;
    if (playerIndex >= _gaplessEntryIds.length) return;
    if (player.audioSources.length != _gaplessEntryIds.length) return;
    if (_currentLoadingIndex >= 0 || _crossfadeActive) return;
    final queueIndex = _queueIndexOfEntryId(_gaplessEntryIds[playerIndex]);
    if (queueIndex < 0 || queueIndex == _currentQueueIndex) return;
    if (queueIndex != _currentQueueIndex + 1) return;
    final previousSong = _queueList[_currentQueueIndex];
    final nextSong = _queueList[queueIndex];
    if (previousSong['isLive'] == true || nextSong['isLive'] == true) return;
    if (!isGaplessPair(fromSong: previousSong, toSong: nextSong)) return;
    _adoptGaplessAdvance(queueIndex);
  }

  /// Trims every upcoming source from the player playlist while the current
  /// song keeps playing. Used on queue edits, on stop, and for an end-of-song
  /// sleep timer.
  Future<void> _trimGaplessLookahead() async {
    _gaplessGeneration++;
    final player = audioPlayer;
    final playerIndex = player.currentIndex;
    final sources = player.audioSources;
    if (playerIndex == null ||
        playerIndex < 0 ||
        sources.length <= playerIndex + 1) {
      return;
    }
    final keep = playerIndex + 1;
    try {
      await player.removeAudioSourceRange(keep, sources.length);
    } catch (e, stackTrace) {
      logger.log(
        'Error trimming gapless lookahead',
        error: e,
        stackTrace: stackTrace,
      );
    }
    if (_gaplessEntryIds.length > keep) {
      _gaplessEntryIds.removeRange(keep, _gaplessEntryIds.length);
    }
    if (_hasCurrentQueueIndex &&
        playerIndex >= 0 &&
        playerIndex < _gaplessEntryIds.length) {
      _gaplessEntryIds[playerIndex] = _entryIdForSong(
        _queueList[_currentQueueIndex],
      );
    }
  }

  Future<void> _resyncGaplessAfterQueueChange() async {
    await _trimGaplessLookahead();
    if (_gaplessAllowed) _scheduleGaplessLookahead();
  }

  void _rebuildGaplessMappingForResume() {
    if (!_gaplessAllowed || !_playerSourceMatchesCurrentSong()) return;
    final sources = audioPlayer.audioSources;
    if (sources.isEmpty) return;
    final playerIndex = audioPlayer.currentIndex ?? 0;
    final currentEntryId = _entryIdForSong(_queueList[_currentQueueIndex]);
    final mappingIsValid =
        _gaplessEntryIds.length == sources.length &&
        playerIndex >= 0 &&
        playerIndex < _gaplessEntryIds.length &&
        _gaplessEntryIds[playerIndex] == currentEntryId;
    if (!mappingIsValid) {
      _gaplessEntryIds
        ..clear()
        ..addAll(List<String>.filled(sources.length, ''));
      if (playerIndex >= 0 && playerIndex < _gaplessEntryIds.length) {
        _gaplessEntryIds[playerIndex] = currentEntryId;
      }
    }
    _scheduleGaplessLookahead();
  }

  void _emitPositionData() {
    try {
      if (_positionDataController.isClosed) return;
      final data = currentPositionData;
      final last = _lastEmittedPositionData;
      if (last != null &&
          (last.position - data.position).abs() < _positionDataThreshold &&
          last.duration == data.duration &&
          (last.bufferedPosition - data.bufferedPosition).abs() <
              _positionDataThreshold) {
        return;
      }
      _lastEmittedPositionData = data;
      _positionDataController.add(data);
    } catch (e, stackTrace) {
      logger.log(
        'Error emitting position data',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  void _debouncedStateUpdate() {
    _debounceTimer?.cancel();
    _debounceTimer = Timer(_debounceInterval, () {
      if (!_isUpdatingState) {
        _updatePlaybackState();
      }
    });
  }

  void _hydrateQueueEntryIds() {
    _queueEntryIds
      ..ensureIds(_queueList)
      ..ensureIds(_originalQueueList);
  }

  void _rebuildOriginalQueueEntryIndex() {
    _originalQueueEntriesById
      ..clear()
      ..addEntries(
        _originalQueueList.map(
          (song) => MapEntry(_queueEntryIds.ensureId(song), song),
        ),
      );
  }

  MediaItem _getMediaItemForQueue(Map song) {
    return mapToMediaItem(song).copyWith(id: _queueEntryIds.ensureId(song));
  }

  List<MediaItem> _buildQueueMediaItems() =>
      _queueList.map(_getMediaItemForQueue).toList(growable: false);

  bool _playerSourceMatchesCurrentSong() {
    if (!_hasCurrentQueueIndex) return false;

    final sourceTag = audioPlayer.sequenceState.currentSource?.tag;
    if (sourceTag is! MediaItem) return false;

    final sourceYtid = sourceTag.extras?['ytid']?.toString();
    final currentYtid = _queueList[_currentQueueIndex]['ytid']?.toString();
    if (sourceYtid != null &&
        sourceYtid.isNotEmpty &&
        currentYtid != null &&
        currentYtid.isNotEmpty) {
      return sourceYtid == currentYtid;
    }

    final currentId = _queueList[_currentQueueIndex]['id']?.toString();
    return currentId != null &&
        currentId.isNotEmpty &&
        sourceTag.id == currentId;
  }

  bool _currentPlayerSourceIsClipped() {
    // A clipped SponsorBlock child can report only its own duration. Keeping
    // the longer track metadata deliberately favors a stable full-track total
    // over briefly publishing a segment length in the system notification.
    return audioPlayer.sequenceState.currentSource is ClippingAudioSource;
  }

  bool _isCurrentMediaItemMatchingSong(
    MediaItem? currentItem,
    MediaItem currentQueueMediaItem,
    String? currentSongYtid,
  ) {
    if (currentItem == null) return false;

    if (currentItem.id == currentQueueMediaItem.id) {
      return true;
    }

    return currentSongYtid != null &&
        currentSongYtid.isNotEmpty &&
        currentItem.extras?['ytid']?.toString() == currentSongYtid;
  }

  void _updateCurrentMediaItemWithDuration(
    Duration duration, {
    bool preserveLongerKnown = false,
  }) {
    try {
      final queueIndex = _currentQueueIndex;
      if (queueIndex < 0 || queueIndex >= _queueList.length) return;

      final currentSong = _queueList[queueIndex];
      final currentMediaItem = _getMediaItemForQueue(currentSong);
      final currentSongYtid = currentSong['ytid']?.toString();
      final currentItem = mediaItem.valueOrNull;
      final isMatchingCurrentItem = _isCurrentMediaItemMatchingSong(
        currentItem,
        currentMediaItem,
        currentSongYtid,
      );

      final existingQueue = queue.valueOrNull;
      final queueItem =
          existingQueue != null && queueIndex < existingQueue.length
          ? existingQueue[queueIndex]
          : null;
      final storedDuration = readMediaDuration(currentSong['duration']);
      var stableDuration = storedDuration;
      if (isMatchingCurrentItem) {
        stableDuration = preferStableMediaDuration(
          stableDuration,
          currentItem?.duration,
          preserveLongerKnown: true,
        );
      }
      stableDuration = preferStableMediaDuration(
        stableDuration,
        queueItem?.duration,
        preserveLongerKnown: true,
      );
      stableDuration = preferStableMediaDuration(
        stableDuration,
        duration,
        preserveLongerKnown: preserveLongerKnown,
      );
      if (stableDuration == null) return;

      final durationSeconds = stableDuration.inSeconds;
      var queueMapChanged = false;
      if (!durationEquals(storedDuration, stableDuration)) {
        currentSong['duration'] = durationSeconds;
        queueMapChanged = true;
      }
      final queueEntryId = _queueEntryIds.ensureId(currentSong);
      final originalSong = _originalQueueEntriesById[queueEntryId];
      if (originalSong != null &&
          !durationEquals(
            readMediaDuration(originalSong['duration']),
            stableDuration,
          )) {
        originalSong['duration'] = durationSeconds;
      }

      var mediaItemChanged = false;
      if (currentItem != null &&
          isMatchingCurrentItem &&
          !durationEquals(currentItem.duration, stableDuration)) {
        mediaItem.add(currentItem.copyWith(duration: stableDuration));
        mediaItemChanged = true;
      } else if (!isMatchingCurrentItem) {
        mediaItem.add(currentMediaItem.copyWith(duration: stableDuration));
        mediaItemChanged = true;
      }

      listeningStatsService.updateListeningSessionDuration(
        currentSongYtid,
        stableDuration,
      );

      var publishedQueueChanged = false;
      if (existingQueue != null && queueItem != null) {
        if (!durationEquals(queueItem.duration, stableDuration)) {
          final updatedQueue = List<MediaItem>.from(existingQueue);
          updatedQueue[queueIndex] = queueItem.copyWith(
            duration: stableDuration,
          );
          queue.add(updatedQueue);
          publishedQueueChanged = true;
        }
      } else {
        final rebuiltQueue = _buildQueueMediaItems();
        if (queueIndex < rebuiltQueue.length) {
          rebuiltQueue[queueIndex] = rebuiltQueue[queueIndex].copyWith(
            duration: stableDuration,
          );
        }
        queue.add(rebuiltQueue);
        publishedQueueChanged = true;
      }

      if (queueMapChanged) {
        _queueMapStream.add(List.unmodifiable(_queueList));
      }
      if (mediaItemChanged || publishedQueueChanged) {
        _updatePlaybackState(force: true);
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error updating media item with duration',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  void resetListeningStatsSession({
    bool countCurrentTick = false,
    bool flushStats = true,
  }) {
    listeningStatsService.finishListeningSession(
      countCurrentTick: countCurrentTick,
      flushStats: flushStats,
    );
  }

  void startListeningStatsSessionIfNeeded() {
    listeningStatsService.startListeningSessionIfNeeded(
      currentSong: currentSong,
      isPlaying:
          audioPlayer.playing &&
          audioPlayer.processingState == ProcessingState.ready,
    );
  }

  Future<void> _initialize() async {
    try {
      if (isMobilePlatform) {
        final session = await AudioSession.instance;
        await session.configure(const AudioSessionConfiguration.music());
      }

      // Always set loop mode to off - we handle all repeating through _handleSongCompletion
      // This ensures ProcessingState.completed is always fired for song transitions
      await audioPlayer.setLoopMode(LoopMode.off);

      // The handler shuffles the queue itself. The player playlist stays in
      // queue order so album tracks can be appended for gapless playback.
      await audioPlayer.setShuffleModeEnabled(false);

      // Initialize equalizer once at startup
      unawaited(_ensureEqualizerConfigured());
    } catch (e, stackTrace) {
      logger.log(
        'Error initializing audio session',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  Future<bool> _ensureEqualizerConfigured({bool force = false}) async {
    if (_androidEqualizer == null) return false;
    if (_equalizerInitialized) return true;

    final now = DateTime.now();
    if (!force && now.isBefore(_equalizerRetryNotBefore)) {
      return false;
    }

    if (!force && audioPlayer.audioSource == null) {
      return false;
    }

    final inFlight = _equalizerInitFuture;
    if (inFlight != null) {
      return inFlight;
    }

    _equalizerInitFuture = _configureEqualizer();
    try {
      return await _equalizerInitFuture!;
    } finally {
      _equalizerInitFuture = null;
    }
  }

  Future<bool> _configureEqualizer() async {
    final equalizer = _androidEqualizer;
    if (equalizer == null) return false;

    try {
      final params = await equalizer.parameters.timeout(
        const Duration(seconds: 3),
      );

      final savedGains = equalizerBandGains.value;
      if (savedGains.isNotEmpty) {
        for (var i = 0; i < params.bands.length && i < savedGains.length; i++) {
          final clamped = savedGains[i].clamp(
            params.minDecibels,
            params.maxDecibels,
          );
          await params.bands[i].setGain(clamped);
        }
      }

      await equalizer.setEnabled(equalizerEnabled.value);
      _equalizerInitialized = true;
      _equalizerRetryNotBefore = DateTime.fromMillisecondsSinceEpoch(0);
      return true;
    } catch (e, stackTrace) {
      _equalizerRetryNotBefore = DateTime.now().add(
        const Duration(seconds: 10),
      );
      logger.log(
        'Equalizer initialization deferred',
        error: e,
        stackTrace: stackTrace,
      );
      return false;
    }
  }

  Future<AndroidEqualizerParameters?> getEqualizerParameters() async {
    final equalizer = _androidEqualizer;
    if (equalizer == null) return null;

    final initialized = await _ensureEqualizerConfigured();
    if (!initialized) return null;
    try {
      return await equalizer.parameters.timeout(const Duration(seconds: 2));
    } catch (e, stackTrace) {
      logger.log(
        'Failed to get equalizer parameters',
        error: e,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  Future<void> setEqualizerEnabled(bool enabled) async {
    final equalizer = _androidEqualizer;
    if (equalizer == null) return;

    final initialized = await _ensureEqualizerConfigured(force: true);
    if (!initialized) return;
    try {
      await equalizer.setEnabled(enabled);
      equalizerEnabled.value = enabled;
      unawaited(addOrUpdateData<bool>('settings', 'equalizerEnabled', enabled));
    } catch (e, stackTrace) {
      logger.log(
        'Failed to set equalizer enabled state',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> setEqualizerBandGain(int index, double gain) async {
    final equalizer = _androidEqualizer;
    if (equalizer == null) return;

    final initialized = await _ensureEqualizerConfigured(force: true);
    if (!initialized) return;

    try {
      final params = await equalizer.parameters;
      if (index < 0 || index >= params.bands.length) {
        return;
      }

      final clamped = gain.clamp(params.minDecibels, params.maxDecibels);
      await params.bands[index].setGain(clamped);

      final gains = params.bands.map((band) => band.gain).toList();
      equalizerBandGains.value = gains;
      unawaited(
        addOrUpdateData<List<double>>('settings', 'equalizerBandGains', gains),
      );
    } catch (e, stackTrace) {
      logger.log(
        'Failed to set equalizer band gain',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> resetEqualizerBands() async {
    final equalizer = _androidEqualizer;
    if (equalizer == null) return;

    final initialized = await _ensureEqualizerConfigured(force: true);
    if (!initialized) return;

    try {
      final params = await equalizer.parameters;
      for (final band in params.bands) {
        await band.setGain(0);
      }
      final gains = List<double>.filled(params.bands.length, 0);
      equalizerBandGains.value = gains;
      unawaited(
        addOrUpdateData<List<double>>('settings', 'equalizerBandGains', gains),
      );
    } catch (e, stackTrace) {
      logger.log(
        'Failed to reset equalizer bands',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  bool _hasSignificantPositionChange(
    Duration currentPosition,
    Duration lastUpdatePosition,
    DateTime lastUpdateTime,
    DateTime now,
    double speed,
  ) {
    final expectedPosition =
        lastUpdatePosition + (now.difference(lastUpdateTime)) * speed;
    return (currentPosition - expectedPosition).abs() >
        const Duration(milliseconds: 500);
  }

  void _updatePlaybackState({bool force = false}) {
    if (_isUpdatingState) {
      _pendingPlaybackStateUpdate = true;
      _pendingForcedPlaybackStateUpdate |= force;
      return;
    }

    _isUpdatingState = true;

    try {
      final now = DateTime.now();
      final currentPosition = audioPlayer.position;
      final playerProcessingState = audioPlayer.processingState;
      final isPlaying =
          audioPlayer.playing &&
          playerProcessingState != ProcessingState.completed;
      final currentState = playbackState.valueOrNull;
      final newProcessingState =
          _processingStateMap[playerProcessingState] ??
          AudioProcessingState.idle;
      final bufferedPosition = audioPlayer.bufferedPosition;

      final shouldEmitProgressTick =
          currentState != null &&
          isPlaying &&
          now.difference(currentState.updateTime) >= _playbackStateHeartbeat;
      final hasBufferedPositionChange =
          currentState == null ||
          (bufferedPosition - currentState.bufferedPosition).abs() >=
              const Duration(seconds: 1);

      final shouldUpdate =
          currentState == null ||
          currentState.playing != isPlaying ||
          currentState.processingState != newProcessingState ||
          currentState.queueIndex != _currentQueueIndex ||
          currentState.speed != audioPlayer.speed ||
          shouldEmitProgressTick ||
          hasBufferedPositionChange ||
          (_hasSignificantPositionChange(
            currentPosition,
            currentState.updatePosition,
            currentState.updateTime,
            now,
            currentState.speed,
          ));

      if (force || shouldUpdate) {
        playbackState.add(
          PlaybackState(
            controls: _controls(isPlaying),
            systemActions: const {
              MediaAction.seek,
              MediaAction.seekForward,
              MediaAction.seekBackward,
            },
            androidCompactActionIndices: const [0, 1, 3],
            processingState: newProcessingState,
            playing: isPlaying,
            updatePosition: currentPosition,
            bufferedPosition: bufferedPosition,
            speed: audioPlayer.speed,
            queueIndex:
                _currentQueueIndex >= 0 &&
                    _currentQueueIndex < _queueList.length
                ? _currentQueueIndex
                : null,
            updateTime: now,
          ),
        );
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error updating playback state',
        error: e,
        stackTrace: stackTrace,
      );
    } finally {
      _isUpdatingState = false;
      if (_pendingPlaybackStateUpdate) {
        final forcePendingUpdate = _pendingForcedPlaybackStateUpdate;
        _pendingPlaybackStateUpdate = false;
        _pendingForcedPlaybackStateUpdate = false;
        _updatePlaybackState(force: forcePendingUpdate);
      }
    }
  }

  void _handleProcessingStateChange(ProcessingState state) {
    try {
      if (state == ProcessingState.completed) {
        if (_crossfadeActive) {
          // A blend owns this hand-over to the next song. An end-of-song
          // sleep timer still wins: cancel the blend and stop.
          if (sleepTimerEndOfSong) {
            sleepTimerExpired = true;
            sleepTimerEndOfSong = false;
            unawaited(stop());
            sleepTimerNotifier.value = null;
          }
          return;
        }
        if (sleepTimerEndOfSong) {
          sleepTimerExpired = true;
          sleepTimerEndOfSong = false;
          stop();
          sleepTimerNotifier.value = null;
          return;
        }

        listeningStatsService.finishListeningSession(
          countCurrentTick: true,
          wasPlaying: true,
        );

        if (!sleepTimerExpired && !_completionEventPending) {
          _completionEventPending = true;

          Future.microtask(() async {
            try {
              if (!sleepTimerExpired && _completionEventPending) {
                await _handleSongCompletion();
              }
            } finally {
              // Only reset if still marked as pending (another event didn't override)
              if (_completionEventPending) {
                _completionEventPending = false;
                _completionHandlerLoadStarted = false;
              }
            }
          });
        }
      } else if (state == ProcessingState.ready) {
        _completionEventPending = false;
        _completionHandlerLoadStarted = false;

        // Clear the expired flag so future song completions are not
        // blocked after a sleep timer fired in a previous session.
        // Do NOT touch sleepTimerEndOfSong here — 'ready' fires not
        // only for new songs but also on buffering recovery within the
        // same song, which would cancel an active "end of song" timer.
        sleepTimerExpired = false;
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error handling processing state change',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  bool _canRetryPlayback(int index) =>
      (index >= 0 && index + 1 < _queueList.length) ||
      (repeatNotifier.value == AudioServiceRepeatMode.all &&
          _queueList.isNotEmpty) ||
      playNextSongAutomatically.value;

  void _handlePlaybackError({int? failedIndex}) {
    _consecutiveErrors++;
    logger.log(
      'Playback error occurred. Consecutive errors: $_consecutiveErrors',
      error: _lastError,
    );

    if (_consecutiveErrors >= _maxConsecutiveErrors) {
      logger.log('Max consecutive errors reached. Stopping playback.');
      unawaited(stop());
      return;
    }

    final retryIndex = failedIndex ?? _currentQueueIndex;
    if (_canRetryPlayback(retryIndex)) {
      final previousIndex = _currentQueueIndex;
      final transition = _songTransitionCounter;
      Future.delayed(_errorRetryDelay, () {
        if (_currentQueueIndex == previousIndex &&
            _songTransitionCounter == transition) {
          _skipToNextFrom(retryIndex);
        }
      });
    } else {
      _lastError = null;
    }
  }

  Future<void> _handleSongCompletion() async {
    if (_crossfadeActive) return;
    try {
      if (_hasCurrentQueueIndex) {
        _addToHistory(_queueList[_currentQueueIndex]);
      }

      // Determine what to play next based on queue position and repeat mode
      if (repeatNotifier.value == AudioServiceRepeatMode.one) {
        // Repeat single song - play current song again
        await playAgain();
      } else {
        // For all other cases (next song, repeat all, auto-play), skipToNext handles it
        await skipToNext();
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error handling song completion',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  /// Queues one similar song when the current song is the last of the queue.
  Future<void> _backgroundAddSongsToQueue() async {
    // Repeat modes keep the queue cycling, so extending it would corrupt it.
    if (offlineMode.value ||
        hasNext ||
        repeatNotifier.value != AudioServiceRepeatMode.none) {
      return;
    }

    final baseYtid = _getCurrentSongForRecommendations()?['ytid']?.toString();
    if (baseYtid == null || baseYtid.isEmpty || isLocalSongId(baseYtid)) return;

    try {
      final knownYtids = <String>{};
      for (final song in _queueList) {
        if (song['ytid'] != null) knownYtids.add(song['ytid'].toString());
      }
      for (final song in _historyList) {
        if (song['ytid'] != null) knownYtids.add(song['ytid'].toString());
      }

      final recommended =
          await getSimilarSong(baseYtid, excludedYtIds: knownYtids).timeout(
            const Duration(seconds: 10),
            onTimeout: () {
              logger.log('Background song fetch timed out');
              return null;
            },
          );

      // The user may have skipped, paused or extended the queue meanwhile.
      final isStillRelevant =
          audioPlayer.playing &&
          !hasNext &&
          _getCurrentSongForRecommendations()?['ytid']?.toString() == baseYtid;
      if (recommended == null || !isStillRelevant) return;

      await _insertRecommendedSong(recommended);
    } catch (e, stackTrace) {
      logger.log(
        'Error in background song addition',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  Map? _getCurrentSongForRecommendations() {
    final currentMediaItem = mediaItem.valueOrNull;

    if (currentMediaItem == null || currentMediaItem.id.isEmpty) {
      logger.log('No current media item available');
      return null;
    }

    return mediaItemToMap(currentMediaItem);
  }

  void _addToHistory(Map song) {
    try {
      final historySong = cloneMap(song);
      _historyList.insert(0, historySong);

      // Clear manually added/auto-picked flags since song has been played
      song['isManuallyAdded'] = false;
      song['isAutoPicked'] = false;

      if (_historyList.length > _maxHistorySize) {
        _historyList.removeRange(_maxHistorySize, _historyList.length);
      }
    } catch (e, stackTrace) {
      logger.log('Error adding to history', error: e, stackTrace: stackTrace);
    }
  }

  Future<void> addToQueue(Map song, {bool playNext = false}) async {
    try {
      if (song['ytid'] == null || song['ytid'].toString().isEmpty) {
        logger.log('Invalid song data for queue');
        return;
      }

      final insertIndex = playNext
          ? (_currentQueueIndex + 1).clamp(0, _queueList.length)
          : _queueList.length;

      final isFirstSong = await _insertSongToQueueInternal(
        song,
        insertIndex,
        flagName: 'isManuallyAdded',
      );

      if (isFirstSong) {
        await _playFromQueue(0);
      }
    } catch (e, stackTrace) {
      logger.log('Error adding to queue', error: e, stackTrace: stackTrace);
    }
  }

  Future<void> _insertRecommendedSong(Map song) async {
    try {
      if (song['ytid'] == null || song['ytid'].toString().isEmpty) {
        logger.log('Invalid recommended song data for queue');
        return;
      }

      final insertIndex = _queueList.length;

      // Check BEFORE insertion: is the current song the last in queue?
      final isCurrentSongAtEnd =
          _queueList.isNotEmpty && _currentQueueIndex == _queueList.length - 1;

      final isFirstSong = await _insertSongToQueueInternal(
        song,
        insertIndex,
        flagName: 'isAutoPicked',
      );

      final shouldPlayInsertedSong =
          playNextSongAutomatically.value &&
          !sleepTimerExpired &&
          _currentLoadingIndex == -1 &&
          audioPlayer.processingState == ProcessingState.completed &&
          isCurrentSongAtEnd;

      if (shouldPlayInsertedSong) {
        await _playFromQueue(insertIndex);
      } else if (isFirstSong) {
        await _playFromQueue(0);
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error inserting recommended song',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  Future<bool> _insertSongToQueueInternal(
    Map song,
    int insertIndex, {
    required String flagName,
  }) async {
    final queueSong = _queueEntryIds.createSong(song);
    queueSong[flagName] = true;
    _queueList.insert(insertIndex, queueSong);

    final isFirstSong = _currentQueueIndex < 0;
    if (isFirstSong) {
      _currentQueueIndex = 0;
    }

    _updateQueueMediaItems();
    _cleanupOldPreloadedSongs();
    await _resyncGaplessAfterQueueChange();

    return !audioPlayer.playing && _queueList.length == 1;
  }

  void _cleanupOldPreloadedSongs() {
    Future.microtask(() async {
      try {
        final queueYtIds = _queueList
            .map((song) => song['ytid']?.toString())
            .where((ytid) => ytid != null)
            .toSet();

        _preloadedYtIds.removeWhere((ytid) => !queueYtIds.contains(ytid));
        _preloadingYtIds.removeWhere((ytid) => !queueYtIds.contains(ytid));
      } catch (e, stackTrace) {
        logger.log(
          'Error cleaning up preloaded songs',
          error: e,
          stackTrace: stackTrace,
        );
      }
    });
  }

  Future<void> addPlaylistToQueue(
    List<Map> songs, {
    bool replace = false,
    int? startIndex,
    bool? shuffle,
    String? gaplessGroup,
  }) async {
    try {
      if (_crossfadeActive) {
        _songTransitionCounter++;
        await _resetCrossfadeState();
      }
      final manuallyAddedSongs = replace ? _getUnplayedManualSongs() : <Map>[];
      final shuffleAfterReplace = shuffle ?? shuffleNotifier.value;
      if (replace) {
        _queueList.clear();
        _originalQueueList.clear();
        _originalQueueEntriesById.clear();
        _currentQueueIndex = 0;
        _currentLoadingIndex = -1;
        _currentLoadingTransitionId = -1;
        _resetPreloadingState();
        if (shuffleNotifier.value != shuffleAfterReplace) {
          shuffleNotifier.value = shuffleAfterReplace;
          unawaited(
            Hive.box('settings').put('shuffleEnabled', shuffleAfterReplace),
          );
          // The queue list is shuffled below; keep the player playlist in
          // queue order for gapless album tracks.
          await audioPlayer.setShuffleModeEnabled(false);
        }
      }

      int? targetQueueIndex;
      Map? startSong;
      final newSongs = <Map>[];
      final appendedStartQueueIndex = !replace && startIndex != null
          ? appendedQueueIndexForSourceIndex(
              songs,
              startIndex,
              _queueList.length,
            )
          : null;

      final groupTag = gaplessGroup?.trim();
      for (var i = 0; i < songs.length; i++) {
        final song = songs[i];
        if (song['ytid'] != null && song['ytid'].toString().isNotEmpty) {
          final queueSong = _queueEntryIds.createSong(
            groupTag != null && groupTag.isNotEmpty
                ? {...song, gaplessGroupKey: groupTag}
                : song,
          );
          if (replace) {
            newSongs.add(queueSong);
            if (startIndex == i) startSong = queueSong;
          } else {
            _queueList.add(queueSong);
          }
        }
      }

      if (replace) {
        if (shuffleAfterReplace && newSongs.isNotEmpty) {
          _originalQueueList.addAll(cloneMaps(newSongs));
          _rebuildOriginalQueueEntryIndex();
          newSongs
            ..remove(startSong)
            ..shuffle();
          _queueList
            ..addAll(startSong != null ? [startSong] : <Map>[])
            ..addAll(newSongs);
          targetQueueIndex = 0;
        } else {
          _queueList.addAll(newSongs);
          if (startSong != null) {
            targetQueueIndex = _queueList.indexOf(startSong);
          }
        }
      }

      if (replace && manuallyAddedSongs.isNotEmpty) {
        // Always insert after the starting song index
        final insertIndex = (targetQueueIndex ?? 0) + 1;
        final safeInsertIndex = insertIndex > _queueList.length
            ? _queueList.length
            : insertIndex;
        _queueList.insertAll(safeInsertIndex, manuallyAddedSongs);
      }

      _hydrateQueueEntryIds();
      _updateQueueMediaItems();
      await _resyncGaplessAfterQueueChange();

      if (targetQueueIndex != null) {
        await _playFromQueue(targetQueueIndex);
      } else if (appendedStartQueueIndex != null) {
        await _playFromQueue(appendedStartQueueIndex);
      } else if (replace && _queueList.isNotEmpty) {
        await _playFromQueue(0);
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error adding playlist to queue',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> removeFromQueue(int index) async {
    try {
      if (index < 0 || index >= _queueList.length) return;

      if (_crossfadeActive) {
        _songTransitionCounter++;
        await _resetCrossfadeState();
      }

      final removedSong = _queueList[index];
      final removedQueueEntryId = _queueEntryIds.ensureId(removedSong);
      _queueList.removeAt(index);

      if (shuffleNotifier.value && _originalQueueList.isNotEmpty) {
        _originalQueueList.removeWhere(
          (s) => _queueEntryIds.ensureId(s) == removedQueueEntryId,
        );
        _rebuildOriginalQueueEntryIndex();
      }

      if (index == _currentLoadingIndex) {
        _currentLoadingIndex = -1;
        _currentLoadingTransitionId = -1;
      } else if (index < _currentLoadingIndex) {
        _currentLoadingIndex--;
      }

      if (index < _currentQueueIndex) {
        _currentQueueIndex--;
      } else if (index == _currentQueueIndex) {
        if (_queueList.isEmpty) {
          await stop();
        } else {
          if (_currentQueueIndex >= _queueList.length) {
            _currentQueueIndex = _queueList.length - 1;
          }
          await _playFromQueue(_currentQueueIndex);
        }
      }

      _hydrateQueueEntryIds();
      _updateQueueMediaItems();
      await _resyncGaplessAfterQueueChange();
    } catch (e, stackTrace) {
      logger.log('Error removing from queue', error: e, stackTrace: stackTrace);
    }
  }

  void _moveQueueEntry(int oldIndex, int newIndex) {
    if (_crossfadeActive) {
      _songTransitionCounter++;
      unawaited(_resetCrossfadeState());
    }
    final song = _queueList.removeAt(oldIndex);
    _queueList.insert(newIndex, song);
    _currentQueueIndex = indexAfterQueueReorder(
      _currentQueueIndex,
      oldIndex,
      newIndex,
    );
    _currentLoadingIndex = indexAfterQueueReorder(
      _currentLoadingIndex,
      oldIndex,
      newIndex,
    );
    _updateQueueMediaItems();
    unawaited(_resyncGaplessAfterQueueChange());
  }

  Future<void> reorderQueue(int oldIndex, int newIndex) async {
    try {
      _queueEntryIds.ensureIds(_queueList);

      if (oldIndex < 0 ||
          oldIndex >= _queueList.length ||
          newIndex < 0 ||
          newIndex > _queueList.length - 1) {
        return;
      }

      _moveQueueEntry(oldIndex, newIndex);
    } catch (e, stackTrace) {
      logger.log('Error reordering queue', error: e, stackTrace: stackTrace);
    }
  }

  Future<void> reorderQueueById(String queueEntryId, int targetIndex) async {
    try {
      _queueEntryIds.ensureIds(_queueList);

      final oldIndex = _queueList.indexWhere(
        (s) => _queueEntryIds.ensureId(s) == queueEntryId,
      );
      if (oldIndex == -1) return;

      final newIndex = targetIndex.clamp(0, _queueList.length - 1);
      _moveQueueEntry(oldIndex, newIndex);
    } catch (e, stackTrace) {
      logger.log(
        'Error reordering queue by id',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  void clearQueue() {
    try {
      _songTransitionCounter++;
      unawaited(_resetCrossfadeState());
      final currentSong = _hasCurrentQueueIndex
          ? cloneMap(_queueList[_currentQueueIndex])
          : null;

      _queueList.clear();
      _originalQueueList.clear();
      _originalQueueEntriesById.clear();

      if (currentSong != null) {
        _queueList.add(currentSong);
        _originalQueueList.add(cloneMap(currentSong));
        _rebuildOriginalQueueEntryIndex();
      }

      _currentQueueIndex = currentSong != null ? 0 : -1;
      _currentLoadingIndex = -1;
      _currentLoadingTransitionId = -1;
      _resetPreloadingState();
      _hydrateQueueEntryIds();
      _updateQueueMediaItems();
      _updatePlaybackState();
      unawaited(_resyncGaplessAfterQueueChange());
    } catch (e, stackTrace) {
      logger.log('Error clearing queue', error: e, stackTrace: stackTrace);
    }
  }

  void _updateQueueMediaItems() {
    try {
      _queueEntryIds.ensureIds(_queueList);

      final mediaItems = _buildQueueMediaItems();
      queue.add(mediaItems);

      _queueMapStream.add(List.unmodifiable(_queueList));

      if (_currentQueueIndex >= 0 && _currentQueueIndex < mediaItems.length) {
        final currentMediaItem = mediaItems[_currentQueueIndex];
        mediaItem.add(currentMediaItem);
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error updating queue media items',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  void _emitOptimisticLoadingState({
    Map? song,
    int? queueIndex,
    bool includeMediaItem = false,
    String? mediaId,
  }) {
    try {
      if (includeMediaItem && song != null) {
        var immediateMediaItem = mapToMediaItem(song);
        if (mediaId != null) {
          immediateMediaItem = immediateMediaItem.copyWith(id: mediaId);
        }
        Future.microtask(() {
          mediaItem.add(immediateMediaItem);
        });
      }

      playbackState.add(
        PlaybackState(
          controls: [
            MediaControl.skipToPrevious,
            MediaControl.pause,
            MediaControl.stop,
            MediaControl.skipToNext,
          ],
          systemActions: const {
            MediaAction.seek,
            MediaAction.seekForward,
            MediaAction.seekBackward,
          },
          androidCompactActionIndices: const [0, 1, 3],
          processingState: AudioProcessingState.loading,
          speed: audioPlayer.speed,
          queueIndex:
              queueIndex ?? (_hasCurrentQueueIndex ? _currentQueueIndex : null),
          updateTime: DateTime.now(),
        ),
      );
    } catch (e, stackTrace) {
      logger.log(
        'Error emitting optimistic loading state',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> _playFromQueue(int index, {bool playWhenReady = true}) async {
    if (index < 0 || index >= _queueList.length) {
      logger.log('Invalid queue index: $index');
      return;
    }

    // If already loading any song, skip the request
    // UNLESS we're in the middle of handling a completion event (allow one load attempt)
    if (_currentLoadingIndex == index && !_completionEventPending) {
      return;
    }

    if (_currentLoadingIndex >= 0 &&
        _completionEventPending &&
        !_completionHandlerLoadStarted) {
      _completionHandlerLoadStarted = true;
    } else if (_currentLoadingIndex >= 0 &&
        _completionEventPending &&
        _completionHandlerLoadStarted) {
      return;
    }

    _beginGaplessReplace();

    // Start new transition
    _songTransitionCounter++;
    final currentTransitionId = _songTransitionCounter;
    _currentLoadingIndex = index;
    _currentLoadingTransitionId = currentTransitionId;
    _queuePlayWhenReady = playWhenReady;
    await _resetCrossfadeState();

    try {
      final previousQueueIndex = _currentQueueIndex;
      final previousMediaItem = mediaItem.valueOrNull;
      _currentQueueIndex = index;

      final currentSong = _queueList[_currentQueueIndex];
      final currentMediaItem = _getMediaItemForQueue(currentSong);
      final uniqueId = currentMediaItem.id;

      await Future.microtask(() {
        mediaItem.add(currentMediaItem);
      });

      _emitOptimisticLoadingState(
        queueIndex: _currentQueueIndex,
        mediaId: uniqueId,
      );

      final success = await playSong(
        _queueList[index],
        mediaId: uniqueId,
        transitionId: currentTransitionId,
        playWhenReady: playWhenReady,
      );

      // Only process result if this is still the current transition
      if (currentTransitionId == _currentLoadingTransitionId) {
        if (success) {
          _consecutiveErrors = 0;
          _preloadUpcomingSongs();
          // Trigger background song addition if auto-play is enabled
          if (playNextSongAutomatically.value) {
            unawaited(_backgroundAddSongsToQueue());
          }
        } else {
          _currentQueueIndex = previousQueueIndex;
          mediaItem.add(previousMediaItem);
          _updatePlaybackState();
          _handlePlaybackError(failedIndex: index);
        }
      }
    } catch (e, stackTrace) {
      logger.log('Error playing from queue', error: e, stackTrace: stackTrace);
      if (!_isStaleTransition(currentTransitionId)) {
        _handlePlaybackError(failedIndex: index);
      }
    } finally {
      // Only reset if this is still the transition that started it
      if (currentTransitionId == _currentLoadingTransitionId) {
        _currentLoadingIndex = -1;
        _currentLoadingTransitionId = -1;
      }
    }
  }

  void _preloadUpcomingSongs() {
    // Don't attempt to preload while offline mode is enabled or no current song
    if (offlineMode.value || _currentQueueIndex < 0) return;

    Future.microtask(() async {
      try {
        final songsToPreload = <Map>[];

        for (var i = 1; i <= _queueLookahead; i++) {
          final nextIndex = _currentQueueIndex + i;
          if (nextIndex < _queueList.length) {
            final nextSong = _queueList[nextIndex];
            final ytid = nextSong['ytid'];

            if (ytid != null &&
                !isLocalSongId(ytid) &&
                !isSongAlreadyOffline(ytid) &&
                !_preloadedYtIds.contains(ytid) &&
                !_preloadingYtIds.contains(ytid)) {
              songsToPreload.add(nextSong);
            }
          }
        }

        await _preloadSongsSequentially(songsToPreload);
      } catch (e, stackTrace) {
        logger.log(
          'Error in _preloadUpcomingSongs',
          error: e,
          stackTrace: stackTrace,
        );
      }
    });
  }

  Future<void> _preloadSongsSequentially(List<Map> songsToPreload) async {
    for (final song in songsToPreload) {
      while (_activePreloadCount >= _maxConcurrentPreloads) {
        await Future.delayed(const Duration(milliseconds: 100));
      }

      final ytid = song['ytid'];
      if (ytid == null || _preloadingYtIds.contains(ytid)) {
        continue;
      }

      unawaited(_preloadSingleSongControlled(song));
    }
  }

  Future<void> _preloadSingleSongControlled(Map nextSong) async {
    final ytid = nextSong['ytid'];
    if (ytid == null || isLocalSongId(ytid)) return;

    _preloadingYtIds.add(ytid);
    _activePreloadCount++;
    String? preloadUrl;

    try {
      // Don't attempt to fetch remote streams while offline mode is enabled
      if (offlineMode.value) {
        logger.log('Offline mode enabled; skipping preload for $ytid');
        preloadUrl = null;
      } else {
        // fetchSongStreamUrl handles caching, freshness checks, and validation
        preloadUrl = await fetchSongStreamUrl(ytid, nextSong['isLive'] ?? false)
            .timeout(
              const Duration(seconds: 8),
              onTimeout: () {
                logger.log('Preload timeout for song $ytid');
                return null;
              },
            );
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error preloading song $ytid',
        error: e,
        stackTrace: stackTrace,
      );
    } finally {
      _preloadingYtIds.remove(ytid);
      if (_activePreloadCount > 0) {
        _activePreloadCount--;
      }
      if (preloadUrl != null && preloadUrl.isNotEmpty) {
        _preloadedYtIds.add(ytid);
      }
    }
  }

  Map? _firstPlayableSong(Iterable songs) {
    for (final song in songs.whereType<Map>()) {
      if (songYtid(song) != null) return song;
    }
    return null;
  }

  Map? _findResumableSongByYtid(String? ytid) {
    if (ytid == null || ytid.isEmpty) return null;

    final activeSong = currentSong;
    if (activeSong?['ytid']?.toString() == ytid) return activeSong;

    for (final source in [
      _queueList,
      userRecentlyPlayed.value,
      userOfflineSongs.value,
      userLikedSongsList.value,
    ]) {
      final song = findSongByYtid(source, ytid);
      if (song != null) return song;
    }

    return null;
  }

  @override
  Map? latestResumableSong() {
    final activeSong = currentSong;
    if (activeSong != null && songYtid(activeSong) != null) return activeSong;

    final activeMediaItem = mediaItem.valueOrNull;
    final activeYtid = activeMediaItem?.extras?['ytid']?.toString();
    final activeMediaSong = _findResumableSongByYtid(activeYtid);
    if (activeMediaSong != null) return activeMediaSong;
    if (activeYtid != null &&
        activeYtid.isNotEmpty &&
        activeMediaItem != null) {
      return mediaItemToMap(activeMediaItem);
    }

    return _firstPlayableSong(userRecentlyPlayed.value) ??
        _firstPlayableSong(userOfflineSongs.value) ??
        _firstPlayableSong(userLikedSongsList.value);
  }

  @override
  Map<String, dynamic>? normaliseResumableSong(Map song) {
    final ytid = songYtid(song);
    if (ytid == null) return null;

    final normalised = cloneMap(song);
    normalised['id'] = ytid;
    normalised['ytid'] = ytid;
    normalised['highResImage'] ??=
        normalised['image'] ?? normalised['lowResImage'] ?? '';
    normalised['lowResImage'] ??= normalised['highResImage'];
    normalised['isLive'] ??= false;
    return normalised;
  }

  @override
  Future<void> playResumableSong(Map song) async {
    final normalisedSong = normaliseResumableSong(song);
    if (normalisedSong == null) return;

    await playPlaylistSong(
      playlist: {
        'title': 'Musify',
        'source': 'system-recent',
        'list': [normalisedSong],
      },
      songIndex: 0,
    );
  }

  // Android Auto / MediaBrowserService callbacks

  @override
  List<Map> get browserQueue => _queueList;

  @override
  Stream<List<MediaItem>> get browserQueueStream => queue;

  @override
  String ensureBrowserQueueEntryId(Map song) => _queueEntryIds.ensureId(song);

  @override
  void logBrowserError(
    String message, {
    Object? error,
    StackTrace? stackTrace,
  }) {
    logger.log(message, error: error, stackTrace: stackTrace);
  }

  @override
  Future<void> resumeAudio() => play();

  @override
  Future<void> playBrowserPlaylist(List<Map> songs, {required int songIndex}) =>
      addPlaylistToQueue(songs, replace: true, startIndex: songIndex);

  @override
  void publishPreparedBrowserItem(MediaItem item) {
    mediaItem.add(item);
    queue.add([item]);
    playbackState.add(
      PlaybackState(
        controls: _controls(false),
        systemActions: const {
          MediaAction.seek,
          MediaAction.seekForward,
          MediaAction.seekBackward,
        },
        androidCompactActionIndices: const [0, 1, 3],
        processingState: AudioProcessingState.ready,
        queueIndex: 0,
        updateTime: DateTime.now(),
      ),
    );
  }

  @override
  Future<List<MediaItem>> getChildren(
    String parentMediaId, [
    Map<String, dynamic>? options,
  ]) => _androidAutoBrowser.children(parentMediaId);

  @override
  ValueStream<Map<String, dynamic>> subscribeToChildren(String parentMediaId) =>
      _androidAutoBrowser.subscribeToChildren(parentMediaId);

  @override
  Future<List<MediaItem>> search(
    String query, [
    Map<String, dynamic>? extras,
  ]) => _androidAutoBrowser.search(query);

  @override
  Future<void> playFromSearch(String query, [Map<String, dynamic>? extras]) =>
      _androidAutoBrowser.playFromSearch(query);

  @override
  Future<MediaItem?> getMediaItem(String mediaId) =>
      _androidAutoBrowser.mediaItemForId(mediaId);

  @override
  Future<void> prepareFromMediaId(
    String mediaId, [
    Map<String, dynamic>? extras,
  ]) => _androidAutoBrowser.prepareFromId(mediaId);

  @override
  Future<void> playFromMediaId(
    String mediaId, [
    Map<String, dynamic>? extras,
  ]) async {
    await _androidAutoBrowser.playFromMediaId(mediaId);
  }

  // Audio service lifecycle

  @override
  Future<void> onTaskRemoved() async {
    try {
      await stop();
      if (isMobilePlatform) {
        final session = await AudioSession.instance;
        await session.setActive(false);
      }
    } catch (e, stackTrace) {
      logger.log('Error in onTaskRemoved', error: e, stackTrace: stackTrace);
    }
    await super.onTaskRemoved();
  }

  @override
  Future<void> play() async {
    if (isDesktopPlatform && _currentLoadingIndex >= 0)
      _queuePlayWhenReady = true;
    try {
      if (audioPlayer.audioSource == null) {
        final recentSong = latestResumableSong();
        if (recentSong != null) {
          await playResumableSong(recentSong);
          return;
        }
      }
      // Do NOT await play(): its future only completes when playback pauses/
      // stops/finishes (just_audio semantics), which would defer the resume
      // below until the song ended - losing the whole session.
      unawaited(
        audioPlayer.play().catchError((Object e, StackTrace stackTrace) {
          logger.log(
            'Error starting playback',
            error: e,
            stackTrace: stackTrace,
          );
          _lastError = e.toString();
        }),
      );
      _rebuildGaplessMappingForResume();
      if (audioPlayer.processingState == ProcessingState.ready) {
        listeningStatsService.resumeListeningSession(currentSong: currentSong);
      }
    } catch (e, stackTrace) {
      logger.log('Error in play()', error: e, stackTrace: stackTrace);
      _lastError = e.toString();
    }
  }

  @override
  Future<void> pause() async {
    if (isDesktopPlatform && _currentLoadingIndex >= 0)
      _queuePlayWhenReady = false;
    try {
      listeningStatsService.recordListeningSessionProgress(
        wasPlaying: audioPlayer.playing,
      );
      unawaited(listeningStatsService.flush());
      await _resetCrossfadeState();
      await audioPlayer.pause();
    } catch (e, stackTrace) {
      logger.log('Error in pause()', error: e, stackTrace: stackTrace);
    }
  }

  Future<void> setVolume(double value) async {
    try {
      final clamped = value.clamp(0.0, 1.0);
      _baseVolume = clamped;
      if (!_volumeController.isClosed) _volumeController.add(clamped);
      if (_crossfadeRampRunning) {
        final stopwatch = _crossfadeStopwatch;
        final progress = stopwatch == null
            ? 0.0
            : fadeProgress(stopwatch.elapsed, _crossfadeLength);
        await _setPlayerVolumeSafely(
          audioPlayer,
          fadeOutVolume(progress) * clamped,
        );
        final incoming = _crossfadePlayer;
        if (incoming != null) {
          await _setPlayerVolumeSafely(
            incoming,
            fadeInVolume(progress) * clamped,
          );
        }
        return;
      }
      await _setPlayerVolumeSafely(audioPlayer, clamped);
    } catch (e, stackTrace) {
      logger.log('Error in setVolume()', error: e, stackTrace: stackTrace);
    }
  }

  @override
  Future<void> stop() async {
    _debounceTimer?.cancel();
    _completionEventPending = false;
    _currentLoadingIndex = -1;
    _currentLoadingTransitionId = -1;
    _lastError = null;
    _consecutiveErrors = 0;
    try {
      listeningStatsService.finishListeningSession(
        countCurrentTick: true,
        wasPlaying: audioPlayer.playing,
      );
      await _resetCrossfadeState(restoreVolume: false);
      await _trimGaplessLookahead();
      _beginGaplessReplace();
      await audioPlayer.stop();
      _resetPreloadingState();
    } catch (e, stackTrace) {
      logger.log('Error in stop()', error: e, stackTrace: stackTrace);
    }
    await super.stop();
  }

  /// Returns unplayed manually added songs after the current queue index.
  List<Map> _getUnplayedManualSongs() {
    return _queueList
        .skip(_currentQueueIndex >= 0 ? _currentQueueIndex + 1 : 0)
        .where(
          (song) =>
              song['isManuallyAdded'] == true && song['isAutoPicked'] != true,
        )
        .toList();
  }

  void _resetPreloadingState() {
    _activePreloadCount = 0;
    _preloadingYtIds.clear();
    _preloadedYtIds.clear();
  }

  @override
  Future<void> setSpeed(double speed) async {
    await audioPlayer.setSpeed(speed);
    _updatePlaybackState();
  }

  @override
  Future<void> seek(Duration position) async {
    try {
      await _resetCrossfadeState();
      listeningStatsService.recordListeningSessionProgress(
        wasPlaying: audioPlayer.playing,
      );
      await audioPlayer.seek(position);
      unawaited(listeningStatsService.flush());
    } catch (e, stackTrace) {
      logger.log('Error in seek()', error: e, stackTrace: stackTrace);
    }
  }

  @override
  Future<void> fastForward() {
    final target = audioPlayer.position + const Duration(seconds: 15);
    final trackDuration = audioPlayer.duration;
    final clamped = (trackDuration != null && target > trackDuration)
        ? trackDuration
        : target;
    return seek(clamped);
  }

  @override
  Future<void> rewind() {
    final target = audioPlayer.position - const Duration(seconds: 15);
    final clamped = target < Duration.zero ? Duration.zero : target;
    return seek(clamped);
  }

  Future<bool> _resolveOfflineAndSetPaths(Map songData) async {
    try {
      final ytid = songData['ytid']?.toString();
      if (ytid != null && ytid.isNotEmpty) {
        final offlineSong = getOfflineSongByYtid(ytid);
        if (offlineSong.isNotEmpty) {
          final audioPath = offlineSong['audioPath']?.toString();
          if (audioPath != null && audioPath.isNotEmpty) {
            final f = File(audioPath);
            if (await f.exists()) {
              songData['audioPath'] = audioPath;
              if (offlineSong['artworkPath'] != null) {
                songData['artworkPath'] = offlineSong['artworkPath'];
              }
              return true;
            }
          }
        }
      }
    } catch (e, st) {
      logger.log(
        'Error while checking offline songs',
        error: e,
        stackTrace: st,
      );
    }

    // Fallback: prefer an existing local `audioPath` on the passed song
    // object if the file exists.
    try {
      final path = songData['audioPath']?.toString();
      if (path != null && path.isNotEmpty) {
        final f = File(path);
        if (await f.exists()) return true;
      }
    } catch (_) {}

    return false;
  }

  /// Check if the given transitionId is stale (outdated by a newer request).
  bool _isStaleTransition(int? transitionId) {
    return transitionId != null && transitionId != _currentLoadingTransitionId;
  }

  Future<bool> playSong(
    Map song, {
    String? mediaId,
    int? transitionId,
    bool playWhenReady = true,
  }) async {
    try {
      final songData = cloneMap(song);

      if (songData['ytid'] == null || songData['ytid'].toString().isEmpty) {
        logger.log('Invalid song data: missing ytid');
        return false;
      }

      _lastError = null;
      final local = isLocalSongId(songData['ytid']);
      final localPlayback = local
          ? await _resolvePlaybackSource(songData)
          : null;
      if (_isStaleTransition(transitionId)) return false;
      if (local && localPlayback == null) {
        _lastError = 'Local audio file is unavailable';
        onLocalFileUnavailable?.call();
        return false;
      }
      if (audioPlayer.playing) {
        listeningStatsService.recordListeningSessionProgress(
          wasPlaying: audioPlayer.playing,
        );
        await audioPlayer.pause();
      }

      final playback = localPlayback ?? await _resolvePlaybackSource(songData);

      // Abort if a newer song was requested while we were fetching the stream URL.
      // This is the primary guard against the race condition where a slow streaming
      // load overrides a song the user already switched to.
      if (_isStaleTransition(transitionId)) {
        logger.log(
          'Song load superseded by newer request, aborting: ${songData['ytid']}',
        );
        return false;
      }

      if (playback == null) {
        _lastError = 'Failed to get song URL';
        return false;
      }

      _emitOptimisticLoadingState(
        song: songData,
        includeMediaItem: true,
        mediaId: mediaId,
      );

      final audioSource = await buildAudioSource(
        songData,
        playback.songUrl,
        playback.isOffline,
      );

      // Check again after building the audio source (SponsorBlock fetch can also be slow).
      if (_isStaleTransition(transitionId)) {
        logger.log(
          'Song load superseded after building audio source, aborting: ${songData['ytid']}',
        );
        return false;
      }

      if (audioSource == null) {
        logger.log('Failed to build audio source for ${songData['ytid']}');
        _lastError = 'Failed to build audio source';
        return false;
      }

      return await _setAudioSourceAndPlay(
        songData,
        audioSource,
        playback.songUrl,
        playback.isOffline,
        mediaId: mediaId,
        transitionId: transitionId,
        playWhenReady: playWhenReady,
      );
    } catch (e, stackTrace) {
      logger.log('Error playing song', error: e, stackTrace: stackTrace);
      _lastError = e.toString();
      return false;
    }
  }

  Future<_PlaybackSource?> _resolvePlaybackSource(Map songData) async {
    final id = songData['ytid'];
    if (id is String && isLocalSongId(id)) {
      final file = localFileById(id);
      if (file == null) return null;
      final source = localFileSourcePath(file);
      if (source == null || !await isLocalFileAvailable(source)) return null;
      await ensureLocalFileArtwork(file);
      songData['audioPath'] = source;
      songData['hasLocalArtwork'] = file['hasLocalArtwork'];
      return _PlaybackSource(songUrl: source, isOffline: true);
    }

    final isOffline = await _resolveOfflineAndSetPaths(songData);
    if (!isOffline && offlineMode.value) {
      logger.log(
        'Offline mode enabled and no local file found for ${songData['ytid']}',
      );
      return null;
    }

    final songUrl = await _getPlaybackUrl(songData, isOffline);

    if (songUrl == null || songUrl.isEmpty) {
      if (!isOffline) {
        logger.log('Failed to get song URL for ${songData['ytid']}');
        return null;
      }

      // If offline mode is enabled, do NOT fall back to online streams.
      // This prevents network requests while the user explicitly requested
      // offline-only operation.
      try {
        if (offlineMode.value) {
          logger.log(
            'Offline mode enabled and offline file missing for ${songData['ytid']}. Not falling back to online.',
          );
          return null;
        }
      } catch (_) {
        // If offlineMode isn't accessible, fail rather than fallback to online
        logger.log('Could not check offline mode, failing playback');
        return null;
      }

      logger.log(
        'Offline file missing for ${songData['ytid']}, switching to online',
      );

      final onlineUrl = await fetchSongStreamUrl(
        songData['ytid'],
        songData['isLive'] ?? false,
      );

      if (onlineUrl == null || onlineUrl.isEmpty) {
        logger.log('Failed to get song URL for ${songData['ytid']}');
        return null;
      }

      return _PlaybackSource(songUrl: onlineUrl, isOffline: false);
    }

    return _PlaybackSource(songUrl: songUrl, isOffline: isOffline);
  }

  Future<String?> _getPlaybackUrl(Map song, bool isOffline) async {
    if (isOffline) {
      return _getOfflineSongUrl(song);
    }

    return fetchSongStreamUrl(song['ytid'], song['isLive'] ?? false);
  }

  Future<String?> _getOfflineSongUrl(Map song) async {
    final audioPath = song['audioPath']?.toString();
    if (audioPath == null || audioPath.isEmpty) {
      logger.log('Missing audioPath for offline song: ${song['ytid']}');
      return null;
    }

    final file = File(audioPath);
    if (await file.exists()) {
      return audioPath;
    }

    logger.log('Offline audio file not found: $audioPath');

    final offlineSong = userOfflineSongs.value.firstWhere(
      (s) => s['ytid'] == song['ytid'],
      orElse: () => <String, dynamic>{},
    );

    if (offlineSong.isNotEmpty && offlineSong['audioPath'] != null) {
      final fallbackPath = offlineSong['audioPath']?.toString();
      if (fallbackPath == null || fallbackPath.isEmpty) return null;
      final fallbackFile = File(fallbackPath);
      if (await fallbackFile.exists()) {
        song['audioPath'] = fallbackPath;
        return fallbackPath;
      }
    }

    return null;
  }

  Future<bool> _setAudioSourceAndPlay(
    Map song,
    AudioSource audioSource,
    String songUrl,
    bool isOffline, {
    String? mediaId,
    bool allowOnlineRetry = true,
    int? transitionId,
    bool playWhenReady = true,
  }) async {
    try {
      // Final staleness check before we touch the audio player.
      // If another song was requested between the URL fetch and here, abort.
      if (_isStaleTransition(transitionId)) {
        return false;
      }

      // Snapshot the pre-swap playing state now: by the time we're committed
      // to this transition (below), audioPlayer.playing reflects the new
      // source, not whatever session we're about to finish.
      final wasPlayingBeforeSwap = audioPlayer.playing;

      _beginGaplessReplace();
      final loadedDuration = await audioPlayer
          .setAudioSource(audioSource)
          .timeout(_songTransitionTimeout);

      // Check once more after the async setAudioSource: a fast offline song
      // could have loaded and started playing while we were buffering/setting up.
      // If so, stop the source we just loaded and yield to the newer song.
      if (_isStaleTransition(transitionId)) {
        _beginGaplessReplace();
        unawaited(audioPlayer.stop());
        return false;
      }

      final resolvedDuration = loadedDuration ?? audioPlayer.duration;
      if (resolvedDuration != null && _playerSourceMatchesCurrentSong()) {
        _updateCurrentMediaItemWithDuration(
          resolvedDuration,
          preserveLongerKnown: _currentPlayerSourceIsClipped(),
        );
      }
      _markGaplessSourceStarted();

      // Finish the old session and start the new one as one atomic pair, only
      // after every abort path above is cleared. Finishing before the staleness
      // re-check let a stale transition kill a newer transition's session.
      // Do this before awaiting play() so Wrapped starts counting from the
      // first moments of the new track, not after the async handoff.
      listeningStatsService
        ..finishListeningSession(
          countCurrentTick: true,
          wasPlaying: wasPlayingBeforeSwap,
        )
        ..startListeningSession(
          song,
          duration: audioPlayer.duration,
          isPlaying:
              audioPlayer.playing &&
              audioPlayer.processingState == ProcessingState.ready,
        );
      final startPlayback = transitionId == null || !isDesktopPlatform
          ? playWhenReady
          : _queuePlayWhenReady;
      if (startPlayback)
        unawaited(
          audioPlayer.play().catchError((Object e, StackTrace stackTrace) {
            logger.log(
              'Error starting playback',
              error: e,
              stackTrace: stackTrace,
            );
            _lastError = e.toString();
          }),
        );
      unawaited(updateRecentlyPlayed(song['ytid'], songFallback: song));

      _updatePlaybackState();

      Future.delayed(const Duration(seconds: 2), _preloadUpcomingSongs);
      _crossfadeSuppressedSongId = null;

      return true;
    } catch (e, stackTrace) {
      if (_isStaleTransition(transitionId)) return false;
      _beginGaplessReplace();
      logger.log(
        'Error setting audio source',
        error: e,
        stackTrace: stackTrace,
      );

      if (isLocalSongId(song['ytid'])) {
        _lastError = e.toString();
        if (!await isLocalFileAvailable(songUrl) &&
            !_isStaleTransition(transitionId)) {
          onLocalFileUnavailable?.call();
        }
        return false;
      }

      if (isOffline) {
        // If offline mode is explicitly enabled, do not attempt any online
        // fallback — respect the user's offline-only preference.
        try {
          if (offlineMode.value) {
            return false;
          }
        } catch (_) {
          // If offlineMode isn't accessible, fallthrough to attempt fallback.
        }

        return _attemptOfflineFallback(
          song,
          mediaId: mediaId,
          transitionId: transitionId,
          playWhenReady: playWhenReady,
        );
      }

      if (allowOnlineRetry) {
        if (offlineMode.value) {
          _lastError = e.toString();
          return false;
        }
        return _retryPlayWithFreshUrl(
          song,
          mediaId: mediaId,
          transitionId: transitionId,
          playWhenReady: playWhenReady,
          invalidateCache: true,
        );
      }

      _lastError = e.toString();
      return false;
    }
  }

  Future<bool> _retryPlayWithFreshUrl(
    Map song, {
    String? mediaId,
    int? transitionId,
    bool playWhenReady = true,
    bool invalidateCache = false,
  }) async {
    final songId = song['ytid']?.toString();
    if (songId == null || songId.isEmpty) return false;

    if (invalidateCache) await invalidateSongStreamCache(songId);

    final freshUrl = await fetchSongStreamUrl(songId, song['isLive'] ?? false);
    if (freshUrl == null || freshUrl.isEmpty) return false;

    final freshSource = await buildAudioSource(song, freshUrl, false);
    if (freshSource == null) return false;

    return _setAudioSourceAndPlay(
      song,
      freshSource,
      freshUrl,
      false,
      mediaId: mediaId,
      allowOnlineRetry: false,
      transitionId: transitionId,
      playWhenReady: playWhenReady,
    );
  }

  Future<bool> _attemptOfflineFallback(
    Map song, {
    String? mediaId,
    int? transitionId,
    bool playWhenReady = true,
  }) async {
    if (offlineMode.value) return false;
    return _retryPlayWithFreshUrl(
      song,
      mediaId: mediaId,
      transitionId: transitionId,
      playWhenReady: playWhenReady,
    );
  }

  Future<void> playNext(Map song) async {
    await addToQueue(song, playNext: true);
  }

  Future<void> playPlaylistSong({
    Map<dynamic, dynamic>? playlist,
    required int songIndex,
    bool? shuffle,
  }) async {
    try {
      if (playlist != null && playlist['list'] != null) {
        await addPlaylistToQueue(
          List<Map>.from(playlist['list']),
          replace: true,
          startIndex: songIndex,
          shuffle: shuffle,
          gaplessGroup: albumGaplessGroup(playlist),
        );
      }
    } catch (e, stackTrace) {
      logger.log('Error playing playlist', error: e, stackTrace: stackTrace);
    }
  }

  /// Play a radio stream directly without queue management
  Future<bool> playRadioStream({
    required String id,
    required String name,
    required String streamUrl,
    required String image,
    String? genre,
  }) async {
    try {
      // Create a song-like map for the radio stream
      final radioSong = {
        'id': id,
        'ytid': id, // Use radio ID as ytid for compatibility
        'title': name,
        'artist': genre ?? 'Radio Station',
        'album': 'Live Stream',
        'highResImage': image,
        'lowResImage': image,
        'duration': null, // Radio streams are live
        'isLive': true,
      };

      _lastError = null;
      await _resetCrossfadeState();
      _beginGaplessReplace();
      final wasPlayingBeforeSwap = audioPlayer.playing;
      if (audioPlayer.playing) {
        listeningStatsService.recordListeningSessionProgress(
          wasPlaying: audioPlayer.playing,
        );
        await audioPlayer.pause();
      }

      // Update media item and queue for mini player visibility
      final mediaItem = mapToMediaItem(radioSong);
      this.mediaItem.add(mediaItem);
      queue.add([mediaItem]);

      // Build audio source from stream URL
      final audioSource = await buildAudioSource(
        radioSong,
        streamUrl,
        false, // Radio streams are always online
      );

      if (audioSource == null) {
        logger.log('Failed to build audio source for radio stream: $id');
        _lastError = 'Failed to load radio stream';
        return false;
      }

      // Play the radio stream
      await audioPlayer
          .setAudioSource(audioSource)
          .timeout(_songTransitionTimeout);

      listeningStatsService.finishListeningSession(
        countCurrentTick: true,
        wasPlaying: wasPlayingBeforeSwap,
      );

      await audioPlayer.play().catchError((Object e, StackTrace stackTrace) {
        logger.log(
          'Error starting radio playback',
          error: e,
          stackTrace: stackTrace,
        );
        _lastError = e.toString();
      });

      _updatePlaybackState();
      return true;
    } catch (e, stackTrace) {
      logger.log(
        'Error playing radio stream',
        error: e,
        stackTrace: stackTrace,
      );
      _lastError = e.toString();
      return false;
    }
  }

  Future<AudioSource?> buildAudioSource(
    Map song,
    String songUrl,
    bool isOffline,
  ) async {
    try {
      final tag = mapToMediaItem(song);

      if (isOffline) {
        final fileSource = isLocalContentUri(songUrl)
            ? AudioSource.uri(Uri.parse(songUrl), tag: tag)
            : AudioSource.file(songUrl, tag: tag);

        if (sponsorBlockSupport.value && !isLocalSongId(song['ytid'])) {
          return _applyOfflineSponsorBlock(fileSource, song['ytid']) ??
              fileSource;
        }

        return fileSource;
      }

      final uri = Uri.parse(songUrl);
      final needsClientHeaders =
          song['isLive'] != true && uri.host.endsWith('googlevideo.com');
      final audioSource = AudioSource.uri(
        uri,
        headers: needsClientHeaders
            ? streamPlaybackHeaders(song['ytid']?.toString())
            : null,
        tag: tag,
      );

      if (!sponsorBlockSupport.value) {
        return audioSource;
      }

      final spbAudioSource = await checkIfSponsorBlockIsAvailable(
        audioSource,
        song['ytid'],
      );
      return spbAudioSource ?? audioSource;
    } catch (e, stackTrace) {
      logger.log(
        'Error building audio source',
        error: e,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  AudioSource? _applyOfflineSponsorBlock(
    UriAudioSource audioSource,
    String songId,
  ) {
    final segments = getCachedSponsorBlockSegments(songId);
    if (segments != null) {
      return segments.isEmpty
          ? null
          : _buildSkippedAudioSource(audioSource, segments);
    }
    // Nothing stored yet, e.g. a song downloaded before this existed: look it
    // up now so the next playback of it skips offline too.
    if (!offlineMode.value) unawaited(cacheSponsorBlockSegments(songId));
    return null;
  }

  Future<AudioSource?> checkIfSponsorBlockIsAvailable(
    UriAudioSource audioSource,
    String songId,
  ) async {
    try {
      final segments = await getSkipSegments(songId);
      if (segments.isEmpty) return null;
      return _buildSkippedAudioSource(audioSource, segments);
    } catch (e, stackTrace) {
      logger.log(
        'Error checking sponsor block',
        error: e,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  static AudioSource? _buildSkippedAudioSource(
    UriAudioSource source,
    List<Map<String, int>> segments,
  ) {
    segments.sort((a, b) => (a['start'] ?? 0).compareTo(b['start'] ?? 0));
    final children = <AudioSource>[];
    var lastEnd = 0;
    for (final segment in segments) {
      final start = segment['start'] ?? 0;
      final end = segment['end'] ?? 0;
      if (start > lastEnd) {
        children.add(
          ClippingAudioSource(
            child: source,
            start: Duration(seconds: lastEnd),
            end: Duration(seconds: start),
            tag: source.tag,
          ),
        );
      }
      if (end > lastEnd) lastEnd = end;
    }
    children.add(
      ClippingAudioSource(
        child: source,
        start: Duration(seconds: lastEnd),
        tag: source.tag,
      ),
    );
    if (children.length == 1) return children.first;
    // ignore: deprecated_member_use
    return ConcatenatingAudioSource(children: children);
  }

  Future<void> skipToSong(int newIndex) async {
    try {
      if (newIndex < 0 || newIndex >= _queueList.length) {
        logger.log('Invalid song index: $newIndex');
        return;
      }
      if (await _tryStartSkipCrossfade(newIndex)) return;
      await _playFromQueue(newIndex);
    } catch (e, stackTrace) {
      logger.log('Error skipping to song', error: e, stackTrace: stackTrace);
    }
  }

  @override
  Future<void> skipToQueueItem(int index) => skipToSong(index);

  @override
  Future<void> skipToNext({bool playWhenReady = true}) async {
    await _skipToNextFrom(_currentQueueIndex, playWhenReady: playWhenReady);
  }

  Future<void> _skipToNextFrom(int index, {bool playWhenReady = true}) async {
    try {
      final nextIndex = index < _queueList.length - 1
          ? index + 1
          : (repeatNotifier.value == AudioServiceRepeatMode.all &&
                _queueList.isNotEmpty)
          ? 0
          : null;
      if (nextIndex != null) {
        if (playWhenReady && await _tryStartSkipCrossfade(nextIndex)) return;
        await _playFromQueue(nextIndex, playWhenReady: playWhenReady);
      } else if (playNextSongAutomatically.value &&
          _currentLoadingIndex == -1) {
        // At end of queue with auto-play enabled - trigger background fetch
        unawaited(_backgroundAddSongsToQueue());
      } else {
        if (audioPlayer.processingState != ProcessingState.completed) {
          await stop();
        }
      }

      _cleanupOldPreloadedSongs();
    } catch (e, stackTrace) {
      logger.log(
        'Error skipping to next song',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  @override
  Future<void> skipToPrevious({bool playWhenReady = true}) async {
    try {
      if (_currentQueueIndex > 0) {
        final targetIndex = _currentQueueIndex - 1;
        if (playWhenReady && await _tryStartSkipCrossfade(targetIndex)) return;
        await _playFromQueue(targetIndex, playWhenReady: playWhenReady);
      } else if (_historyList.isNotEmpty) {
        final lastSong = cloneMap(_historyList.removeAt(0));
        _queueList.insert(0, lastSong);
        _currentQueueIndex = 0;
        _currentLoadingIndex = -1;
        _currentLoadingTransitionId = -1;
        _updateQueueMediaItems();
        await _playFromQueue(0, playWhenReady: playWhenReady);
      } else if (repeatNotifier.value == AudioServiceRepeatMode.all &&
          _queueList.length > 1) {
        // The queue repeats, so previous wraps like next does.
        await _playFromQueue(
          _queueList.length - 1,
          playWhenReady: playWhenReady,
        );
      }

      _cleanupOldPreloadedSongs();
    } catch (e, stackTrace) {
      logger.log(
        'Error skipping to previous song',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> playAgain() async {
    try {
      listeningStatsService.finishListeningSession(
        countCurrentTick: true,
        wasPlaying: audioPlayer.playing,
      );
      await audioPlayer.seek(Duration.zero);
      final song = currentSong;
      if (song != null) {
        listeningStatsService.startListeningSession(
          song,
          duration: audioPlayer.duration,
          isPlaying:
              audioPlayer.playing &&
              audioPlayer.processingState == ProcessingState.ready,
        );
        unawaited(updateRecentlyPlayed(song['ytid'], songFallback: song));
      }
    } catch (e, stackTrace) {
      logger.log('Error playing again', error: e, stackTrace: stackTrace);
    }
  }

  void _enableShuffle(
    List<Map> unplayedManualSongs,
    Set<String> manualSongIds,
  ) {
    _originalQueueList
      ..clear()
      ..addAll(cloneMaps(_queueList));
    _rebuildOriginalQueueEntryIndex();

    _shuffleQueueList(unplayedManualSongs, manualSongIds);
  }

  /// Shuffles the whole queue, keeping the current song first and any
  /// unplayed manually added songs right after it.
  void _shuffleQueueList(
    List<Map> unplayedManualSongs,
    Set<String> manualSongIds,
  ) {
    final currentSong = _queueList[_currentQueueIndex];
    final shuffledQueue = shuffleQueueOrder(
      songs: _queueList,
      currentSong: currentSong,
      unplayedManualSongs: unplayedManualSongs,
      manualSongIds: manualSongIds,
      queueEntryIds: _queueEntryIds,
    );
    _queueList
      ..clear()
      ..addAll(shuffledQueue.songs);
    _currentQueueIndex = shuffledQueue.currentIndex;
    _updateQueueMediaItems();
  }

  void _disableShuffle(
    List<Map> unplayedManualSongs,
    Set<String> manualSongIds,
  ) {
    if (_originalQueueList.isEmpty ||
        _currentQueueIndex < 0 ||
        _currentQueueIndex >= _queueList.length)
      return;

    final currentSong = _queueList[_currentQueueIndex];
    final restoredQueue = restoreQueueOrder(
      originalSongs: _originalQueueList,
      currentSong: currentSong,
      unplayedManualSongs: unplayedManualSongs,
      manualSongIds: manualSongIds,
      queueEntryIds: _queueEntryIds,
    );
    _queueList
      ..clear()
      ..addAll(restoredQueue.songs);
    _currentQueueIndex = restoredQueue.currentIndex;

    _originalQueueList.clear();
    _originalQueueEntriesById.clear();
    _updateQueueMediaItems();
  }

  /// Reshuffles the queue on every call. Leaves the saved original order
  /// untouched so turning shuffle mode off still restores it.
  Future<void> shuffleQueue() async {
    try {
      if (_crossfadeActive) {
        _songTransitionCounter++;
        await _resetCrossfadeState();
      }
      if (_queueList.length < 2 ||
          _currentQueueIndex < 0 ||
          _currentQueueIndex >= _queueList.length) {
        return;
      }

      _hydrateQueueEntryIds();
      final unplayedManualSongs = _getUnplayedManualSongs();
      final manualSongIds = unplayedManualSongs
          .map(_queueEntryIds.ensureId)
          .toSet();
      _shuffleQueueList(unplayedManualSongs, manualSongIds);
      await _resyncGaplessAfterQueueChange();

      _cleanupOldPreloadedSongs();
      _preloadUpcomingSongs();
      _updatePlaybackState(force: true);
    } catch (e, stackTrace) {
      logger.log('Error shuffling queue', error: e, stackTrace: stackTrace);
    }
  }

  // Music blending (crossfade).
  //
  // The active player keeps the current song and fades it out. One extra
  // player, created for the blend only, loads the next song and fades it in.
  // When the fade ends the extra player becomes the active player and the old
  // one is stopped and disposed. At most two players exist, and only while a
  // fade runs.

  void _maybeStartEndCrossfade(Duration position) {
    if (_crossfadeActive) return;
    if (!audioPlayer.playing) return;
    if (audioPlayer.processingState != ProcessingState.ready) return;
    if (_currentLoadingIndex >= 0) return;
    if (sleepTimerEndOfSong || sleepTimerExpired) return;
    if (!crossfadeEnabled.value) return;
    if (repeatNotifier.value == AudioServiceRepeatMode.one) return;
    if (_currentQueueIndex < 0 || _currentQueueIndex >= _queueList.length) {
      return;
    }
    final currentYtid = currentSong?['ytid']?.toString();
    if (currentYtid != null && currentYtid == _crossfadeSuppressedSongId) {
      return;
    }

    int? targetIndex;
    if (_currentQueueIndex < _queueList.length - 1) {
      targetIndex = _currentQueueIndex + 1;
    } else if (repeatNotifier.value == AudioServiceRepeatMode.all &&
        _queueList.isNotEmpty) {
      targetIndex = 0;
    }
    if (targetIndex == null || targetIndex == _currentQueueIndex) return;

    final shouldBlend = shouldStartEndFade(
      blendingEnabled: crossfadeEnabled.value,
      currentSong: currentSong,
      nextSong: _queueList[targetIndex],
      trackDuration: audioPlayer.duration,
      position: position,
      fadeSeconds: crossfadeDurationSeconds.value,
    );
    if (!shouldBlend) return;
    unawaited(_startCrossfade(targetIndex: targetIndex, fromSkip: false));
  }

  Future<bool> _tryStartSkipCrossfade(int targetIndex) async {
    if (_crossfadeActive) return false;
    if (!audioPlayer.playing) return false;
    if (audioPlayer.processingState != ProcessingState.ready) return false;
    if (_currentLoadingIndex >= 0) return false;
    if (sleepTimerEndOfSong || sleepTimerExpired) return false;
    if (_queueList.length < 2) return false;
    if (_currentQueueIndex < 0 || _currentQueueIndex >= _queueList.length) {
      return false;
    }
    if (targetIndex < 0 ||
        targetIndex >= _queueList.length ||
        targetIndex == _currentQueueIndex) {
      return false;
    }

    final shouldBlend = shouldSkipWithFade(
      blendingEnabled: crossfadeEnabled.value,
      skipBlendingEnabled: crossfadeOnSkip.value,
      currentSong: currentSong,
      nextSong: _queueList[targetIndex],
    );
    if (!shouldBlend) return false;
    return _startCrossfade(targetIndex: targetIndex, fromSkip: true);
  }

  bool _crossfadeAborted(int transition) =>
      _songTransitionCounter != transition || !_crossfadeActive;

  Future<bool> _startCrossfade({
    required int targetIndex,
    required bool fromSkip,
  }) async {
    if (_crossfadeActive) return false;
    if (!_hasCurrentQueueIndex) return false;
    if (targetIndex < 0 ||
        targetIndex >= _queueList.length ||
        targetIndex == _currentQueueIndex) {
      return false;
    }
    if (!audioPlayer.playing) return false;
    if (sleepTimerEndOfSong || sleepTimerExpired) return false;

    _crossfadeActive = true;
    _gaplessGeneration++;
    _crossfadeFromSkip = fromSkip;
    _crossfadeTargetIndex = targetIndex;
    final transition = _songTransitionCounter;
    final outgoingPlayer = audioPlayer;

    try {
      final incomingSongData = cloneMap(_queueList[targetIndex]);
      final playback = await _resolvePlaybackSource(incomingSongData);
      if (playback == null) {
        await _abortCrossfadeStart(
          targetIndex: targetIndex,
          fromSkip: fromSkip,
          transition: transition,
        );
        return false;
      }
      if (_crossfadeAborted(transition)) {
        await _resetCrossfadeState();
        return false;
      }

      final audioSource = await buildAudioSource(
        incomingSongData,
        playback.songUrl,
        playback.isOffline,
      );
      if (audioSource == null) {
        await _abortCrossfadeStart(
          targetIndex: targetIndex,
          fromSkip: fromSkip,
          transition: transition,
        );
        return false;
      }
      if (_crossfadeAborted(transition)) {
        await _resetCrossfadeState();
        return false;
      }

      final (incomingPlayer, incomingEqualizer) = _createPlayer();
      _crossfadePlayer = incomingPlayer;
      _crossfadeEqualizer = incomingEqualizer;
      _crossfadeErrorSubscription = incomingPlayer.errorStream.listen(
        (error) => _handleCrossfadePlayerError(incomingPlayer, error),
      );

      await incomingPlayer
          .setAudioSource(audioSource)
          .timeout(_songTransitionTimeout);
      if (_crossfadeAborted(transition)) {
        await _resetCrossfadeState();
        return false;
      }

      final fadeLength = crossfadeLengthForPosition(
        position: outgoingPlayer.position,
        trackDuration: outgoingPlayer.duration,
        requested: crossfadeDurationFor(crossfadeDurationSeconds.value),
      );
      if (fadeLength <= Duration.zero) {
        await _abortCrossfadeStart(
          targetIndex: targetIndex,
          fromSkip: fromSkip,
          transition: transition,
        );
        return false;
      }

      _crossfadeLength = fadeLength;
      await _setPlayerVolumeSafely(incomingPlayer, 0);
      if (_crossfadeAborted(transition)) {
        await _resetCrossfadeState();
        return false;
      }

      _crossfadeStopwatch = Stopwatch()..start();
      _crossfadeRampRunning = true;
      unawaited(
        incomingPlayer.play().catchError((Object e, StackTrace stackTrace) {
          logger.log(
            'Error starting blended song',
            error: e,
            stackTrace: stackTrace,
          );
        }),
      );
      _crossfadeTimer = Timer.periodic(_crossfadeTickInterval, (_) {
        _tickCrossfade();
      });
      _updatePlaybackState(force: true);
      return true;
    } catch (e, stackTrace) {
      logger.log('Error starting crossfade', error: e, stackTrace: stackTrace);
      await _abortCrossfadeStart(
        targetIndex: targetIndex,
        fromSkip: fromSkip,
        transition: transition,
      );
      return false;
    }
  }

  Future<void> _abortCrossfadeStart({
    required int targetIndex,
    required bool fromSkip,
    required int transition,
  }) async {
    final abortedByUser =
        _songTransitionCounter != transition || !audioPlayer.playing;
    final outgoingCompleted =
        audioPlayer.processingState == ProcessingState.completed;
    await _resetCrossfadeState();
    if (abortedByUser) return;
    if (outgoingCompleted) {
      unawaited(_handleSongCompletion());
      return;
    }
    if (fromSkip) {
      unawaited(_playFromQueue(targetIndex));
      return;
    }
    // The automatic fade failed while the song still plays: let the normal
    // end-of-song hand-over take it from here instead of retrying every tick.
    _crossfadeSuppressedSongId = currentSong?['ytid']?.toString();
  }

  void _tickCrossfade() {
    if (!_crossfadeActive || !_crossfadeRampRunning || _crossfadePromoting) {
      return;
    }
    final stopwatch = _crossfadeStopwatch;
    final incoming = _crossfadePlayer;
    if (stopwatch == null || incoming == null) return;

    final progress = fadeProgress(stopwatch.elapsed, _crossfadeLength);
    final base = _baseVolume;
    unawaited(
      _setPlayerVolumeSafely(audioPlayer, fadeOutVolume(progress) * base),
    );
    unawaited(_setPlayerVolumeSafely(incoming, fadeInVolume(progress) * base));
    if (progress >= 1) {
      unawaited(_finishCrossfade());
    }
  }

  Future<void> _finishCrossfade() async {
    if (!_crossfadeActive || _crossfadePromoting) return;
    final incoming = _crossfadePlayer;
    final incomingEqualizer = _crossfadeEqualizer;
    final targetIndex = _crossfadeTargetIndex;
    final fromSkip = _crossfadeFromSkip;
    if (incoming == null ||
        targetIndex == null ||
        targetIndex < 0 ||
        targetIndex >= _queueList.length) {
      await _resetCrossfadeState();
      return;
    }

    _crossfadePromoting = true;
    _crossfadeTimer?.cancel();
    _crossfadeTimer = null;
    _crossfadeStopwatch?.stop();
    _crossfadeStopwatch = null;
    _crossfadeRampRunning = false;
    final outgoingPlayer = audioPlayer;
    final outgoingSong = currentSong;

    try {
      await _setPlayerVolumeSafely(incoming, _baseVolume);
      if (!_crossfadeActive) {
        // A pause, stop or skip cancelled the blend during the last tick.
        await _resetCrossfadeState();
        return;
      }

      final errorSubscription = _crossfadeErrorSubscription;
      _crossfadeErrorSubscription = null;
      if (errorSubscription != null) unawaited(errorSubscription.cancel());

      _songTransitionCounter++;
      _activePlayer = incoming;
      _androidEqualizer = incomingEqualizer;
      _equalizerInitialized = false;
      _currentQueueIndex = targetIndex;
      _gaplessGeneration++;
      _gaplessEntryIds
        ..clear()
        ..add(_entryIdForSong(_queueList[targetIndex]));
      _crossfadeActive = false;
      _crossfadeFromSkip = false;
      _crossfadeTargetIndex = null;
      _crossfadePlayer = null;
      _crossfadeEqualizer = null;
      _crossfadeLength = Duration.zero;
      _lastError = null;
      _crossfadeSuppressedSongId = null;

      _bindPlayerStreams();

      final newSong = _queueList[_currentQueueIndex];
      _updateQueueMediaItems();
      listeningStatsService
        ..finishListeningSession(countCurrentTick: true, wasPlaying: true)
        ..startListeningSession(
          newSong,
          duration: audioPlayer.duration,
          isPlaying: audioPlayer.playing,
        );
      if (!fromSkip && outgoingSong != null) _addToHistory(outgoingSong);
      unawaited(updateRecentlyPlayed(newSong['ytid'], songFallback: newSong));

      try {
        await outgoingPlayer.stop();
      } catch (e, stackTrace) {
        logger.log(
          'Error stopping faded song',
          error: e,
          stackTrace: stackTrace,
        );
      }
      try {
        await outgoingPlayer.dispose();
      } catch (e, stackTrace) {
        logger.log(
          'Error releasing faded player',
          error: e,
          stackTrace: stackTrace,
        );
      }

      _updatePlaybackState(force: true);
      if (isAndroidPlatform) unawaited(_ensureEqualizerConfigured(force: true));
      _scheduleGaplessLookahead();
      Future.delayed(const Duration(seconds: 2), _preloadUpcomingSongs);
      if (playNextSongAutomatically.value) {
        unawaited(_backgroundAddSongsToQueue());
      }
    } catch (e, stackTrace) {
      logger.log('Error finishing crossfade', error: e, stackTrace: stackTrace);
    } finally {
      _crossfadePromoting = false;
    }
  }

  void _handleCrossfadePlayerError(AudioPlayer failedPlayer, Object error) {
    if (!_crossfadeActive || _crossfadePromoting) return;
    if (!identical(failedPlayer, _crossfadePlayer)) return;
    final targetIndex = _crossfadeTargetIndex;
    final fromSkip = _crossfadeFromSkip;
    final transition = _songTransitionCounter;
    logger.log('Blended song failed', error: error);
    unawaited(() async {
      await _resetCrossfadeState();
      if (_songTransitionCounter != transition || !audioPlayer.playing) return;
      if (audioPlayer.processingState == ProcessingState.completed) {
        unawaited(_handleSongCompletion());
      } else if (fromSkip && targetIndex != null) {
        unawaited(_playFromQueue(targetIndex));
      } else {
        _crossfadeSuppressedSongId = currentSong?['ytid']?.toString();
      }
    }());
  }

  Future<void> _resetCrossfadeState({bool restoreVolume = true}) async {
    final wasRamping = _crossfadeRampRunning;
    final timer = _crossfadeTimer;
    _crossfadeTimer = null;
    timer?.cancel();
    _crossfadeStopwatch?.stop();
    _crossfadeStopwatch = null;
    _crossfadeActive = false;
    _crossfadeRampRunning = false;
    _crossfadeFromSkip = false;
    _crossfadeTargetIndex = null;
    _crossfadeLength = Duration.zero;
    final incoming = _crossfadePlayer;
    _crossfadePlayer = null;
    _crossfadeEqualizer = null;
    final errorSubscription = _crossfadeErrorSubscription;
    _crossfadeErrorSubscription = null;
    if (errorSubscription != null) unawaited(errorSubscription.cancel());

    if (restoreVolume && wasRamping) {
      await _setPlayerVolumeSafely(audioPlayer, _baseVolume);
    }
    if (incoming != null) {
      try {
        await incoming.stop();
      } catch (e, stackTrace) {
        logger.log(
          'Error stopping cancelled blend',
          error: e,
          stackTrace: stackTrace,
        );
      }
      try {
        await incoming.dispose();
      } catch (e, stackTrace) {
        logger.log(
          'Error releasing cancelled blend',
          error: e,
          stackTrace: stackTrace,
        );
      }
    }
  }

  Future<void> _setPlayerVolumeSafely(AudioPlayer player, double value) async {
    try {
      await player.setVolume(value);
    } catch (e, stackTrace) {
      logger.log(
        'Error setting player volume',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  @override
  Future<void> setShuffleMode(AudioServiceShuffleMode shuffleMode) async {
    try {
      final shuffleEnabled = shuffleMode != AudioServiceShuffleMode.none;
      final wasShuffled = shuffleNotifier.value;

      shuffleNotifier.value = shuffleEnabled;
      unawaited(Hive.box('settings').put('shuffleEnabled', shuffleEnabled));
      // Shuffle is applied to the queue list; the player playlist must stay
      // in queue order for gapless album tracks.
      await audioPlayer.setShuffleModeEnabled(false);

      if (_queueList.isEmpty) return;

      // Can't shuffle if current queue index is invalid
      if (!_hasCurrentQueueIndex) return;

      if (shuffleEnabled != wasShuffled) {
        _hydrateQueueEntryIds();
        final (unplayedManualSongs, manualSongIds) = _getManualSongData();

        if (shuffleEnabled) {
          _enableShuffle(unplayedManualSongs, manualSongIds);
        } else {
          _disableShuffle(unplayedManualSongs, manualSongIds);
        }
        await _resyncGaplessAfterQueueChange();
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error setting shuffle mode',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  (List<Map>, Set<String>) _getManualSongData() {
    final unplayedManualSongs = _getUnplayedManualSongs();
    final manualSongIds = unplayedManualSongs
        .map(_queueEntryIds.ensureId)
        .toSet();
    return (unplayedManualSongs, manualSongIds);
  }

  @override
  Future<void> setRepeatMode(AudioServiceRepeatMode repeatMode) async {
    try {
      repeatNotifier.value = repeatMode;
      unawaited(Hive.box('settings').put('repeatMode', repeatMode.index));

      // Always set loop mode to off - we handle all repeating through _handleSongCompletion
      // This ensures ProcessingState.completed is always fired for proper song transitions
      await audioPlayer.setLoopMode(LoopMode.off);
      if (repeatMode == AudioServiceRepeatMode.one) {
        // Repeat one must stop at the end of this song, so the playlist may
        // only hold this song.
        await _trimGaplessLookahead();
      } else {
        _scheduleGaplessLookahead();
      }
    } catch (e, stackTrace) {
      logger.log('Error setting repeat mode', error: e, stackTrace: stackTrace);
    }
  }

  Future<void> setSleepTimer(Duration duration) async {
    try {
      _sleepTimer?.cancel();
      sleepTimerExpired = false;
      sleepTimerNotifier.value = duration;

      _sleepTimer = Timer(duration, () async {
        sleepTimerExpired = true;
        await stop();
        sleepTimerNotifier.value = null;
      });
    } catch (e, stackTrace) {
      logger.log('Error setting sleep timer', error: e, stackTrace: stackTrace);
    }
  }

  void cancelSleepTimer() {
    try {
      _sleepTimer?.cancel();
      _sleepTimer = null;
      sleepTimerExpired = false;
      sleepTimerEndOfSong = false;
      sleepTimerNotifier.value = Duration.zero;
      _scheduleGaplessLookahead();
    } catch (e, stackTrace) {
      logger.log(
        'Error canceling sleep timer',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> setSleepTimerEndOfSong() async {
    try {
      _sleepTimer?.cancel();
      sleepTimerExpired = false;
      sleepTimerEndOfSong = true;
      sleepTimerNotifier.value = const Duration(milliseconds: -1);
      // Stop at the end of this song, not after appended album tracks.
      await _trimGaplessLookahead();
    } catch (e, stackTrace) {
      logger.log(
        'Error setting sleep timer end of song',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  @override
  Future<void> customAction(String name, [Map<String, dynamic>? extras]) async {
    try {
      switch (name) {
        case 'clearQueue':
          clearQueue();
          break;
        case 'addToQueue':
          if (extras?['song'] != null) {
            await addToQueue(
              extras!['song'] as Map,
              playNext: extras['playNext'] ?? false,
            );
          }
          break;
        case 'removeFromQueue':
          if (extras?['index'] != null) {
            await removeFromQueue(extras!['index'] as int);
          }
          break;
        case 'reorderQueue':
          if (extras?['oldIndex'] != null && extras?['newIndex'] != null) {
            await reorderQueue(
              extras!['oldIndex'] as int,
              extras['newIndex'] as int,
            );
          }
          break;
        default:
          await super.customAction(name, extras);
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error in customAction: $name',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }
}

class _PlaybackSource {
  const _PlaybackSource({required this.songUrl, required this.isOffline});

  final String songUrl;
  final bool isOffline;
}
