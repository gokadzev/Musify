import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/services/listening_stats_service.dart';
import 'package:musify/utilities/data_export_archive.dart';
import 'package:musify/utilities/listening_history_import.dart';
import 'package:musify/utilities/wrapped_utils.dart';

const _fixtures = 'test/fixtures/history_import';

List<int> _fixture(String name) => File('$_fixtures/$name').readAsBytesSync();

ListeningHistoryImport _read(Map<String, List<int>> files) =>
    readListeningHistory(DataExportArchive.fromBytes(files));

/// A minimal Deezer workbook: a first unrelated sheet, then the listening
/// history with shared strings, an inline string and an Excel date.
List<int> _deezerWorkbook() {
  const shared = [
    'Song Title',
    'Artist',
    'ISRC',
    'Listening Time',
    'Date',
    'First Song',
    'Artist One',
    '2025-06-01 20:00:00',
  ];
  String cell(String ref, int index) => '<c r="$ref" t="s"><v>$index</v></c>';
  final files = {
    'xl/workbook.xml':
        '<?xml version="1.0"?><workbook xmlns:r="r"><sheets>'
        '<sheet name="1_account" sheetId="1" r:id="rId1"/>'
        '<sheet name="10_listeningHistory" sheetId="10" r:id="rId10"/>'
        '</sheets></workbook>',
    'xl/_rels/workbook.xml.rels':
        '<?xml version="1.0"?><Relationships>'
        '<Relationship Id="rId1" Target="worksheets/sheet1.xml"/>'
        '<Relationship Id="rId10" Target="/xl/worksheets/sheet10.xml"/>'
        '</Relationships>',
    'xl/sharedStrings.xml':
        '<?xml version="1.0"?><sst>'
        '${shared.map((s) => '<si><t>$s</t></si>').join()}</sst>',
    'xl/worksheets/sheet1.xml':
        '<?xml version="1.0"?><worksheet><sheetData>'
        '<row r="1"><c r="A1" t="inlineStr"><is><t>Email</t></is></c></row>'
        '</sheetData></worksheet>',
    'xl/worksheets/sheet10.xml':
        '<?xml version="1.0"?><worksheet><sheetData>'
        '<row r="1">${cell('A1', 0)}${cell('B1', 1)}${cell('C1', 2)}'
        '${cell('D1', 3)}${cell('E1', 4)}</row>'
        '<row r="2">${cell('A2', 5)}${cell('B2', 6)}'
        '<c r="D2"><v>240</v></c>${cell('E2', 7)}</row>'
        '<row r="3"><c r="A3" t="inlineStr"><is><t>Excel &amp; Date</t></is>'
        '</c>${cell('B3', 6)}<c r="D3"><v>61</v></c>'
        '<c r="E3"><v>45809.5</v></c></row>'
        '</sheetData></worksheet>',
  };
  final archive = Archive();
  for (final entry in files.entries) {
    archive.add(ArchiveFile.string(entry.key, entry.value));
  }
  return ZipEncoder().encodeBytes(archive);
}

