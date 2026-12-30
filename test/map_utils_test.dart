import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:musify/utilities/map_utils.dart';

void main() {
  group('songYtid', () {
    test('normalizes IDs and rejects missing or empty IDs', () {
      expect(songYtid({'ytid': 123}), '123');
      expect(songYtid({'ytid': ''}), isNull);
      expect(songYtid({}), isNull);
    });
  });

  group('findSongByYtid', () {
    test('finds map entries by normalized ID and skips non-map entries', () {
      final song = {'ytid': 123, 'title': 'Example'};

      expect(
        findSongByYtid([
          null,
          {'title': 'Invalid'},
          song,
        ], '123'),
        song,
      );
    });

    test('returns null when no song matches', () {
      expect(
        findSongByYtid([
          {'ytid': 'other'},
        ], 'missing'),
        isNull,
      );
    });
  });

  group('liked item IDs', () {
    test(
      'deduplication keeps the first ID and preserves unidentified items',
      () {
        final items = <dynamic>[
          {'ytid': 42, 'title': 'first'},
          {'ytid': '42', 'title': 'duplicate'},
          {'ytid': ''},
          {'ytid': ''},
          {'title': 'missing'},
          null,
          'invalid',
        ];

        expect(deduplicateByYtid(items), [
          items[0],
          items[2],
          items[3],
          items[4],
          null,
          'invalid',
        ]);
        expect(items, hasLength(7));
      },
    );

    test('comparison respects ID order and non-map entries', () {
      expect(
        sameYtidSequence(
          [
            {'ytid': 42, 'title': 'old'},
            null,
            {'ytid': ''},
          ],
          [
            {'ytid': '42', 'title': 'new'},
            null,
            {'ytid': ''},
          ],
        ),
        isTrue,
      );
      expect(
        sameYtidSequence(
          [
            {'ytid': ''},
          ],
          [{}],
        ),
        isFalse,
      );
      expect(sameYtidSequence([null], ['invalid']), isFalse);
      expect(
        sameYtidSequence([
          {'ytid': 'a'},
        ], []),
        isFalse,
      );
      expect(
        sameYtidSequence(
          [
            {'ytid': 'a'},
            {'ytid': 'b'},
          ],
          [
            {'ytid': 'b'},
            {'ytid': 'a'},
          ],
        ),
        isFalse,
      );
    });
  });

  group('sampleUniqueSongs', () {
    test(
      'returns at most the requested number of unique songs across sources',
      () {
        final recommendations = sampleUniqueSongs(
          [
            [
              {'ytid': 'one'},
              {'ytid': 'two'},
              {'ytid': 'one'},
            ],
            [
              {'ytid': 'three'},
              {'ytid': 'four'},
              {'ytid': ''},
              'invalid',
            ],
          ],
          3,
          random: Random(1),
        );

        expect(recommendations, hasLength(3));
        expect(
          recommendations.map(songYtid).toSet().length,
          recommendations.length,
        );
        expect(
          recommendations
              .map(songYtid)
              .every((ytid) => {'one', 'two', 'three', 'four'}.contains(ytid)),
          isTrue,
        );
      },
    );

    test('returns an empty sample for nonpositive limits', () {
      expect(sampleUniqueSongs([[]], 0), isEmpty);
      expect(sampleUniqueSongs([[]], -1), isEmpty);
    });
  });
}
