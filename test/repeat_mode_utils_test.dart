import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify/utilities/repeat_mode_utils.dart';

void main() {
  test('repeat cycles off, all, one, then off for multiple songs', () {
    const queueLength = 3;

    expect(
      nextRepeatMode(AudioServiceRepeatMode.none, queueLength: queueLength),
      AudioServiceRepeatMode.all,
    );
    expect(
      nextRepeatMode(AudioServiceRepeatMode.all, queueLength: queueLength),
      AudioServiceRepeatMode.one,
    );
    expect(
      nextRepeatMode(AudioServiceRepeatMode.one, queueLength: queueLength),
      AudioServiceRepeatMode.none,
    );
  });

  test('a single song skips queue repeat', () {
    expect(
      nextRepeatMode(AudioServiceRepeatMode.none, queueLength: 1),
      AudioServiceRepeatMode.one,
    );
    expect(
      nextRepeatMode(AudioServiceRepeatMode.one, queueLength: 1),
      AudioServiceRepeatMode.none,
    );
  });

  test('group repeat advances to repeating the current song', () {
    expect(
      nextRepeatMode(AudioServiceRepeatMode.group, queueLength: 3),
      AudioServiceRepeatMode.one,
    );
  });
}
