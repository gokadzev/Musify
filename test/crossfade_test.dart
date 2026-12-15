import 'package:flutter_test/flutter_test.dart';
import 'package:musify/services/crossfade.dart';

Map<String, dynamic> _song({
  String id = 'song-1',
  String? album,
  String? artist,
  bool isLive = false,
}) => {
  'ytid': id,
  'id': id,
  'album': album,
  'artist': artist,
  'isLive': isLive,
};

void main() {
  group('settings values', () {
    test('defaults are 6 seconds, blending on, skip blending off', () {
      expect(crossfadeDefaultSeconds, 6);
      expect(crossfadeMinSeconds, 1);
      expect(crossfadeMaxSeconds, 12);
      expect(crossfadeEnabledDefault, isTrue);
      expect(crossfadeOnSkipDefault, isFalse);
    });

    test('clamp keeps the length between 1 and 12 seconds', () {
      expect(clampCrossfadeSeconds(-5), 1);
      expect(clampCrossfadeSeconds(0), 1);
      expect(clampCrossfadeSeconds(1), 1);
      expect(clampCrossfadeSeconds(6), 6);
      expect(clampCrossfadeSeconds(12), 12);
      expect(clampCrossfadeSeconds(13), 12);
      expect(clampCrossfadeSeconds(90), 12);
    });

    test(
      'parse reads saved numbers and strings, clamps them, and falls back',
      () {
        expect(parseCrossfadeSeconds(null), 6);
        expect(parseCrossfadeSeconds(9), 9);
        expect(parseCrossfadeSeconds(0), 1);
        expect(parseCrossfadeSeconds(40), 12);
        expect(parseCrossfadeSeconds('4'), 4);
        expect(parseCrossfadeSeconds(' 10 '), 10);
        expect(parseCrossfadeSeconds('99'), 12);
        expect(parseCrossfadeSeconds('abc'), 6);
        expect(parseCrossfadeSeconds(true), 6);
        expect(parseCrossfadeSeconds(3.6), 4);
        expect(parseCrossfadeSeconds(null, fallback: 8), 8);
        expect(parseCrossfadeSeconds(null, fallback: 50), 12);
      },
    );

    test('parse switch accepts only real bools', () {
      expect(
        parseCrossfadeSwitch(true, fallback: crossfadeOnSkipDefault),
        isTrue,
      );
      expect(
        parseCrossfadeSwitch(false, fallback: crossfadeEnabledDefault),
        isFalse,
      );
      expect(
        parseCrossfadeSwitch(null, fallback: crossfadeEnabledDefault),
        isTrue,
      );
      expect(
        parseCrossfadeSwitch('true', fallback: crossfadeOnSkipDefault),
        isFalse,
      );
      expect(
        parseCrossfadeSwitch(1, fallback: crossfadeEnabledDefault),
        isTrue,
      );
    });

    test('duration is clamped before it reaches the player', () {
      expect(crossfadeDurationFor(6), const Duration(seconds: 6));
      expect(crossfadeDurationFor(0), const Duration(seconds: 1));
      expect(crossfadeDurationFor(30), const Duration(seconds: 12));
    });
  });

  group('fade timing', () {
    test('a 6 second fade on a 3 minute song starts at 2:54', () {
      expect(
        fadeStartPosition(
          const Duration(minutes: 3),
          const Duration(seconds: 6),
        ),
        const Duration(minutes: 2, seconds: 54),
      );
    });

    test('no start point when the track length is unknown', () {
      expect(fadeStartPosition(null, const Duration(seconds: 6)), isNull);
      expect(
        fadeStartPosition(Duration.zero, const Duration(seconds: 6)),
        isNull,
      );
    });

    test('a short track gets at most half of itself as fade', () {
      expect(
        effectiveFadeLength(
          const Duration(seconds: 4),
          const Duration(seconds: 6),
        ),
        const Duration(seconds: 2),
      );
      expect(
        fadeStartPosition(
          const Duration(seconds: 4),
          const Duration(seconds: 6),
        ),
        const Duration(seconds: 2),
      );
    });

    test('fade length never runs past the end of the current song', () {
      const fade = Duration(seconds: 6);
      const track = Duration(minutes: 3);

      expect(
        crossfadeLengthForPosition(
          position: const Duration(minutes: 2, seconds: 54),
          trackDuration: track,
          requested: fade,
        ),
        fade,
      );
      expect(
        crossfadeLengthForPosition(
          position: const Duration(minutes: 2, seconds: 58),
          trackDuration: track,
          requested: fade,
        ),
        const Duration(seconds: 2),
      );
      expect(
        crossfadeLengthForPosition(
          position: const Duration(minutes: 3),
          trackDuration: track,
          requested: fade,
        ),
        Duration.zero,
      );
      expect(
        crossfadeLengthForPosition(
          position: const Duration(seconds: 10),
          trackDuration: track,
          requested: fade,
        ),
        fade,
      );
      expect(
        crossfadeLengthForPosition(
          position: const Duration(seconds: 10),
          trackDuration: null,
          requested: fade,
        ),
        fade,
      );
      expect(
        crossfadeLengthForPosition(
          position: const Duration(seconds: 1),
          trackDuration: const Duration(seconds: 4),
          requested: fade,
        ),
        const Duration(seconds: 2),
      );
    });

    test('progress runs from 0 to 1 and is clamped', () {
      const fade = Duration(seconds: 6);
      expect(fadeProgress(Duration.zero, fade), 0);
      expect(
        fadeProgress(const Duration(seconds: 3), fade),
        closeTo(0.5, 1e-9),
      );
      expect(fadeProgress(fade, fade), 1);
      expect(fadeProgress(const Duration(seconds: 9), fade), 1);
      expect(fadeProgress(const Duration(seconds: -1), fade), 0);
      expect(fadeProgress(const Duration(seconds: 3), Duration.zero), 1);
    });

    test('volumes fade out and in with equal power', () {
      expect(fadeOutVolume(0), 1);
      expect(fadeOutVolume(0.5), closeTo(0.7071, 0.0001));
      expect(fadeOutVolume(1), 0);
      expect(fadeOutVolume(-1), 1);
      expect(fadeOutVolume(2), 0);

      expect(fadeInVolume(0), 0);
      expect(fadeInVolume(0.5), closeTo(0.7071, 0.0001));
      expect(fadeInVolume(1), 1);
      expect(fadeInVolume(-1), 0);
      expect(fadeInVolume(2), 1);

      for (final p in [0.0, 0.1, 0.25, 0.5, 0.75, 0.9, 1.0]) {
        final out = fadeOutVolume(p);
        final incoming = fadeInVolume(p);
        expect(out * out + incoming * incoming, closeTo(1, 1e-9));
      }
    });
  });

  group('when to blend', () {
    test('end fade starts only inside the fade window', () {
      const fade = Duration(seconds: 6);
      const track = Duration(minutes: 3);
      final current = _song(id: 'a', album: 'One', artist: 'Artist');
      final next = _song(id: 'b', album: 'Two', artist: 'Artist');

      expect(
        shouldStartEndFade(
          blendingEnabled: false,
          currentSong: current,
          nextSong: next,
          trackDuration: track,
          position: const Duration(minutes: 2, seconds: 58),
          fadeSeconds: 6,
        ),
        isFalse,
      );
      expect(
        shouldStartEndFade(
          blendingEnabled: true,
          currentSong: current,
          nextSong: next,
          trackDuration: track,
          position: const Duration(minutes: 2, seconds: 53),
          fadeSeconds: 6,
        ),
        isFalse,
      );
      expect(
        shouldStartEndFade(
          blendingEnabled: true,
          currentSong: current,
          nextSong: next,
          trackDuration: track,
          position: track - fade,
          fadeSeconds: 6,
        ),
        isTrue,
      );
      expect(
        shouldStartEndFade(
          blendingEnabled: true,
          currentSong: current,
          nextSong: next,
          trackDuration: track,
          position: const Duration(minutes: 2, seconds: 59),
          fadeSeconds: 6,
        ),
        isTrue,
      );
      expect(
        shouldStartEndFade(
          blendingEnabled: true,
          currentSong: current,
          nextSong: next,
          trackDuration: null,
          position: const Duration(minutes: 2, seconds: 59),
          fadeSeconds: 6,
        ),
        isFalse,
      );
      expect(
        shouldStartEndFade(
          blendingEnabled: true,
          currentSong: current,
          nextSong: next,
          trackDuration: track,
          position: null,
          fadeSeconds: 6,
        ),
        isFalse,
      );
      expect(
        shouldStartEndFade(
          blendingEnabled: true,
          currentSong: current,
          nextSong: null,
          trackDuration: track,
          position: const Duration(minutes: 2, seconds: 59),
          fadeSeconds: 6,
        ),
        isFalse,
      );
    });

    test('same album and same artist stays gapless', () {
      final current = _song(id: 'a', album: 'Album', artist: 'Artist');
      final next = _song(id: 'b', album: 'Album', artist: 'Artist');

      expect(isGaplessPair(fromSong: current, toSong: next), isTrue);
      expect(canBlendPair(fromSong: current, toSong: next), isFalse);
      expect(
        shouldStartEndFade(
          blendingEnabled: true,
          currentSong: current,
          nextSong: next,
          trackDuration: const Duration(minutes: 3),
          position: const Duration(minutes: 2, seconds: 58),
          fadeSeconds: 6,
        ),
        isFalse,
      );
      expect(
        shouldSkipWithFade(
          blendingEnabled: true,
          skipBlendingEnabled: true,
          currentSong: current,
          nextSong: next,
        ),
        isFalse,
      );
    });

    test('album and artist match ignores case and extra spaces', () {
      expect(
        isGaplessPair(
          fromSong: _song(album: ' Album ', artist: 'THE artist'),
          toSong: _song(id: 'b', album: 'album', artist: 'the Artist '),
        ),
        isTrue,
      );
    });

    test('another album or another artist still blends', () {
      final current = _song(id: 'a', album: 'Album', artist: 'Artist');

      expect(
        canBlendPair(
          fromSong: current,
          toSong: _song(id: 'b', album: 'Other', artist: 'Artist'),
        ),
        isTrue,
      );
      expect(
        canBlendPair(
          fromSong: current,
          toSong: _song(id: 'b', album: 'Album', artist: 'Other'),
        ),
        isTrue,
      );
    });

    test(
      'missing album or artist, live streams, and the same song do not blend',
      () {
        final current = _song(id: 'a', album: '', artist: 'Artist');
        final next = _song(id: 'b', album: '', artist: 'Artist');

        expect(isGaplessPair(fromSong: current, toSong: next), isFalse);
        expect(canBlendPair(fromSong: current, toSong: next), isTrue);
        expect(
          canBlendPair(
            fromSong: _song(id: 'a'),
            toSong: _song(id: 'b'),
          ),
          isTrue,
        );
        expect(
          canBlendPair(
            fromSong: _song(id: 'a', isLive: true),
            toSong: _song(id: 'b', album: 'Album', artist: 'Artist'),
          ),
          isFalse,
        );
        expect(
          canBlendPair(
            fromSong: _song(id: 'a', album: 'One', artist: 'Artist'),
            toSong: _song(id: 'a', album: 'Two', artist: 'Artist'),
          ),
          isFalse,
        );
        expect(canBlendPair(fromSong: _song(id: 'a'), toSong: null), isFalse);
      },
    );

    test('skip blending needs both switches on', () {
      final current = _song(id: 'a', album: 'One', artist: 'Artist');
      final next = _song(id: 'b', album: 'Two', artist: 'Artist');

      expect(
        shouldSkipWithFade(
          blendingEnabled: true,
          skipBlendingEnabled: false,
          currentSong: current,
          nextSong: next,
        ),
        isFalse,
      );
      expect(
        shouldSkipWithFade(
          blendingEnabled: false,
          skipBlendingEnabled: true,
          currentSong: current,
          nextSong: next,
        ),
        isFalse,
      );
      expect(
        shouldSkipWithFade(
          blendingEnabled: true,
          skipBlendingEnabled: true,
          currentSong: current,
          nextSong: next,
        ),
        isTrue,
      );
      expect(
        shouldSkipWithFade(
          blendingEnabled: true,
          skipBlendingEnabled: true,
          currentSong: current,
          nextSong: null,
        ),
        isFalse,
      );
    });
  });
}
