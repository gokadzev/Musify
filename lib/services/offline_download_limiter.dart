import 'dart:async';
import 'dart:collection';
import 'dart:math';

/// Caps how many offline downloads hit YouTube at once and backs off
/// exponentially when YouTube reports a rate limit.
class OfflineDownloadLimiter {
  OfflineDownloadLimiter({
    this.maxConcurrent = 2,
    this.baseBackoff = const Duration(seconds: 30),
    this.maxBackoff = const Duration(minutes: 10),
  });

  final int maxConcurrent;
  final Duration baseBackoff;
  final Duration maxBackoff;

  int _running = 0;
  int _rateLimitStreak = 0;
  DateTime _pausedUntil = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _resumeTimer;
  final _waiters = Queue<Completer<void>>();

  bool get isPaused => DateTime.now().isBefore(_pausedUntil);

  Future<T> run<T>(Future<T> Function() job) async {
    await _acquire();
    try {
      return await job();
    } finally {
      _running--;
      _drain();
    }
  }

  /// Pauses new downloads for an exponentially growing time, up to [maxBackoff].
  void reportRateLimited() {
    _rateLimitStreak++;
    final exponent = min(_rateLimitStreak - 1, 20);
    final backoff = baseBackoff * (1 << exponent);
    final delay = backoff > maxBackoff ? maxBackoff : backoff;
    final until = DateTime.now().add(delay);
    if (until.isAfter(_pausedUntil)) _pausedUntil = until;
    _resumeTimer?.cancel();
    _resumeTimer = Timer(_pausedUntil.difference(DateTime.now()), _drain);
  }

  void reportSuccess() {
    _rateLimitStreak = 0;
  }

  Future<void> _acquire() {
    if (_running < maxConcurrent && !isPaused) {
      _running++;
      return Future.value();
    }
    final completer = Completer<void>();
    _waiters.add(completer);
    return completer.future;
  }

  void _drain() {
    if (isPaused) return;
    while (_running < maxConcurrent && _waiters.isNotEmpty) {
      _running++;
      _waiters.removeFirst().complete();
    }
  }
}
