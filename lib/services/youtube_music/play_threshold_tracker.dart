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

/// When a play counts as a play.
enum PlayThreshold {
  /// A few seconds in, like YouTube Music itself.
  start,

  /// 30 seconds, or half of a shorter song.
  thirtySeconds,

  /// Half of the song.
  half;

  static PlayThreshold fromName(String? name) => PlayThreshold.values
      .firstWhere((value) => value.name == name, orElse: () => thirtySeconds);

  /// Listening time after which a song of [duration] has been played.
  Duration requiredFor(Duration? duration) {
    const startDelay = Duration(seconds: 5);
    const thirty = Duration(seconds: 30);
    final known = duration != null && duration > Duration.zero
        ? duration
        : null;
    final halfOfSong = known == null ? null : known ~/ 2;

    switch (this) {
      case PlayThreshold.start:
        return _atMost(startDelay, halfOfSong);
      case PlayThreshold.thirtySeconds:
        return _atMost(thirty, halfOfSong);
      case PlayThreshold.half:
        return halfOfSong ?? thirty;
    }
  }

  static Duration _atMost(Duration value, Duration? limit) {
    if (limit == null || limit >= value) return value;
    return limit < const Duration(seconds: 1)
        ? const Duration(seconds: 1)
        : limit;
  }
}

/// Counts how long the current song has really been heard (paused and
/// buffering time excluded) and reports each play once it reaches the
/// threshold. Another song, or the same song starting over (repeat one),
/// starts a new play.
///
/// Pure bookkeeping: the caller feeds it player events and a clock.
class PlayThresholdTracker {
  PlayThresholdTracker({
    required this.onPlayed,
    required this.threshold,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  /// Called once per play that reached the threshold.
  final void Function(String videoId) onPlayed;

  /// Read on every check, so a settings change applies to the current song.
  final PlayThreshold Function() threshold;

  final DateTime Function() _now;

  String? _videoId;
  bool _eligible = false;
  Duration? _duration;
  Duration _heard = Duration.zero;
  bool _reported = false;
  bool _playing = false;
  DateTime? _playingSince;
  Duration _lastPosition = Duration.zero;

  Duration get heard => _heard + _runningSegment();
  String? get videoId => _videoId;

  /// The player moved to a song. [eligible] is false for anything that is
  /// not a YouTube video (radio, live stream, local file).
  void onSong(String? videoId, {Duration? duration, bool eligible = true}) {
    if (videoId == _videoId) {
      if (duration != null) _duration = duration;
      return;
    }
    check();
    _videoId = videoId;
    _eligible = eligible && videoId != null;
    _duration = duration;
    _startNewPlay();
  }

  /// [playing] means sound is coming out (playing and ready).
  void onPlaying(bool playing) {
    if (playing == _playing) return;
    if (playing) {
      _playing = true;
      _playingSince = _now();
    } else {
      check();
      _heard += _runningSegment();
      _playing = false;
      _playingSince = null;
    }
  }

  /// A position update. A jump back to the very start of a song that was
  /// well under way is a replay, which counts as a new play.
  void onPosition(Duration position) {
    final restarted =
        position < const Duration(seconds: 2) &&
        _lastPosition > const Duration(seconds: 10);
    _lastPosition = position;
    if (!restarted) return;
    check();
    _startNewPlay();
  }

  /// Reports the play if it has reached the threshold. Called on events and
  /// on a timer while playing.
  void check() {
    final videoId = _videoId;
    if (videoId == null || !_eligible || _reported) return;
    if (heard >= threshold().requiredFor(_duration)) {
      _reported = true;
      onPlayed(videoId);
    }
  }

  void _startNewPlay() {
    _heard = Duration.zero;
    _reported = false;
    _lastPosition = Duration.zero;
    if (_playing) _playingSince = _now();
  }

  Duration _runningSegment() {
    final since = _playingSince;
    if (!_playing || since == null) return Duration.zero;
    final elapsed = _now().difference(since);
    return elapsed.isNegative ? Duration.zero : elapsed;
  }
}
