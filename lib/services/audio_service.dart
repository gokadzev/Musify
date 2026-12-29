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
import 'dart:ui' show Locale;

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:hive_ce/hive_ce.dart';
import 'package:just_audio/just_audio.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/main.dart';
import 'package:musify/models/position_data.dart';
import 'package:musify/services/audio_service_android_auto.dart';
import 'package:musify/services/common_services.dart';
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/listening_stats_service.dart';
import 'package:musify/services/local_files_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/utilities/map_utils.dart';
import 'package:musify/utilities/media_duration.dart';
import 'package:musify/utilities/mediaitem.dart';
import 'package:musify/utilities/platform_utils.dart';
import 'package:musify/utilities/queue_entry_utils.dart';
import 'package:musify/utilities/repeat_mode_utils.dart';
import 'package:rxdart/rxdart.dart';

class MusifyAudioHandler extends BaseAudioHandler implements AndroidAutoHost {
  MusifyAudioHandler() {
    final androidEqualizer = isAndroidPlatform ? AndroidEqualizer() : null;
    _androidEqualizer = androidEqualizer;
    audioPlayer = AudioPlayer(
      handleInterruptions: isMobilePlatform,
      handleAudioSessionActivation: isMobilePlatform,
      audioPipeline: androidEqualizer == null
          ? null
          : AudioPipeline(androidAudioEffects: [androidEqualizer]),
      audioLoadConfiguration: const AudioLoadConfiguration(
        androidLoadControl: AndroidLoadControl(
          maxBufferDuration: Duration(seconds: 60),
          bufferForPlaybackDuration: Duration(milliseconds: 500),
          bufferForPlaybackAfterRebufferDuration: Duration(seconds: 3),
        ),
      ),
    );

    _androidAutoBrowser = AndroidAutoBrowser(this);
    _setupEventSubscriptions();
    // Controllers outside the app (Android Auto, car head units, watches)
    // only learn the modes from the playback state, whichever way they change.
    shuffleNotifier.addListener(_publishPlaybackModes);
    repeatNotifier.addListener(_publishPlaybackModes);
    userLikedSongsList.addListener(_publishPlaybackModes);
    if (isAndroidPlatform) {
      _androidAutoBrowser.setupMediaBrowserSubscriptions();
    }
    _updatePlaybackState();

    if (isAndroidPlatform) {
      audioPlayer.setAndroidAudioAttributes(
        const AndroidAudioAttributes(
          contentType: AndroidAudioContentType.music,
          usage: AndroidAudioUsage.media,
        ),
      );
    }

    _initialize();
  }

  // Player and service collaborators.
  late final AndroidEqualizer? _androidEqualizer;
  late final AudioPlayer audioPlayer;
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

  // Queue shape at load start: cleared mid-load is not alone from the start.
  ({int transitionId, String entryId, bool hadAnotherEntry})?
  _loadingQueueShape;

  // Playback transition and state-update coordination.
  bool _isUpdatingState = false;
  bool _pendingPlaybackStateUpdate = false;
  bool _pendingForcedPlaybackStateUpdate = false;
  int _songTransitionCounter = 0;
  int _loadingPlaybackIntentTransition = -1;
  bool _loadingPlayWhenReady = true;
  // Latest playback choice, the choice the loading song belongs to,
  // and whether that choice is still reserved (shared song, radio).
  int _playbackRequest = 0;
  int _loadingPlaybackRequest = 0;
  bool _requestPending = false;
  // The play/pause choice a reserve found: a failed one restores it.
  bool _playBeforeReserve = true;
  // Latest play/pause choice: a failed load stops the player, hiding it.
  bool _queuePlayWhenReady = true;
  // A failed song's advance is in its delay: play/pause still decide it.
  bool _errorAdvancePending = false;
  // The current song failed: it waits paused, and Play loads it again.
  bool _failedSongWaitingForPlay = false;
  // A song ended and its automatic advance has not landed yet: a
  // manual choice retires it instead of queueing behind its load.
  bool _completionEventPending = false;
  int _completionGeneration = 0;
  String? _completionEndedEntryId;
  // True only while _handleSongCompletion makes its call: that call
  // is the ended song's own advance, every other one is manual.
  bool _advancingByItself = false;
  String? _lastError;
  void Function()? onLocalFileUnavailable;
  int _consecutiveErrors = 0;

  bool get _waitingForPlayAfterFailure => _failedSongWaitingForPlay;

  // Timers and sleep-timer state.
  Timer? _sleepTimer;
  Timer? _debounceTimer;
  bool sleepTimerExpired = false;
  bool sleepTimerEndOfSong = false;

  // Background stream preload state; the generation moves on every reset.
  int _preloadGeneration = 0;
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

  // Derived player streams.
  late final Stream<PositionData> _positionDataStream =
      Rx.combineLatest3<Duration, Duration, Duration?, PositionData>(
        audioPlayer.positionStream,
        audioPlayer.bufferedPositionStream,
        audioPlayer.durationStream,
        (position, bufferedPosition, duration) => _waitingForPlayAfterFailure
            ? PositionData(
                Duration.zero,
                Duration.zero,
                mediaItem.valueOrNull?.duration ?? Duration.zero,
              )
            : PositionData(
                position,
                bufferedPosition,
                duration ?? Duration.zero,
              ),
      ).distinct((prev, curr) {
        return (prev.position - curr.position).abs() < _positionDataThreshold &&
            prev.duration == curr.duration &&
            (prev.bufferedPosition - curr.bufferedPosition).abs() <
                _positionDataThreshold;
      }).asBroadcastStream();

  Stream<PositionData> get positionDataStream => _positionDataStream;

  Stream<double> get volumeStream => audioPlayer.volumeStream;
  double get volume => audioPlayer.volume;

