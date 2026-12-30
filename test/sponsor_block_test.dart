import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/services/offline_downloads_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/services/sponsor_block.dart';
import 'package:musify/utilities/sponsor_block_utils.dart';

void main() {
  group('buildSkipSegmentsUri', () {
    test('asks for every category, as skip segments, for one video', () {
      final uri = buildSkipSegmentsUri('abc123');

      expect(uri.host, 'sponsor.ajay.app');
      expect(uri.path, '/api/skipSegments');
      expect(uri.queryParameters['videoID'], 'abc123');
      expect(uri.queryParameters['actionType'], 'skip');
      expect(uri.queryParametersAll['category'], sponsorBlockCategories);
      expect(uri.query, contains('category=music_offtopic&category=sponsor'));
      expect(uri.queryParametersAll['category'], contains('preview'));
      expect(uri.queryParametersAll['category'], contains('filler'));
    });
  });

  group('parseSkipSegments', () {
    test('keeps each category and rounds outwards to whole seconds', () {
      const body =
          '[{"segment":[1.4,9.2],"category":"intro","actionType":"skip"},'
          '{"segment":[100.9,120.1],"category":"music_offtopic"},'
          '{"segment":[5,6]}]';

      expect(parseSkipSegments(body), [
        {'start': 1, 'end': 10, 'category': 'intro'},
        {'start': 100, 'end': 121, 'category': 'music_offtopic'},
      ]);
    });
  });

  group('segmentsToSkip', () {
    final segments = [
      {'start': 50, 'end': 60, 'category': 'filler'},
      {'start': 0, 'end': 10, 'category': 'intro'},
      {'start': 8, 'end': 15, 'category': 'sponsor'},
      {'start': 200, 'end': 210, 'category': 'outro'},
      {'start': 30, 'end': 30, 'category': 'sponsor'},
    ];

    test('keeps only enabled categories and merges overlaps', () {
      expect(segmentsToSkip(segments, ['intro', 'sponsor', 'outro']), [
        {'start': 0, 'end': 15},
        {'start': 200, 'end': 210},
      ]);
    });

    test('a different choice gives a different result from the same data', () {
      expect(segmentsToSkip(segments, ['filler']), [
        {'start': 50, 'end': 60},
      ]);
      expect(segmentsToSkip(segments, const []), isEmpty);
    });
  });

  group('resolveSponsorBlockCategories', () {
    test('keeps the categories of users who already had it turned on', () {
      expect(
        resolveSponsorBlockCategories(null, sponsorBlockEnabled: true),
        legacySponsorBlockCategories,
      );
    });

    test('uses the new defaults for everyone else', () {
      final categories = resolveSponsorBlockCategories(
        null,
        sponsorBlockEnabled: false,
      );
      expect(categories, defaultSponsorBlockCategories);
      expect(categories, contains('preview'));
      expect(categories, isNot(contains('filler')));
      expect(categories, isNot(contains('hook')));
    });

    test('a stored choice wins and unknown categories are dropped', () {
      expect(
        resolveSponsorBlockCategories([
          'filler',
          'gone',
          'sponsor',
        ], sponsorBlockEnabled: true),
        ['sponsor', 'filler'],
      );
      expect(
        resolveSponsorBlockCategories([], sponsorBlockEnabled: true),
        isEmpty,
      );
    });
  });

  test('segments stored before categories existed are not current', () {
    expect(hasCategorizedSegments(null), isFalse);
    expect(
      hasCategorizedSegments([
        {'start': 1, 'end': 2},
      ]),
      isFalse,
    );
    expect(hasCategorizedSegments([]), isTrue);
    expect(
      hasCategorizedSegments([
        {'start': 1, 'end': 2, 'category': 'sponsor'},
      ]),
      isTrue,
    );
  });

  group('stored settings', () {
    late Directory directory;

    setUpAll(() async {
      directory = await Directory.systemTemp.createTemp('musify_sponsorblock');
      Hive.init(directory.path);
      for (final name in ['user', 'userNoBackup', 'settings', 'cache']) {
        await Hive.openBox(name);
      }
    });

    setUp(() async {
      for (final name in ['user', 'userNoBackup', 'settings', 'cache']) {
        await Hive.box(name).clear();
      }
      userOfflineSongs.value = [];
      reloadSettingsFromStorage();
    });

    tearDownAll(() async {
      await Hive.close();
      await directory.delete(recursive: true);
    });

    test('users who had SponsorBlock on keep their categories for good', () {
      Hive.box('settings').put('sponsorBlockSupport', true);
      reloadSettingsFromStorage();

      expect(sponsorBlockCategoriesSetting.value, legacySponsorBlockCategories);
      expect(
        Hive.box('settings').get('sponsorBlockCategories'),
        legacySponsorBlockCategories,
      );

      // Turning it off and restarting does not swap them for the defaults.
      Hive.box('settings').put('sponsorBlockSupport', false);
      reloadSettingsFromStorage();
      expect(sponsorBlockCategoriesSetting.value, legacySponsorBlockCategories);
    });

    test('new users get the defaults without anything being stored', () {
      expect(
        sponsorBlockCategoriesSetting.value,
        defaultSponsorBlockCategories,
      );
      expect(Hive.box('settings').get('sponsorBlockCategories'), isNull);
    });

    test('turning it on keeps the defaults it was showing', () async {
      expect(
        sponsorBlockCategoriesSetting.value,
        defaultSponsorBlockCategories,
      );

      // What the settings switch does.
      await pinSponsorBlockCategories();
      await Hive.box('settings').put('sponsorBlockSupport', true);
      sponsorBlockSupport.value = true;
      reloadSettingsFromStorage();

      expect(
        sponsorBlockCategoriesSetting.value,
        defaultSponsorBlockCategories,
      );
    });

    test('excluding a song is stored and can be undone', () async {
      sponsorBlockSupport.value = true;
      expect(shouldApplySponsorBlock('song'), isTrue);

      await setSponsorBlockExcluded('song', true);
      expect(shouldApplySponsorBlock('song'), isFalse);
      expect(shouldApplySponsorBlock('other'), isTrue);

      reloadSettingsFromStorage();
      expect(sponsorBlockExcludedSongs.value, {'song'});
      sponsorBlockSupport.value = true;
      expect(shouldApplySponsorBlock('song'), isFalse);

      await setSponsorBlockExcluded('song', false);
      expect(shouldApplySponsorBlock('song'), isTrue);
      reloadSettingsFromStorage();
      expect(sponsorBlockExcludedSongs.value, isEmpty);
    });

    test('nothing is skipped while SponsorBlock is off', () {
      sponsorBlockSupport.value = false;
      expect(shouldApplySponsorBlock('song'), isFalse);
    });

    test('cached segments follow the chosen categories', () {
      userOfflineSongs.value = [
        {
          'ytid': 'song',
          'sponsorSegments': [
            {'start': 0, 'end': 10, 'category': 'intro'},
            {'start': 100, 'end': 120, 'category': 'filler'},
          ],
        },
        {
          'ytid': 'old',
          'sponsorSegments': [
            {'start': 0, 'end': 10},
          ],
        },
      ];

      sponsorBlockCategoriesSetting.value = ['intro'];
      expect(getCachedSponsorBlockSegments('song'), [
        {'start': 0, 'end': 10},
      ]);

      sponsorBlockCategoriesSetting.value = ['filler'];
      expect(getCachedSponsorBlockSegments('song'), [
        {'start': 100, 'end': 120},
      ]);

      // Stored before categories existed: looked up again rather than reused.
      expect(getCachedSponsorBlockSegments('old'), isNull);
      expect(getCachedSponsorBlockSegments('missing'), isNull);
    });
  });
}
