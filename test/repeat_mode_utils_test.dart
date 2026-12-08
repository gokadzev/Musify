import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify/utilities/repeat_mode_utils.dart';

void main() {
  test('repeat goes off, whole queue, current song, then off again', () {
    var mode = AudioServiceRepeatMode.none;
    final seen = <AudioServiceRepeatMode>[];
    for (var i = 0; i < 3; i++) {
      mode = nextRepeatMode(mode, queueLength: 5);
      seen.add(mode);
    }
    expect(seen, [
      AudioServiceRepeatMode.all,
      AudioServiceRepeatMode.one,
      AudioServiceRepeatMode.none,
    ]);
  });

  test('a single song goes straight to repeating that song', () {
    expect(
      nextRepeatMode(AudioServiceRepeatMode.none, queueLength: 1),
      AudioServiceRepeatMode.one,
    );
    expect(
      nextRepeatMode(AudioServiceRepeatMode.none, queueLength: 0),
      AudioServiceRepeatMode.one,
    );
  });

  test('group repeat, set by another controller, moves on like all', () {
    expect(
      nextRepeatMode(AudioServiceRepeatMode.group, queueLength: 5),
      AudioServiceRepeatMode.one,
    );
  });
}
