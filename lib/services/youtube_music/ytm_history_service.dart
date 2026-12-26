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
import 'dart:math';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:just_audio/just_audio.dart';
import 'package:musify/main.dart' show logger;
import 'package:musify/services/settings_manager.dart';
import 'package:musify/services/youtube_music/play_threshold_tracker.dart';
import 'package:musify/services/youtube_music/ytm_account_service.dart';
import 'package:musify/services/youtube_music/ytm_client.dart';
import 'package:musify/services/youtube_music/ytm_session.dart';

/// A play waiting to be filed in the YouTube Music history.
class PendingPlay {
  const PendingPlay({
    required this.videoId,
    required this.playedAt,
    this.attempts = 0,
  });

  factory PendingPlay.fromJson(Map json) => PendingPlay(
    videoId: json['videoId'].toString(),
    playedAt:
        DateTime.tryParse(json['playedAt']?.toString() ?? '') ??
        DateTime.fromMillisecondsSinceEpoch(0),
    attempts: json['attempts'] is int ? json['attempts'] as int : 0,
  );

  final String videoId;
  final DateTime playedAt;
  final int attempts;

  PendingPlay retried() =>
      PendingPlay(videoId: videoId, playedAt: playedAt, attempts: attempts + 1);

  Map<String, dynamic> toJson() => {
    'videoId': videoId,
    'playedAt': playedAt.toIso8601String(),
    'attempts': attempts,
  };
}

/// Where the waiting plays are kept between launches.
abstract class PendingPlayStore {
  List<PendingPlay> load();
  Future<void> save(List<PendingPlay> plays);
}

/// The `userNoBackup` box: the queue belongs to this device and its account,
/// it should neither follow a backup nor go through Local Sync.
class HivePendingPlayStore implements PendingPlayStore {
  const HivePendingPlayStore();

  static const _key = 'ytmHistoryQueue';

  @override
  List<PendingPlay> load() {
    final raw = Hive.box('userNoBackup').get(_key);
    if (raw is! List) return [];
    return raw.whereType<Map>().map(PendingPlay.fromJson).toList();
  }

  @override
  Future<void> save(List<PendingPlay> plays) =>
      Hive.box('userNoBackup')
          .put(_key, plays.map((play) => play.toJson()).toList());
}

/// Sends what is played in Musify to the YouTube Music history of the
/// signed-in account, so its recommendations and recaps include it.
///
/// Off unless the user signs in and turns it on. Plays are queued on the
/// device and sent when possible: offline plays go out once the network is
/// back, and nothing is sent while the session is expired.
class YtmHistoryService {
  YtmHistoryService({
    YtmAccountService? account,
    PendingPlayStore? store,
    DateTime Function()? now,
    ValueListenable<bool>? enabled,
    ValueListenable<String>? threshold,
    ValueListenable<bool>? offline,
  }) : _account = account ?? YtmAccountService.instance,
       _store = store ?? const HivePendingPlayStore(),
       _now = now ?? DateTime.now,
       _enabled = enabled ?? ytmHistoryEnabled,
       _threshold = threshold ?? ytmHistoryThreshold,
       _offline = offline ?? offlineMode {
    tracker = PlayThresholdTracker(
      onPlayed: recordPlay,
      threshold: () => PlayThreshold.fromName(_threshold.value),
      now: _now,
    );
  }

  static final instance = YtmHistoryService();

  static const maxPending = 200;
  static const maxAge = Duration(days: 7);
  static const _baseRetryDelay = Duration(seconds: 30);
  static const _maxRetryDelay = Duration(minutes: 30);

  final YtmAccountService _account;
  final PendingPlayStore _store;
  final DateTime Function() _now;
  final ValueListenable<bool> _enabled;
  final ValueListenable<String> _threshold;
  final ValueListenable<bool> _offline;

  late final PlayThresholdTracker tracker;

  final pendingCount = ValueNotifier<int>(0);
  final lastSentAt = ValueNotifier<DateTime?>(null);

  List<PendingPlay>? _queue;
  Future<void>? _flushing;
  bool _flushAgain = false;
  Timer? _retryTimer;
  Timer? _checkTimer;
  final _subscriptions = <StreamSubscription<dynamic>>[];

  List<PendingPlay> get _plays => _queue ??= _loadQueue();

  bool get _active =>
      _enabled.value && _account.status.value != YtmAccountStatus.signedOut;

  List<PendingPlay> _loadQueue() {
    try {
      final plays = _store.load();
      pendingCount.value = plays.length;
      return plays;
    } catch (e, stackTrace) {
      logger.log(
        'Could not read the YouTube Music history queue',
        error: e,
        stackTrace: stackTrace,
      );
      return [];
    }
  }

