import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:musify/services/offline_download_limiter.dart';

void main() {
  test('never runs more than maxConcurrent jobs at once', () async {
    final limiter = OfflineDownloadLimiter();
    var running = 0;
    var peak = 0;
    final gates = List.generate(5, (_) => Completer<void>());

    final jobs = [
      for (final gate in gates)
        limiter.run(() async {
          running++;
          peak = running > peak ? running : peak;
          await gate.future;
          running--;
        }),
    ];

    await Future<void>.delayed(Duration.zero);
    expect(running, 2);

    for (final gate in gates) {
      gate.complete();
      await Future<void>.delayed(Duration.zero);
    }
    await Future.wait(jobs);

    expect(peak, 2);
  });

  test(
    'holds new jobs while paused after a rate limit, then resumes',
    () async {
      final limiter = OfflineDownloadLimiter(
        baseBackoff: const Duration(milliseconds: 100),
      )..reportRateLimited();
      expect(limiter.isPaused, isTrue);

      var started = false;
      final job = limiter.run(() async {
        started = true;
      });

      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(started, isFalse);

      await job;
      expect(started, isTrue);
      expect(limiter.isPaused, isFalse);
    },
  );
}