void main() {
  group('Spotify', () {
    test('reads the extended history, without podcasts and skips', () {
      final result = _read({
        'Spotify Extended Streaming History/Streaming_History_Audio_2025_0.json':
            _fixture('Streaming_History_Audio_2025_0.json'),
      });

      final plays = result.playsBySource['spotify']!;
      expect(plays, hasLength(2));
      expect(result.tooShort, 1);
      expect(result.skipped, 1);

      final first = plays.first;
      expect(first.title, 'First Song');
      expect(first.artist, 'Artist One');
      expect(first.seconds, 210);
      expect(first.source, 'spotify');
      // The timestamp is the end of the play.
      expect(first.playedAt, DateTime.utc(2025, 3, 1, 10).toLocal());
      expect(first.songKey, 'n:artist one|first song');
      expect(first.album, 'Album One');
      expect(first.trackId, '0000000000000000000001');
      expect(first.isDurationEstimated, isFalse);
    });

    test('reads the yearly history only without the extended one', () {
      final yearly = _fixture('StreamingHistory_music_0.json');
      final alone = _read({'MyData/StreamingHistory_music_0.json': yearly});
      expect(alone.playsBySource['spotify'], hasLength(2));
      expect(
        alone.playsBySource['spotify']!.first.playedAt,
        DateTime.utc(2025, 3, 1, 9, 59, 30).toLocal(),
      );

      final both = _read({
        'MyData/StreamingHistory_music_0.json': yearly,
        'Other/Streaming_History_Audio_2025_0.json': _fixture(
          'Streaming_History_Audio_2025_0.json',
        ),
      });
      expect(both.playsBySource['spotify'], hasLength(2));
      expect(
        both.playsBySource['spotify']!.map((p) => p.title),
        isNot(contains('Third Song')),
      );
    });
  });

  group('YouTube Music', () {
    test('reads Takeout JSON, keeping YouTube Music only', () {
      final result = _read({
        'Takeout/YouTube and YouTube Music/history/watch-history.json':
            _fixture('watch-history.json'),
      });

      final plays = result.playsBySource['ytmusic']!;
      expect(plays.map((p) => p.youtubeId), ['AAAAAAAAAAA', 'CCCCCCCCCCC']);
      expect(plays.map((p) => p.title), ['First Song', 'Chanson Quatre']);
      expect(plays.first.artist, 'Artist One');
      expect(plays.first.seconds, estimatedYoutubeMusicPlaySeconds);
      expect(plays.first.isDurationEstimated, isTrue);
      expect(
        plays.first.playedAt,
        DateTime.utc(2025, 4, 5, 18, 20, 0, 123).toLocal(),
      );
      // The removed video only has its URL as title.
      expect(result.skipped, 1);
    });

    test('reads Takeout HTML in English and French', () {
      final result = _read({
        'Takeout/YouTube/history/watch-history.html': _fixture(
          'watch-history.html',
        ),
      });

      final plays = result.playsBySource['ytmusic']!;
      expect(plays.map((p) => p.youtubeId), ['AAAAAAAAAAA', 'CCCCCCCCCCC']);
      expect(plays.last.title, 'Chanson & Quatre');
      expect(plays.first.artist, 'Artist One');
      // Times are written in the account's time zone (CEST here).
      expect(plays.first.playedAt, DateTime.utc(2025, 4, 5, 18, 20).toLocal());
      expect(plays.last.playedAt, DateTime.utc(2025, 4, 6, 7).toLocal());
      // Russian month names are not read.
      expect(result.skipped, 1);
    });

    test('reads Takeout HTML dates in several languages', () {
      DateTime utc(int month, int day, int hour, [int minute = 3]) =>
          DateTime.utc(2026, month, day, hour, minute, 22).toLocal();

      expect(
        parseTakeoutHtmlDate('Dec 8, 2026, 12:03:22 AM CET'),
        utc(12, 7, 23),
      );
      expect(
        parseTakeoutHtmlDate('8 Dec 2026, 12:03:22 PM GMT'),
        utc(12, 8, 12),
      );
      expect(
        parseTakeoutHtmlDate('8 juil. 2026, 14:03:22 CEST'),
        utc(7, 8, 12),
      );
      expect(
        parseTakeoutHtmlDate('8 juin 2026, 14:03:22 UTC+2'),
        utc(6, 8, 12),
      );
      expect(parseTakeoutHtmlDate('08.03.2026, 14:03:22 MEZ'), utc(3, 8, 13));
      expect(
        parseTakeoutHtmlDate('8 de ago. de 2026, 14:03:22 GMT-03:30'),
        utc(8, 8, 17, 33),
      );
      // Without a known time zone the time is read as local.
      expect(
        parseTakeoutHtmlDate('Mar 8, 2026, 2:03:22 PM'),
        DateTime(2026, 3, 8, 14, 3, 22),
      );
      expect(
        parseTakeoutHtmlDate('Mar 8, 2026, 2:03:22 PM XYZ'),
        DateTime(2026, 3, 8, 14, 3, 22),
      );
      expect(parseTakeoutHtmlDate('no date here'), isNull);
    });
  });

  group('Deezer', () {
    test('reads the listening history sheet of the workbook', () {
      final result = _read({'deezer-data_0.xlsx': _deezerWorkbook()});

      final plays = result.playsBySource['deezer']!;
      expect(plays, hasLength(2));
      expect(plays.first.title, 'First Song');
      expect(plays.first.seconds, 240);
      expect(plays.first.trackId, isNull);
      expect(plays.first.playedAt, DateTime(2025, 6, 1, 20));
      expect(plays.last.title, 'Excel & Date');
      expect(plays.last.playedAt, DateTime(2025, 6, 1, 12));
    });

    test('reads a CSV with the same columns', () {
      final result = _read({
        'deezer.csv': _fixture('deezer_listening_history.csv'),
      });

      final plays = result.playsBySource['deezer']!;
      expect(plays.map((p) => p.title), ['First Song', 'Song, With Comma']);
      expect(plays.first.album, 'Album One');
      expect(plays.first.trackId, 'ZZ0000000001');
      expect(result.tooShort, 1);
    });
  });

  test('reads files from a ZIP on disk', () async {
    final dir = await Directory.systemTemp.createTemp('musify_history_zip');
    addTearDown(() => dir.delete(recursive: true));
    final archive = Archive()
      ..add(
        ArchiveFile.bytes(
          'my_spotify_data/Spotify Extended Streaming History/'
          'Streaming_History_Audio_2025_0.json',
          _fixture('Streaming_History_Audio_2025_0.json'),
        ),
      )
      ..add(
        ArchiveFile.bytes(
          'my_spotify_data/ReadMeFirst.pdf',
          utf8.encode('not a history'),
        ),
      );
    final zip = File('${dir.path}/my_spotify_data.zip')
      ..writeAsBytesSync(ZipEncoder().encodeBytes(archive));

    final export = DataExportArchive.open([zip.path]);
    final result = readListeningHistory(export);
    export.close();
    expect(result.playsBySource['spotify'], hasLength(2));
  });

  group('ImportedPlay', () {
    ImportedPlay play(
      DateTime at, {
      String source = 'spotify',
      String title = 'Song',
      String artist = 'Artist',
      String? youtubeId,
    }) => ImportedPlay(
      source: source,
      playedAt: at,
      seconds: 200,
      title: title,
      artist: artist,
      youtubeId: youtubeId,
    );

    test('has an id that is stable across imports', () {
      final at = DateTime(2025, 3, 1, 10);
      expect(play(at).id, play(at).id);
      expect(play(at).id, isNot(play(at, source: 'deezer').id));
      expect(play(at, youtubeId: 'AAAAAAAAAAA').songKey, 'AAAAAAAAAAA');
    });

    test('gives the same song key to a song on several services', () {
      final at = DateTime(2025);
      expect(
        play(at, title: 'First Song (Remastered 2011)').songKey,
        play(at, title: 'first song', artist: 'Artist, Guest').songKey,
      );
      expect(
        listeningMatchKey(
          'Artist One - First Song [Official Video]',
          'Artist One',
        ),
        listeningMatchKey('First Song', 'Artist One - Topic'),
      );
      expect(
        listeningMatchKey('Song (feat. Someone)', 'Artist'),
        listeningMatchKey('Song', 'Artist feat. Someone'),
      );
      expect(play(at).songKey, isNot(play(at, title: 'Other').songKey));
    });

    test('skips plays imported again or found in two files', () {
      final at = DateTime(2025, 3, 1, 10);
      final kept = withoutDuplicatePlays(
        [
          // The same play from Spotify's yearly file: minute precision.
          play(at.add(const Duration(seconds: 40))),
          play(at.add(const Duration(minutes: 5))),
          play(at.add(const Duration(minutes: 5)), source: 'deezer'),
          play(at.add(const Duration(minutes: 5))),
        ],
        existing: [play(at)],
      );
      expect(kept.map((p) => p.playedAt), [
        at.add(const Duration(minutes: 5)),
        at.add(const Duration(minutes: 5)),
      ]);
      expect(kept.map((p) => p.source), ['spotify', 'deezer']);
    });

    test('drops duplicates found across files of one export', () {
      final result = _read({
        'a/watch-history.json': _fixture('watch-history.json'),
        'a/watch-history.html': _fixture('watch-history.html'),
      });
      // Both YouTube Music plays are in the JSON and in the HTML.
      expect(result.duplicates, 2);
      expect(result.plays, hasLength(2));
    });
  });

  group('Wrapped', () {
    ImportedPlay play(
      String title,
      DateTime at, {
      String source = 'spotify',
      String artist = 'Artist One',
      String? youtubeId,
      int seconds = 200,
    }) => ImportedPlay(
      source: source,
      playedAt: at,
      seconds: seconds,
      title: title,
      artist: artist,
      youtubeId: youtubeId,
    );

    test('turns plays of the year into Time Machine months', () {
      final months = importedListeningMonths(
        [
          play('First Song', DateTime(2026, 1, 3)),
          play('First Song', DateTime(2026, 1, 9), seconds: 100),
          play('Second Song', DateTime(2026, 1, 9)),
          play('Video', DateTime(2026, 2, 3), youtubeId: 'AAAAAAAAAAA'),
          play('Old Song', DateTime(2025, 12, 31)),
        ],
        2026,
        songLimit: 1,
      );

      expect(months.keys, unorderedEquals(['2026-01', '2026-02']));
      final january = months['2026-01'] as Map<String, dynamic>;
      expect(january['totalSeconds'], 500);
      // Only the most played song is kept with a limit of 1.
      final songs = january['songs'] as Map<String, dynamic>;
      expect(songs.keys, ['n:artist one|first song']);
      expect(songs.values.single['playCount'], 2);
      expect(songs.values.single['seconds'], 300);
      final february = months['2026-02'] as Map<String, dynamic>;
      expect((february['songs'] as Map).keys, ['AAAAAAAAAAA']);
      expect((february['songs'] as Map).values.single['ytid'], 'AAAAAAAAAAA');
    });

    test('counts a song played in Musify and imported as one song', () {
      final musify = {
        '2026-01': {
          'totalSeconds': 600,
          'songs': {
            'yt1': {
              'ytid': 'yt1',
              'title': 'First Song',
              'artist': 'Artist One - Topic',
              'image': 'https://example.com/yt1.jpg',
              'playCount': 2,
              'seconds': 400,
            },
          },
        },
      };
      final spotify = importedListeningMonths([
        play('First Song (Remastered)', DateTime(2026, 1, 3)),
        play('First Song', DateTime(2026, 3, 3)),
        play('Other', DateTime(2026, 3, 4), artist: 'Artist Two'),
      ], 2026);

      final combined = combineListeningMonths(musify, [spotify]);
      final summary = buildWrappedSummary(combined, 2026);

      expect(summary.totalSeconds, 600 + 600);
      expect(summary.topSongs.first.song['ytid'], 'yt1');
      expect(summary.topSongs.first.song['image'], isNotNull);
      expect(summary.topSongs.first.plays, 4);
      expect(summary.topSongs, hasLength(2));
      // The Time Machine months are not changed.
      expect(musify['2026-01']!['totalSeconds'], 600);
    });
  });

  group('ListeningStatsService imports', () {
    late Directory dir;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('musify_history_import');
      Hive.init(dir.path);
      await Hive.openBox('settings');
      await Hive.openBox('user');
    });

    tearDown(() async {
      await Hive.close();
      await dir.delete(recursive: true);
    });

    test('keeps each source apart, replaces and removes it', () async {
      final service = ListeningStatsService(now: () => DateTime(2026, 12, 9));
      Map<String, dynamic> months(int seconds) => {
        '2025-12': {'totalSeconds': 1, 'songs': {}},
        '2026-03': {'totalSeconds': seconds, 'songs': {}},
      };

      await service.saveImportedMonths('spotify', months(100));
      await service.saveImportedMonths('deezer', months(50));
      await service.saveImportedMonths('spotify', months(300));

      final imported = service.importedYearMonths;
      expect(imported.keys, unorderedEquals(['spotify', 'deezer']));
      // Only the Wrapped year is read.
      expect(imported['spotify']!.keys, ['2026-03']);
      expect(imported['spotify']!['2026-03']['totalSeconds'], 300);
      expect(service.importedSources['spotify'], DateTime(2026, 12, 9));
      expect(service.isAnnualRecapAvailable, isTrue);

      await service.removeImportedSource('spotify');
      expect(service.importedYearMonths.keys, ['deezer']);

      await service.clearStats();
      expect(service.importedYearMonths, isEmpty);
    });
  });
}