  /// Follows the player. Called once at start-up.
  void attach({
    required Stream<MediaItem?> mediaItems,
    required Stream<PlayerState> playerStates,
    required Stream<Duration> positions,
  }) {
    _plays; // Show the pending count from the start.
    _subscriptions
      ..add(mediaItems.listen(_onMediaItem))
      ..add(
        playerStates.listen((state) {
          final playing =
              state.playing && state.processingState == ProcessingState.ready;
          tracker.onPlaying(playing);
          _checkTimer?.cancel();
          _checkTimer = playing
              ? Timer.periodic(const Duration(seconds: 5), (_) {
                  tracker.check();
                })
              : null;
        }),
      )
      ..add(positions.listen(tracker.onPosition));
    _account.status.addListener(_onAccountChanged);
    unawaited(flush());
  }

  void _onMediaItem(MediaItem? item) {
    final ytid = item?.extras?['ytid']?.toString();
    tracker.onSong(
      ytid,
      duration: item?.duration,
      eligible: isEligibleSong(ytid: ytid, isLive: item?.extras?['isLive']),
    );
  }

  void _onAccountChanged() {
    final status = _account.status.value;
    if (status == YtmAccountStatus.signedOut) {
      // The queue belongs to the account that is gone.
      unawaited(clearQueue());
    } else if (status == YtmAccountStatus.signedIn) {
      unawaited(flush());
    }
  }

  /// Queues one play of [videoId] and tries to send it.
  void recordPlay(String videoId) {
    if (!_active || !isYoutubeVideoId(videoId)) return;
    final plays = _plays..add(PendingPlay(videoId: videoId, playedAt: _now()));
    if (plays.length > maxPending) {
      plays.removeRange(0, plays.length - maxPending);
    }
    unawaited(_save());
    unawaited(flush());
  }

  /// Sends the waiting plays, oldest first, until the queue is empty or a
  /// failure says to stop for now.
  ///
  /// A call while a flush is running makes it go round once more, since the
  /// running one may have decided not to send before things changed (signed
  /// in again, offline mode ended).
  Future<void> flush() {
    final running = _flushing;
    if (running != null) {
      _flushAgain = true;
      return running;
    }
    return _flushing = _flushUntilSettled();
  }

  Future<void> _flushUntilSettled() async {
    try {
      do {
        _flushAgain = false;
        await _flush();
        // After a network failure, wait for the scheduled retry instead.
      } while (_flushAgain && !(_retryTimer?.isActive ?? false));
    } finally {
      _flushing = null;
    }
  }

  Future<void> _flush() async {
    // Offline mode means no network use at all: plays wait for it to end.
    if (!_enabled.value || _offline.value || !_account.canSend) return;
    _retryTimer?.cancel();
    _retryTimer = null;

    final cutoff = _now().subtract(maxAge);
    _plays.removeWhere((play) => play.playedAt.isBefore(cutoff));

    final client = _account.client();
    if (client == null) return;
    try {
      while (_plays.isNotEmpty && _enabled.value) {
        final play = _plays.first;
        try {
          await client.addToHistory(play.videoId);
          _plays.removeAt(0);
          lastSentAt.value = _now();
        } on YtmPermanentException catch (e) {
          logger.log('Dropping a play YouTube will not take: $e');
          _plays.removeAt(0);
        } on YtmAuthException catch (e) {
          logger.log('YouTube Music session expired: $e');
          _account.markExpired();
          return;
        } on YtmTransientException catch (e) {
          final retried = play.retried();
          _plays[0] = retried;
          _scheduleRetry(retryDelay(retried.attempts));
          logger.log('Will retry sending plays to YouTube Music: $e');
          return;
        }
      }
    } finally {
      client.close();
      await _save();
    }
  }

  void _scheduleRetry(Duration delay) {
    _retryTimer?.cancel();
    _retryTimer = Timer(delay, () => unawaited(flush()));
  }

  /// 30 s, then doubling, up to 30 min.
  static Duration retryDelay(int attempts) {
    final exponent = max(0, min(attempts - 1, 10));
    final delay = _baseRetryDelay * pow(2, exponent).toInt();
    return delay > _maxRetryDelay ? _maxRetryDelay : delay;
  }

  Future<void> clearQueue() async {
    _plays.clear();
    _retryTimer?.cancel();
    await _save();
  }

  Future<void> _save() async {
    pendingCount.value = _plays.length;
    try {
      await _store.save(List.of(_plays));
    } catch (e, stackTrace) {
      logger.log(
        'Could not save the YouTube Music history queue',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  @visibleForTesting
  List<PendingPlay> get debugQueue => List.unmodifiable(_plays);

  @visibleForTesting
  bool get debugRetryScheduled => _retryTimer?.isActive ?? false;

  Future<void> dispose() async {
    _retryTimer?.cancel();
    _checkTimer?.cancel();
    _account.status.removeListener(_onAccountChanged);
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    _subscriptions.clear();
  }
}

/// Only YouTube videos go to the YouTube history: radio stations, live
/// streams and local files do not.
bool isEligibleSong({required String? ytid, Object? isLive}) =>
    isYoutubeVideoId(ytid) && isLive != true;