  /// Current snapshot, for listeners that subscribe while paused and would
  /// otherwise see nothing until the next position event.
  PositionData get currentPositionData => _waitingForPlayAfterFailure
      ? PositionData(
          Duration.zero,
          Duration.zero,
          mediaItem.valueOrNull?.duration ?? Duration.zero,
        )
      : PositionData(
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

  // Outside-queue songs keep their existing stats session on resume.
  Map? get _songForStats {
    final tag = audioPlayer.sequenceState.currentSource?.tag;
    if (tag is MediaItem && tag.extras?['isRadio'] == true) return null;
    return _playerSourceMatchesCurrentSong() ? currentSong : null;
  }

  Map? get _playingSongForStats {
    final tag = audioPlayer.sequenceState.currentSource?.tag;
    if (tag is! MediaItem || tag.extras?['isRadio'] == true) return null;
    return _playerSourceMatchesCurrentSong()
        ? currentSong
        : mediaItemToMap(tag);
  }

  bool get hasNext =>
      _hasCurrentQueueIndex && _currentQueueIndex < _queueList.length - 1;

  bool get shouldContinuePlayback =>
      _currentLoadingIndex >= 0 || _errorAdvancePending
      ? _queuePlayWhenReady
      : audioPlayer.playing;

  bool get _wrapsToLastSong =>
      repeatNotifier.value == AudioServiceRepeatMode.all &&
      _queueList.length > 1;

  bool get hasPrevious =>
      _currentQueueIndex > 0 || _historyList.isNotEmpty || _wrapsToLastSong;

  bool get canSkipToNext =>
      _hasCurrentQueueIndex &&
      (hasNext ||
          repeatNotifier.value == AudioServiceRepeatMode.all ||
          (playNextSongAutomatically.value &&
              audioPlayer.playing &&
              !offlineMode.value &&
              repeatNotifier.value == AudioServiceRepeatMode.none &&
              _currentLoadingIndex == -1));

  static const _likeAction = 'toggleLike';
  static const _shuffleAction = 'toggleShuffle';
  static const _repeatAction = 'cycleRepeat';

  AudioServiceShuffleMode get _shuffleMode => shuffleNotifier.value
      ? AudioServiceShuffleMode.all
      : AudioServiceShuffleMode.none;

  void _publishPlaybackModes() => _updatePlaybackState(force: true);

  AppLocalizations get _l10n {
    try {
      return lookupAppLocalizations(languageSetting);
    } catch (_) {
      return lookupAppLocalizations(const Locale('en'));
    }
  }

  List<MediaControl> _controls(bool playing) {
    final hasMultipleTracks = _queueList.length > 1;

    return [
      if (hasMultipleTracks)
        MediaControl.skipToPrevious
      else
        MediaControl.rewind,
      if (playing) MediaControl.pause else MediaControl.play,
      if (hasMultipleTracks)
        MediaControl.skipToNext
      else
        MediaControl.fastForward,
      ..._customControls(),
      // Last, so the notification's free slots go to like and shuffle as in
      // other music players. Android Auto still offers it.
      MediaControl.stop,
    ];
  }

  /// Like, shuffle and repeat as media-session custom actions. Android Auto
  /// can surface them directly; notification UI may show only a subset.
  List<MediaControl> _customControls() {
    final l10n = _l10n;
    final ytid = _likeableYtid;
    final repeatMode = repeatNotifier.value;
    return [
      if (ytid != null && isSongAlreadyLiked(ytid))
        MediaControl.custom(
          androidIcon: 'drawable/media_action_liked',
          label: l10n.removeFromLikedSongs,
          name: _likeAction,
        )
      else if (ytid != null)
        MediaControl.custom(
          androidIcon: 'drawable/media_action_like',
          label: l10n.addToLikedSongs,
          name: _likeAction,
        ),
      MediaControl.custom(
        androidIcon: shuffleNotifier.value
            ? 'drawable/media_action_shuffle_on'
            : 'drawable/media_action_shuffle',
        label: l10n.shuffle,
        name: _shuffleAction,
      ),
      MediaControl.custom(
        androidIcon: switch (repeatMode) {
          AudioServiceRepeatMode.one => 'drawable/media_action_repeat_one',
          AudioServiceRepeatMode.none => 'drawable/media_action_repeat',
          _ => 'drawable/media_action_repeat_on',
        },
        label: l10n.repeat,
        name: _repeatAction,
      ),
    ];
  }

  /// The song on display, which is not always the queue's current song (a
  /// radio station plays outside the queue). A live stream cannot be liked.
  String? get _likeableYtid {
    final item = mediaItem.valueOrNull;
    if (item == null || item.extras?['isLive'] == true) return null;
    final ytid = item.extras?['ytid']?.toString();
    return ytid == null || ytid.isEmpty ? null : ytid;
  }

  Future<void> _toggleCurrentSongLike() async {
    final ytid = _likeableYtid;
    if (ytid == null) return;
    final song = currentSong;
    await updateSongLikeStatus(
      ytid,
      !isSongAlreadyLiked(ytid),
      songData: song != null && song['ytid']?.toString() == ytid
          ? song
          : mediaItemToMap(mediaItem.value!),
    );
  }

  /// Same order as the repeat button of the now playing screen.
  Future<void> _cycleRepeatMode() => setRepeatMode(
    nextRepeatMode(repeatNotifier.value, queueLength: _queueList.length),
  );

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

  void _setupEventSubscriptions() {
    audioPlayer.playbackEventStream
        .throttleTime(const Duration(milliseconds: 100))
        .listen(
          (event) {
            _updatePlaybackState();
          },
          onError: (error, stackTrace) {
            _logStreamError('Playback event stream error', error, stackTrace);
          },
        );

    audioPlayer.processingStateStream.distinct().listen(
      _handleProcessingStateChange,
      onError: (error, stackTrace) {
        _logStreamError('Processing state stream error', error, stackTrace);
      },
    );

    audioPlayer.durationStream.listen(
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
      },
      onError: (error, stackTrace) {
        _logStreamError('Duration stream error', error, stackTrace);
      },
    );

    audioPlayer.playerStateStream.distinct().listen(
      (state) {
        listeningStatsService.handlePlayerStateForListeningStats(
          state,
          currentSong: _songForStats,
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
    );

    Rx.combineLatest2(
          audioPlayer.currentIndexStream.distinct(),
          audioPlayer.sequenceStateStream.distinct(),
          (index, sequence) => {'index': index, 'sequence': sequence},
        )
        .throttleTime(const Duration(milliseconds: 100))
        .listen(
          (_) => _debouncedStateUpdate(),
          onError: (error, stackTrace) {
            _logStreamError('Current index stream error', error, stackTrace);
          },
        );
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
      // The player reports the current SponsorBlock clip's length: a
      // clip that runs to the end of the song proves the whole length
      // from its start, an earlier clip only its own end.
      var reported = duration;
      final source = audioPlayer.sequenceState.currentSource;
      if (source is ClippingAudioSource) {
        final clipEnd =
            source.end ?? (source.start ?? Duration.zero) + duration;
        if (clipEnd > reported) reported = clipEnd;
      }
      stableDuration = preferStableMediaDuration(
        stableDuration,
        reported,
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
      currentSong: _playingSongForStats,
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

      // Never the player's shuffle: it would shuffle one song's clips.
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
      final playerProcessingState = audioPlayer.processingState;
      // While loading, publish the load's intention, not the old song.
      final loadingQueueSong = _currentLoadingIndex >= 0;
      // A failed song publishes paused and ready, never idle.
      final waitingForPlay = !loadingQueueSong && _waitingForPlayAfterFailure;
      final currentPosition = loadingQueueSong || waitingForPlay
          ? Duration.zero
          : audioPlayer.position;
      final isPlaying = loadingQueueSong
          ? _queuePlayWhenReady
          : !waitingForPlay &&
                audioPlayer.playing &&
                playerProcessingState != ProcessingState.completed;
      final currentState = playbackState.valueOrNull;
      final newProcessingState = loadingQueueSong
          ? AudioProcessingState.loading
          : waitingForPlay
          ? AudioProcessingState.ready
          : _processingStateMap[playerProcessingState] ??
                AudioProcessingState.idle;
      final bufferedPosition = loadingQueueSong
          ? Duration.zero
          : waitingForPlay
          ? currentPosition
          : audioPlayer.bufferedPosition;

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
            androidCompactActionIndices: const [0, 1, 2],
            repeatMode: repeatNotifier.value,
            shuffleMode: _shuffleMode,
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

  /// The advance is done, landed or replaced; the next end is new.
  void _retireCompletionAdvance() {
    _completionEventPending = false;
    _completionEndedEntryId = null;
    _completionGeneration++;
  }

  /// Applies the latest play/pause choice to the player as it stands.
  void _applyPlayWhenReady() {
    final future = _queuePlayWhenReady
        ? audioPlayer.play()
        : audioPlayer.pause();
    unawaited(
      future.catchError((Object e, StackTrace stackTrace) {
        logger.log(
          'Error applying play/pause choice',
          error: e,
          stackTrace: stackTrace,
        );
      }),
    );
  }

  void _setPlaybackChoice(bool playWhenReady) {
    _queuePlayWhenReady = playWhenReady;
    if (_currentLoadingTransitionId >= 0) {
      _loadingPlaybackIntentTransition = _currentLoadingTransitionId;
      _loadingPlayWhenReady = playWhenReady;
    }
  }

  void _handleProcessingStateChange(ProcessingState state) {
    try {
      if (state == ProcessingState.completed) {
        // A load already in flight is a choice that replaced this end.
        if (_currentLoadingIndex >= 0) return;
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
          _completionEndedEntryId = currentSong == null
              ? null
              : _queueEntryIds.ensureId(currentSong!);
          final generation = ++_completionGeneration;

          Future.microtask(() async {
            try {
              if (!sleepTimerExpired &&
                  generation == _completionGeneration &&
                  _completionEventPending) {
                await _handleSongCompletion();
              }
            } finally {
              // Only this end's handler clears its flags.
              if (generation == _completionGeneration) {
                _completionEventPending = false;
                _completionEndedEntryId = null;
              }
            }
          });
        }
      } else if (state == ProcessingState.ready) {
        _retireCompletionAdvance();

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
      unawaited(_stop());
      return;
    }

    final retryIndex = failedIndex ?? _currentQueueIndex;
    if (_canRetryPlayback(retryIndex)) {
      final transition = _songTransitionCounter;
      // The queue may be rebuilt in the delay: follow entries, not places.
      final entry = retryIndex >= 0 && retryIndex < _queueList.length
          ? _queueEntryIds.ensureId(_queueList[retryIndex])
          : null;
      final currentEntry = currentSong == null
          ? null
          : _queueEntryIds.ensureId(currentSong!);
      final loadShape = _loadingQueueShape;
      final hadAnotherEntry =
          _queueList.length > 1 ||
          (loadShape != null &&
              loadShape.transitionId == _currentLoadingTransitionId &&
              loadShape.entryId == entry &&
              loadShape.hadAnotherEntry);
      _errorAdvancePending = true;
      Future.delayed(_errorRetryDelay, () {
        // A newer transition owns the pending flag now.
        if (_songTransitionCounter != transition) return;
        _errorAdvancePending = false;
        final index = _queueIndexOfEntry(entry);
        // Cleared to the failed song alone, repeat all would only replay it.
        if (index != -1 &&
            (!hadAnotherEntry || _queueList.length > 1) &&
            _queueIndexOfEntry(currentEntry) == _currentQueueIndex &&
            _canRetryPlayback(index)) {
          // Read the choice at landing time, not at failure time.
          _skipToNextFrom(index, playWhenReady: _queuePlayWhenReady);
        }
      });
    } else {
      _lastError = null;
    }
  }

  Future<void> _handleSongCompletion() async {
    try {
      if (_hasCurrentQueueIndex && _playerSourceMatchesCurrentSong()) {
        _addToHistory(_queueList[_currentQueueIndex]);
      }

      // The flag stands only for the call itself, which starts its
      // transition before it first waits, so a choice made while
      // that load is out is manual and replaces the advance. A
      // pause that landed before it was processed still wins. The
      // advance itself is not a new choice: a reserve still holds it.
      _advancingByItself = true;
      final advance = repeatNotifier.value == AudioServiceRepeatMode.one
          ? playAgain()
          : skipToNext(playWhenReady: _queuePlayWhenReady);
      _advancingByItself = false;
      await advance;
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
        beginPlaybackRequest();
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
  }) async {
    if (replace || startIndex != null) beginPlaybackRequest();
    try {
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
          // Never the player's shuffle: it would shuffle one song's clips.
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

      for (var i = 0; i < songs.length; i++) {
        final song = songs[i];
        if (song['ytid'] != null && song['ytid'].toString().isNotEmpty) {
          final queueSong = _queueEntryIds.createSong(song);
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
          beginPlaybackRequest();
          await _playFromQueue(_currentQueueIndex);
        }
      }

      _hydrateQueueEntryIds();
      _updateQueueMediaItems();
    } catch (e, stackTrace) {
      logger.log('Error removing from queue', error: e, stackTrace: stackTrace);
    }
  }

  int _queueIndexOfEntry(String? entryId) => entryId == null
      ? -1
      : _queueList.indexWhere(
          (song) => _queueEntryIds.ensureId(song) == entryId,
        );

  String? get _loadingEntryId =>
      _currentLoadingIndex >= 0 && _currentLoadingIndex < _queueList.length
      ? _queueEntryIds.ensureId(_queueList[_currentLoadingIndex])
      : null;

  // After a rebuild, the loading index follows its entry or leaves with it.
  void _followLoadingEntry(String? entryId) {
    if (entryId == null) return;
    final index = _queueIndexOfEntry(entryId);
    if (index == -1) {
      _currentLoadingIndex = -1;
      _currentLoadingTransitionId = -1;
    } else {
      _currentLoadingIndex = index;
    }
  }

  int _failedIndexOf(String entryId) {
    final index = _queueIndexOfEntry(entryId);
    return index == -1 ? _currentQueueIndex : index;
  }

  void _moveQueueEntry(int oldIndex, int newIndex) {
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
      final currentSong = _hasCurrentQueueIndex
          ? cloneMap(_queueList[_currentQueueIndex])
          : null;
      final loadingEntryId = _loadingEntryId;

      _queueList.clear();
      _originalQueueList.clear();
      _originalQueueEntriesById.clear();

      if (currentSong != null) {
        _queueList.add(currentSong);
        _originalQueueList.add(cloneMap(currentSong));
        _rebuildOriginalQueueEntryIndex();
      }

      _currentQueueIndex = currentSong != null ? 0 : -1;
      // The kept song keeps its load; any other load left with its song.
      if (loadingEntryId != null) {
        _followLoadingEntry(loadingEntryId);
      } else {
        _currentLoadingIndex = -1;
        _currentLoadingTransitionId = -1;
      }
      _resetPreloadingState();
      _hydrateQueueEntryIds();
      _updateQueueMediaItems();
      _updatePlaybackState();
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

      // The controls are the load's own intention, kept by play()/pause().
      playbackState.add(
        PlaybackState(
          controls: _controls(_queuePlayWhenReady),
          systemActions: const {
            MediaAction.seek,
            MediaAction.seekForward,
            MediaAction.seekBackward,
          },
          androidCompactActionIndices: const [0, 1, 2],
          repeatMode: repeatNotifier.value,
          shuffleMode: _shuffleMode,
          processingState: AudioProcessingState.loading,
          playing: _queuePlayWhenReady,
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

    // Asking again for the loading song starts no second load, but
    // it is a choice: tapping it after a pause lands it playing.
    if (_currentLoadingIndex == index) {
      if (!_advancingByItself) {
        _retireCompletionAdvance();
        _setPlaybackChoice(playWhenReady);
        // The source may already have swapped in past that check.
        if (index == _currentQueueIndex && _playerSourceMatchesCurrentSong()) {
          _applyPlayWhenReady();
        }
        _updatePlaybackState();
      }
      return;
    }

    // Any other load replaces a pending advance, however slow its
    // load is; the transition counter aborts the replaced load.
    if (!_advancingByItself) _retireCompletionAdvance();

    // Start new transition
    _errorAdvancePending = false;
    _songTransitionCounter++;
    final currentTransitionId = _songTransitionCounter;
    _currentLoadingIndex = index;
    _currentLoadingTransitionId = currentTransitionId;
    // Reserved: an automatic advance keeps the ended song's request
    // and lands paused. Manual choices cleared the reserve already.
    if (!_requestPending) _loadingPlaybackRequest = _playbackRequest;
    _setPlaybackChoice(playWhenReady);
    _loadingPlaybackIntentTransition = currentTransitionId;
    _loadingPlayWhenReady = playWhenReady;
    // The queue may be rebuilt while this loads: read places back by entry.
    final entryId = _queueEntryIds.ensureId(_queueList[index]);
    _loadingQueueShape = (
      transitionId: currentTransitionId,
      entryId: entryId,
      hadAnotherEntry: _queueList.length > 1,
    );
    _failedSongWaitingForPlay = false;

    try {
      _currentQueueIndex = index;

      final currentSong = _queueList[_currentQueueIndex];
      final currentMediaItem = _getMediaItemForQueue(currentSong);
      final uniqueId = currentMediaItem.id;

      await Future.microtask(() {
        if (!_isStaleTransition(currentTransitionId)) {
          mediaItem.add(currentMediaItem);
        }
      });
      if (_isStaleTransition(currentTransitionId)) return;

      // The queue may have been cleared or shuffled in that window:
      // the song captured above is the one loading, wherever it sits
      // now, not whatever the old index points at.
      final queueIndex = _queueIndexOfEntry(entryId);
      if (queueIndex != -1) _currentQueueIndex = queueIndex;

      _emitOptimisticLoadingState(
        queueIndex: _currentQueueIndex,
        mediaId: uniqueId,
      );

      final success = await playSong(
        currentSong,
        mediaId: uniqueId,
        transitionId: currentTransitionId,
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
          // The failed song stays current, wherever a rebuild put it.
          _currentQueueIndex = _failedIndexOf(entryId);
          _handlePlaybackError(failedIndex: _currentQueueIndex);
          _abandonFailedLoad();
        }
      }
    } catch (e, stackTrace) {
      logger.log('Error playing from queue', error: e, stackTrace: stackTrace);
      if (!_isStaleTransition(currentTransitionId)) {
        _currentQueueIndex = _failedIndexOf(entryId);
        _handlePlaybackError(failedIndex: _currentQueueIndex);
        _abandonFailedLoad();
      }
    } finally {
      // Only reset if this is still the transition that started it
      if (currentTransitionId == _currentLoadingTransitionId) {
        _currentLoadingIndex = -1;
        _currentLoadingTransitionId = -1;
        _loadingQueueShape = null;
        // Publish where the load landed now that it clears.
        _updatePlaybackState();
      }
    }
  }

  /// Stop the previous song so Play retries the failed current one.
  void _abandonFailedLoad() {
    // At the error cap the handler above stopped the session instead.
    _failedSongWaitingForPlay = _consecutiveErrors < _maxConsecutiveErrors;
    // Left set, the stop below would report the same failure again.
    _lastError = null;
    unawaited(
      audioPlayer.stop().catchError((Object error, StackTrace stackTrace) {
        logger.log(
          'Error stopping after a failed load',
          error: error,
          stackTrace: stackTrace,
        );
      }),
    );
    _updatePlaybackState(force: true);
  }

  void _preloadUpcomingSongs() {
    // Don't attempt to preload while offline mode is enabled or no current song
    if (offlineMode.value || _currentQueueIndex < 0) return;

    final generation = _preloadGeneration;
    Future.microtask(() async {
      if (generation != _preloadGeneration) return;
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

        await _preloadSongsSequentially(songsToPreload, generation);
      } catch (e, stackTrace) {
        logger.log(
          'Error in _preloadUpcomingSongs',
          error: e,
          stackTrace: stackTrace,
        );
      }
    });
  }

  Future<void> _preloadSongsSequentially(
    List<Map> songsToPreload,
    int generation,
  ) async {
    for (final song in songsToPreload) {
      while (_activePreloadCount >= _maxConcurrentPreloads) {
        await Future.delayed(const Duration(milliseconds: 100));
        // The queue these songs came from was left behind while waiting.
        if (generation != _preloadGeneration) return;
      }
      if (generation != _preloadGeneration) return;

      final ytid = song['ytid'];
      if (ytid == null || _preloadingYtIds.contains(ytid)) {
        continue;
      }

      unawaited(_preloadSingleSongControlled(song, generation));
    }
  }

  Future<void> _preloadSingleSongControlled(
    Map nextSong,
    int generation,
  ) async {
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
        // Stream resolution handles caching, freshness checks, and validation.
        final stream = await fetchSongStream(ytid, nextSong['isLive'] ?? false)
            .timeout(
              const Duration(seconds: 8),
              onTimeout: () {
                logger.log('Preload timeout for song $ytid');
                return null;
              },
            );
        preloadUrl = stream?.url;
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error preloading song $ytid',
        error: e,
        stackTrace: stackTrace,
      );
    } finally {
      // Reset while this ran: the counter and marks belong to the new queue.
      if (generation == _preloadGeneration) {
        _preloadingYtIds.remove(ytid);
        if (_activePreloadCount > 0) {
          _activePreloadCount--;
        }
        if (preloadUrl != null && preloadUrl.isNotEmpty) {
          _preloadedYtIds.add(ytid);
        }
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
        androidCompactActionIndices: const [0, 1, 2],
        repeatMode: repeatNotifier.value,
        shuffleMode: _shuffleMode,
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
    _setPlaybackChoice(true);
    // A load in flight lands by this choice; the source still in
    // the player is the song being replaced, not this one.
    if (_currentLoadingIndex >= 0) {
      if (_playerSourceMatchesCurrentSong()) _applyPlayWhenReady();
      _updatePlaybackState();
      return;
    }
    try {
      if (_waitingForPlayAfterFailure && _hasCurrentQueueIndex) {
        beginPlaybackRequest();
        // Play loads the failed song again, not the previous one.
        _failedSongWaitingForPlay = false;
        await _playFromQueue(_currentQueueIndex);
        return;
      }
      if (audioPlayer.audioSource == null) {
        final recentSong = latestResumableSong();
        if (recentSong != null) {
          await playResumableSong(recentSong);
          return;
        }
      }
      if (audioPlayer.processingState == ProcessingState.completed) {
        // Play at the end restarts the song; play() alone starts nothing.
        await playAgain();
        // A pause during the seek recorded its choice: it wins.
        if (!_queuePlayWhenReady) return;
        _updatePlaybackState(force: true);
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
      if (audioPlayer.processingState == ProcessingState.ready) {
        listeningStatsService.resumeListeningSession(
          currentSong: _songForStats,
        );
      }
    } catch (e, stackTrace) {
      logger.log('Error in play()', error: e, stackTrace: stackTrace);
      _lastError = e.toString();
    }
  }

  @override
  Future<void> pause() async {
    // Recorded even idle: an error advance or replay seek reads it.
    _setPlaybackChoice(false);
    if (_currentLoadingIndex >= 0) _updatePlaybackState();
    try {
      listeningStatsService.recordListeningSessionProgress(
        wasPlaying: audioPlayer.playing,
      );
      unawaited(listeningStatsService.flush());
      await audioPlayer.pause();
    } catch (e, stackTrace) {
      logger.log('Error in pause()', error: e, stackTrace: stackTrace);
    }
  }

  Future<void> setVolume(double value) async {
    try {
      await audioPlayer.setVolume(value.clamp(0.0, 1.0));
    } catch (e, stackTrace) {
      logger.log('Error in setVolume()', error: e, stackTrace: stackTrace);
    }
  }

  @override
  Future<void> stop() {
    beginPlaybackRequest();
    return _stop();
  }

  // Internal stops are not a new choice: a reserve stands.
  Future<void> _stop() async {
    _setPlaybackChoice(false);
    _errorAdvancePending = false;
    _songTransitionCounter++;
    _debounceTimer?.cancel();
    _failedSongWaitingForPlay = false;
    _retireCompletionAdvance();
    _loadingPlaybackIntentTransition = -1;
    _currentLoadingIndex = -1;
    _currentLoadingTransitionId = -1;
    _lastError = null;
    _consecutiveErrors = 0;
    try {
      listeningStatsService.finishListeningSession(
        countCurrentTick: true,
        wasPlaying: audioPlayer.playing,
      );
      await audioPlayer.stop();
      _resetPreloadingState();
    } catch (e, stackTrace) {
      logger.log('Error in stop()', error: e, stackTrace: stackTrace);
    }
    // Publish the stopped player before super.stop() closes the session.
    _updatePlaybackState(force: true);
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
    _preloadGeneration++;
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

  /// Starts a playback choice, superseding any reserve. A [reserve]
  /// choice is still looking up: advances are held paused until it
  /// lands or is cancelled. A pause meanwhile wins when it lands.
  int beginPlaybackRequest({bool reserve = false}) {
    if (reserve && !_requestPending) _playBeforeReserve = _queuePlayWhenReady;
    _queuePlayWhenReady = true;
    _requestPending = reserve;
    return ++_playbackRequest;
  }

  bool _isCurrentPlaybackRequest(int request) => request == _playbackRequest;

  /// Ends a failed reserve, releasing the song it held under the
  /// latest play/pause choice; a completed song's advance adopts it.
  Future<void> cancelPlaybackRequest(int request) async {
    if (!_isCurrentPlaybackRequest(request)) return;
    _requestPending = false;
    if (!_playBeforeReserve && !audioPlayer.playing)
      _queuePlayWhenReady = false;
    final held = _loadingPlaybackRequest != _playbackRequest;
    _loadingPlaybackRequest = _playbackRequest;
    if (!held || !_queuePlayWhenReady || _currentLoadingIndex >= 0) return;
    if (audioPlayer.playing ||
        (audioPlayer.processingState == ProcessingState.completed &&
            repeatNotifier.value != AudioServiceRepeatMode.one)) {
      return;
    }
    // Only start the song on screen, not the one before a failed load.
    final sourceTag = audioPlayer.sequenceState.currentSource?.tag;
    if (sourceTag is MediaItem &&
        sourceTag.extras?['ytid'] != null &&
        sourceTag.extras?['ytid'].toString() ==
            mediaItem.valueOrNull?.extras?['ytid']?.toString()) {
      await play();
    }
  }

  int _startDirectTransition() {
    _retireCompletionAdvance();
    _currentLoadingIndex = -1;
    // A reserved radio keeps the queue song's request, so an advance
    // during its load is held instead of adopting the reserve.
    if (!_requestPending) _loadingPlaybackRequest = _playbackRequest;
    final transitionId = _currentLoadingTransitionId = ++_songTransitionCounter;
    _loadingPlaybackIntentTransition = transitionId;
    _loadingPlayWhenReady = true;
    return transitionId;
  }

  Future<bool> playSong(
    Map song, {
    String? mediaId,
    int? transitionId,
    int? request,
  }) async {
    if (transitionId == null) {
      // Landing a reserve keeps its play/pause intention.
      if (request != null && !_isCurrentPlaybackRequest(request)) return false;
      if (request == null) {
        beginPlaybackRequest();
      } else {
        _requestPending = false;
      }
      // A direct load replaces any pending error advance.
      _errorAdvancePending = false;
      transitionId = _startDirectTransition();
      // Landing a reserve keeps the choice it found, pause included.
      _loadingPlayWhenReady = _queuePlayWhenReady;
      _failedSongWaitingForPlay = false;
    }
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
        headers: playback.headers,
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

    final stream = await _getPlaybackUrl(songData, isOffline);

    if (stream == null || stream.url.isEmpty) {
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

      final onlineStream = await fetchSongStream(
        songData['ytid'],
        songData['isLive'] ?? false,
      );

      if (onlineStream == null || onlineStream.url.isEmpty) {
        logger.log('Failed to get song URL for ${songData['ytid']}');
        return null;
      }

      return _PlaybackSource(
        songUrl: onlineStream.url,
        isOffline: false,
        headers: onlineStream.headers,
      );
    }

    return _PlaybackSource(
      songUrl: stream.url,
      isOffline: isOffline,
      headers: stream.headers,
    );
  }

  Future<ResolvedSongStream?> _getPlaybackUrl(Map song, bool isOffline) async {
    if (isOffline) {
      final url = await _getOfflineSongUrl(song);
      return url == null ? null : (url: url, headers: null);
    }

    return fetchSongStream(song['ytid'], song['isLive'] ?? false);
  }

  Future<String?> _getOfflineSongUrl(Map song, {String? excludePath}) async {
    final offlineSong = userOfflineSongs.value.firstWhere(
      (s) => s['ytid'] == song['ytid'],
      orElse: () => <String, dynamic>{},
    );
    final candidates = <String?>[
      song['audioPath']?.toString(),
      offlineSong['audioPath']?.toString(),
    ];
    for (final audioPath in candidates) {
      if (audioPath == null || audioPath.isEmpty || audioPath == excludePath) {
        continue;
      }
      if (await isLocalFileAvailable(audioPath)) {
        song['audioPath'] = audioPath;
        return audioPath;
      }
    }

    logger.log('Offline audio file not found: ${song['ytid']}');
    return null;
  }

  Future<bool> _setAudioSourceAndPlay(
    Map song,
    AudioSource audioSource,
    String songUrl,
    bool isOffline, {
    String? mediaId,
    bool allowOnlineRetry = true,
    int offlineFileRetries = 0,
    int? transitionId,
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

      final loadedDuration = await audioPlayer
          .setAudioSource(audioSource)
          .timeout(_songTransitionTimeout);

      // A newer load owns the shared player. Let it continue when this
      // older load finishes: stopping here would stop the newer song.
      if (_isStaleTransition(transitionId)) return false;

      final resolvedDuration = loadedDuration ?? audioPlayer.duration;
      if (resolvedDuration != null && _playerSourceMatchesCurrentSong()) {
        _updateCurrentMediaItemWithDuration(
          resolvedDuration,
          preserveLongerKnown: _currentPlayerSourceIsClipped(),
        );
      }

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
      // Use the intent owned by this transition, not a later/older
      // load; a choice reserved since it started holds its start.
      final startPlayback =
          (_loadingPlaybackIntentTransition == transitionId
              ? _loadingPlayWhenReady
              : _queuePlayWhenReady) &&
          (!_requestPending || _loadingPlaybackRequest == _playbackRequest);
      if (startPlayback) {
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
      } else if (audioPlayer.playing) {
        // The playing flag can cross the swap: pause it for real.
        unawaited(
          audioPlayer.pause().catchError((Object e, StackTrace st) {
            logger.log('Error holding playback', error: e, stackTrace: st);
          }),
        );
      }
      unawaited(updateRecentlyPlayed(song['ytid'], songFallback: song));

      _updatePlaybackState();

      // Captured now: a Stop or queue reset before it fires cancels it.
      final preloadGeneration = _preloadGeneration;
      Future.delayed(const Duration(seconds: 2), () {
        if (preloadGeneration == _preloadGeneration) {
          _preloadUpcomingSongs();
        }
      });

      return true;
    } catch (e, stackTrace) {
      if (_isStaleTransition(transitionId)) return false;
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
        // Retry the plain file first: the load may have died on its clips.
        if (offlineFileRetries < 2) {
          return _retryOfflineFile(
            song,
            songUrl,
            mediaId: mediaId,
            allowOnlineRetry: allowOnlineRetry,
            retries: offlineFileRetries + 1,
            excludePath: offlineFileRetries == 1 ? songUrl : null,
            transitionId: transitionId,
          );
        }
        if (allowOnlineRetry && !offlineMode.value) {
          return _retryPlayWithFreshUrl(
            song,
            mediaId: mediaId,
            transitionId: transitionId,
            preferDownloaded: false,
          );
        }
        _lastError = e.toString();
        return false;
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
    bool invalidateCache = false,
    bool preferDownloaded = true,
  }) async {
    if (_isStaleTransition(transitionId)) return false;
    final songId = song['ytid']?.toString();
    if (songId == null || songId.isEmpty || isLocalSongId(songId)) {
      return false;
    }

    // Before the file too, so a later stream lookup cannot return it dead.
    if (invalidateCache) await invalidateSongStreamCache(songId);
    if (_isStaleTransition(transitionId)) return false;

    if (preferDownloaded &&
        song['isLive'] != true &&
        await _resolveOfflineAndSetPaths(song)) {
      if (_isStaleTransition(transitionId)) return false;
      final fileUrl = await _getOfflineSongUrl(song);
      if (fileUrl != null) {
        final fileSource = await buildAudioSource(song, fileUrl, true);
        if (fileSource != null) {
          return _setAudioSourceAndPlay(
            song,
            fileSource,
            fileUrl,
            true,
            mediaId: mediaId,
            transitionId: transitionId,
          );
        }
      }
    }

    final stream = await fetchSongStream(songId, song['isLive'] ?? false);
    if (_isStaleTransition(transitionId)) return false;
    if (stream == null || stream.url.isEmpty) return false;

    final freshSource = await buildAudioSource(
      song,
      stream.url,
      false,
      headers: stream.headers,
    );
    if (freshSource == null) return false;

    return _setAudioSourceAndPlay(
      song,
      freshSource,
      stream.url,
      false,
      mediaId: mediaId,
      allowOnlineRetry: false,
      transitionId: transitionId,
    );
  }

  Future<bool> _retryOfflineFile(
    Map song,
    String songUrl, {
    String? mediaId,
    bool allowOnlineRetry = true,
    int retries = 1,
    String? excludePath,
    int? transitionId,
  }) async {
    if (_isStaleTransition(transitionId)) return false;
    final fileUrl =
        await _getOfflineSongUrl(song, excludePath: excludePath) ??
        (excludePath == null && await isLocalFileAvailable(songUrl)
            ? songUrl
            : null);
    if (_isStaleTransition(transitionId)) return false;
    if (fileUrl == null) {
      if (allowOnlineRetry && !offlineMode.value) {
        return _retryPlayWithFreshUrl(
          song,
          mediaId: mediaId,
          transitionId: transitionId,
          preferDownloaded: false,
        );
      }
      return false;
    }
    final tag = mapToMediaItem(song);
    return _setAudioSourceAndPlay(
      song,
      isLocalContentUri(fileUrl)
          ? AudioSource.uri(Uri.parse(fileUrl), tag: tag)
          : AudioSource.file(fileUrl, tag: tag),
      fileUrl,
      true,
      mediaId: mediaId,
      allowOnlineRetry: allowOnlineRetry,
      offlineFileRetries: retries,
      transitionId: transitionId,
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
    final request = beginPlaybackRequest(reserve: true);
    // A direct load replaces any pending error advance and starts playing.
    _errorAdvancePending = false;
    final transitionId = _startDirectTransition();
    _failedSongWaitingForPlay = false;
    // A stale exit releases the reserve, unless a manual choice took it.
    Future<bool> stale() async {
      if (!_isStaleTransition(transitionId)) return false;
      await cancelPlaybackRequest(request);
      return true;
    }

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
        'isRadio': true,
      };

      _lastError = null;
      final wasPlayingBeforeSwap = audioPlayer.playing;
      if (audioPlayer.playing) {
        listeningStatsService.recordListeningSessionProgress(
          wasPlaying: audioPlayer.playing,
        );
        await audioPlayer.pause();
      }
      if (await stale()) return false;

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

      if (await stale()) return false;
      if (audioSource == null) {
        logger.log('Failed to build audio source for radio stream: $id');
        _lastError = 'Failed to load radio stream';
        // Release the reserve, or the next queue song lands paused.
        await cancelPlaybackRequest(request);
        return false;
      }

      // Play the radio stream
      await audioPlayer
          .setAudioSource(audioSource)
          .timeout(_songTransitionTimeout);
      if (await stale()) return false;

      listeningStatsService.finishListeningSession(
        countCurrentTick: true,
        wasPlaying: wasPlayingBeforeSwap,
      );

      if (_isCurrentPlaybackRequest(request)) _requestPending = false;
      if (_queuePlayWhenReady && _isCurrentPlaybackRequest(request)) {
        await audioPlayer.play().catchError((Object e, StackTrace stackTrace) {
          if (_isStaleTransition(transitionId)) return;
          logger.log(
            'Error starting radio playback',
            error: e,
            stackTrace: stackTrace,
          );
          _lastError = e.toString();
        });
      } else if (audioPlayer.playing) {
        await audioPlayer.pause().catchError((Object e, StackTrace stackTrace) {
          logger.log('Error holding radio', error: e, stackTrace: stackTrace);
        });
      }

      if (_isStaleTransition(transitionId)) return false;
      _updatePlaybackState();
      return true;
    } catch (e, stackTrace) {
      if (await stale()) return false;
      logger.log(
        'Error playing radio stream',
        error: e,
        stackTrace: stackTrace,
      );
      _lastError = e.toString();
      await cancelPlaybackRequest(request);
      return false;
    }
  }

  Future<AudioSource?> buildAudioSource(
    Map song,
    String songUrl,
    bool isOffline, {
    Map<String, String>? headers,
  }) async {
    try {
      final tag = mapToMediaItem(song);

      if (isOffline) {
        final fileSource = isLocalContentUri(songUrl)
            ? AudioSource.uri(Uri.parse(songUrl), tag: tag)
            : AudioSource.file(songUrl, tag: tag);

        if (sponsorBlockSupport.value && !isLocalSongId(song['ytid'])) {
          return _applyOfflineSponsorBlock(
                fileSource,
                song['ytid'],
                songDuration: readMediaDuration(song['duration']),
              ) ??
              fileSource;
        }

        return fileSource;
      }

      final uri = Uri.parse(songUrl);
      final needsClientHeaders =
          song['isLive'] != true && uri.host.endsWith('googlevideo.com');
      final audioSource = AudioSource.uri(
        uri,
        headers: needsClientHeaders ? headers : null,
        tag: tag,
      );

      if (!sponsorBlockSupport.value) {
        return audioSource;
      }

      final spbAudioSource = await checkIfSponsorBlockIsAvailable(
        audioSource,
        song['ytid'],
        songDuration: readMediaDuration(song['duration']),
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
    String songId, {
    Duration? songDuration,
  }) {
    final segments = getCachedSponsorBlockSegments(songId);
    if (segments != null) {
      return segments.isEmpty
          ? null
          : buildSkippedAudioSource(
              audioSource,
              segments,
              songDuration: songDuration,
            );
    }
    // Nothing stored yet, e.g. a song downloaded before this existed: look it
    // up now so the next playback of it skips offline too.
    if (!offlineMode.value) unawaited(cacheSponsorBlockSegments(songId));
    return null;
  }

  Future<AudioSource?> checkIfSponsorBlockIsAvailable(
    UriAudioSource audioSource,
    String songId, {
    Duration? songDuration,
  }) async {
    try {
      final segments = await getSkipSegments(songId);
      if (segments.isEmpty) return null;
      return buildSkippedAudioSource(
        audioSource,
        segments,
        songDuration: songDuration,
      );
    } catch (e, stackTrace) {
      logger.log(
        'Error checking sponsor block',
        error: e,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  @visibleForTesting
  static AudioSource? buildSkippedAudioSource(
    UriAudioSource source,
    List<Map<String, int>> segments, {
    Duration? songDuration,
  }) {
    final sortedSegments = [
      for (final segment in segments)
        if ((segment['end'] ?? 0) > (segment['start'] ?? 0))
          <String, int>{
            'start': segment['start'] ?? 0,
            'end': segment['end'] ?? 0,
          },
    ]..sort((a, b) => a['start']!.compareTo(b['start']!));

    final children = <AudioSource>[];
    final listedSeconds = songDuration?.inSeconds;
    if (sortedSegments.isEmpty) return null;

    final mergedSegments = <Map<String, int>>[];
    for (final segment in sortedSegments) {
      if (mergedSegments.isEmpty ||
          segment['start']! > mergedSegments.last['end']!) {
        mergedSegments.add({...segment});
      } else if (segment['end']! > mergedSegments.last['end']!) {
        mergedSegments.last['end'] = segment['end']!;
      }
    }

    var lastEnd = 0;
    for (final segment in mergedSegments) {
      final start = segment['start'] ?? 0;
      final end = segment['end'] ?? 0;
      if (start > lastEnd &&
          (listedSeconds == null || lastEnd < listedSeconds)) {
        children.add(
          ClippingAudioSource(
            child: source,
            start: Duration(seconds: lastEnd),
            end: Duration(
              seconds: listedSeconds != null && start > listedSeconds
                  ? listedSeconds
                  : start,
            ),
            tag: source.tag,
          ),
        );
      }
      if (end > lastEnd) lastEnd = end;
    }

    final lastCut = mergedSegments.isEmpty ? null : mergedSegments.last;
    final reachesListedEnd =
        listedSeconds != null &&
        lastEnd >= listedSeconds &&
        lastEnd - listedSeconds <= 2 &&
        lastCut != null &&
        ((lastCut['start'] == 0 && lastCut['end']! >= listedSeconds) ||
            lastCut['start']! >= (listedSeconds * 3) ~/ 4);

    if (!reachesListedEnd) {
      children.add(
        ClippingAudioSource(
          child: source,
          start: Duration(seconds: lastEnd),
          tag: source.tag,
        ),
      );
    }
    if (children.isEmpty) return null;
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
      beginPlaybackRequest();
      await _playFromQueue(newIndex);
    } catch (e, stackTrace) {
      logger.log('Error skipping to song', error: e, stackTrace: stackTrace);
    }
  }

  @override
  Future<void> skipToQueueItem(int index) => skipToSong(index);

  @override
  Future<void> skipToNext({bool playWhenReady = true}) async {
    if (!_advancingByItself) beginPlaybackRequest();
    await _skipToNextFrom(_currentQueueIndex, playWhenReady: playWhenReady);
  }

  Future<void> _skipToNextFrom(int index, {bool playWhenReady = true}) async {
    // A manual Next replaces a pending advance even at the end of
    // the queue, where it starts no load of its own.
    if (!_advancingByItself) _retireCompletionAdvance();
    try {
      if (index < _queueList.length - 1) {
        await _playFromQueue(index + 1, playWhenReady: playWhenReady);
      } else if (repeatNotifier.value == AudioServiceRepeatMode.all &&
          _queueList.isNotEmpty) {
        await _playFromQueue(0, playWhenReady: playWhenReady);
      } else if (playNextSongAutomatically.value &&
          _currentLoadingIndex == -1) {
        // Publish the end state even if the background fetch adds nothing.
        unawaited(_backgroundAddSongsToQueue());
        _updatePlaybackState(force: true);
      } else {
        // A load still resolving is a choice Next replaces, even
        // while the ended song still reports completed. Internal
        // stop: a manual Next already superseded any reserve, and
        // an automatic advance to the end leaves it standing.
        if (audioPlayer.processingState != ProcessingState.completed ||
            _currentLoadingIndex >= 0) {
          await _stop();
        } else {
          _updatePlaybackState(force: true);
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
    // Nowhere to go is not a choice: a pending shared song stands.
    if (_currentQueueIndex <= 0 && !_wrapsToLastSong && _historyList.isEmpty) {
      return;
    }
    beginPlaybackRequest();
    try {
      if (_currentQueueIndex > 0) {
        await _playFromQueue(
          _currentQueueIndex - 1,
          playWhenReady: playWhenReady,
        );
      } else if (_wrapsToLastSong) {
        // Wrap before the history, or its copy grows the queue every press.
        await _playFromQueue(
          _queueList.length - 1,
          playWhenReady: playWhenReady,
        );
      } else if (_historyList.isNotEmpty) {
        final lastSong = cloneMap(_historyList.removeAt(0));
        _queueList.insert(0, lastSong);
        _currentQueueIndex = 0;
        _currentLoadingIndex = -1;
        _currentLoadingTransitionId = -1;
        _updateQueueMediaItems();
        await _playFromQueue(0, playWhenReady: playWhenReady);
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
    // A manual replay is a new choice and supersedes a reserve; the
    // automatic repeat is not, so a reserve still holds it below.
    if (!_advancingByItself) {
      beginPlaybackRequest();
      _loadingPlaybackRequest = _playbackRequest;
    }
    if (!_advancingByItself &&
        mediaItem.valueOrNull?.extras?['isRadio'] != true) {
      if (_currentLoadingIndex >= 0) {
        final sourceTag = audioPlayer.sequenceState.currentSource?.tag;
        String? sourceYtid;
        if (sourceTag is MediaItem) {
          sourceYtid = sourceTag.extras?['ytid']?.toString();
        }
        if (sourceYtid != null && sourceYtid.isNotEmpty) {
          final sourceIndex = _queueList.indexWhere(
            (song) => song['ytid']?.toString() == sourceYtid,
          );
          if (sourceIndex >= 0 && sourceIndex != _currentLoadingIndex) {
            await _playFromQueue(sourceIndex);
            return;
          }
        }
      }

      // Replaying the ended song replaces its advance: load that
      // entry again, wherever the queue put it, instead of seeking
      // the hidden source.
      final endedIndex = _completionEventPending
          ? _queueIndexOfEntry(_completionEndedEntryId)
          : -1;
      if (_currentLoadingIndex >= 0 &&
          endedIndex != -1 &&
          endedIndex != _currentLoadingIndex) {
        await _playFromQueue(endedIndex);
        return;
      }
      // A replay before the advance runs, or of the song already
      // loading, cancels the advance and lands playing.
      _retireCompletionAdvance();
      _setPlaybackChoice(true);
      if (_currentLoadingIndex >= 0) {
        if (_playerSourceMatchesCurrentSong()) _applyPlayWhenReady();
        _updatePlaybackState();
        return;
      }
    }
    final transition = _songTransitionCounter;
    try {
      listeningStatsService.finishListeningSession(
        countCurrentTick: true,
        wasPlaying: audioPlayer.playing,
      );
      // No index on the first clip: naming it reloads it on desktop.
      await audioPlayer.seek(
        Duration.zero,
        index: audioPlayer.currentIndex == 0 ? null : 0,
      );
      if (transition == _songTransitionCounter) {
        // A choice reserved since this song started holds its repeat;
        // otherwise the latest choice wins, replay after pause included.
        if (_requestPending &&
            _loadingPlaybackRequest != _playbackRequest &&
            audioPlayer.playing) {
          await audioPlayer.pause();
        } else if (!_requestPending ||
            _loadingPlaybackRequest == _playbackRequest) {
          _applyPlayWhenReady();
        }
        _updatePlaybackState();
      }
      final song = _playingSongForStats;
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
    final loadingEntryId = _loadingEntryId;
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
    _followLoadingEntry(loadingEntryId);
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
    final loadingEntryId = _loadingEntryId;
    final restoredQueue = restoreQueueOrder(
      originalSongs: _originalQueueList,
      currentSongs: _queueList,
      currentSong: currentSong,
      unplayedManualSongs: unplayedManualSongs,
      manualSongIds: manualSongIds,
      queueEntryIds: _queueEntryIds,
    );
    _queueList
      ..clear()
      ..addAll(restoredQueue.songs);
    _currentQueueIndex = restoredQueue.currentIndex;
    _followLoadingEntry(loadingEntryId);

    _originalQueueList.clear();
    _originalQueueEntriesById.clear();
    _updateQueueMediaItems();
  }

  /// Reshuffles the queue on every call. Leaves the saved original order
  /// untouched so turning shuffle mode off still restores it.
  Future<void> shuffleQueue() async {
    try {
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

      _cleanupOldPreloadedSongs();
      _preloadUpcomingSongs();
      _updatePlaybackState(force: true);
    } catch (e, stackTrace) {
      logger.log('Error shuffling queue', error: e, stackTrace: stackTrace);
    }
  }

  @override
  Future<void> setShuffleMode(AudioServiceShuffleMode shuffleMode) async {
    try {
      final shuffleEnabled = shuffleMode != AudioServiceShuffleMode.none;
      final wasShuffled = shuffleNotifier.value;

      shuffleNotifier.value = shuffleEnabled;
      unawaited(Hive.box('settings').put('shuffleEnabled', shuffleEnabled));
      // Never the player's shuffle: it would shuffle one song's clips.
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
    } catch (e, stackTrace) {
      logger.log('Error setting repeat mode', error: e, stackTrace: stackTrace);
    }
  }

  Future<void> setSleepTimer(Duration duration) async {
    try {
      _sleepTimer?.cancel();
      sleepTimerExpired = false;
      sleepTimerEndOfSong = false;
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
        case _likeAction:
          await _toggleCurrentSongLike();
          break;
        case _shuffleAction:
          await setShuffleMode(
            shuffleNotifier.value
                ? AudioServiceShuffleMode.none
                : AudioServiceShuffleMode.all,
          );
          break;
        case _repeatAction:
          await _cycleRepeatMode();
          break;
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
  const _PlaybackSource({
    required this.songUrl,
    required this.isOffline,
    this.headers,
  });

  final String songUrl;
  final bool isOffline;
  final Map<String, String>? headers;
}
