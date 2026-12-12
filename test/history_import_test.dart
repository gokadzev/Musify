import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/services/listening_stats_service.dart';
import 'package:musify/utilities/data_export_archive.dart';
import 'package:musify/utilities/listening_history_import.dart';
import 'package:musify/utilities/wrapped_utils.dart';

ListeningHistoryImport read(String name, [List<int>? bytes]) =>
    readListeningHistory(
      DataExportArchive.fromBytes({
        'export/$name':
            bytes ??
            File('test/fixtures/history_import/$name').readAsBytesSync(),
      }),
    );

/// A Deezer workbook: an unrelated sheet, then the listening history.
List<int> deezerWorkbook() {
  String row(List<String> cells) =>
      '<row>${cells.map((c) => '<c t="inlineStr"><is><t>$c</t></is></c>').join()}</row>';
  final sheet = [
    row(['Song Title', 'Artist', 'ISRC', 'Listening Time', 'Date']),
    row(['First Song', 'Artist One', 'ZZ1', '240', '2025-06-01 20:00:00']),
    row(['Short One', 'Artist One', 'ZZ2', '5', '2025-06-01 20:05:00']),
  ].join();
  final files = {
    'xl/workbook.xml':
        '<workbook><sheets><sheet name="1_account" r:id="rId1"/>'
        '<sheet name="10_listeningHistory" r:id="rId2"/></sheets></workbook>',
    'xl/_rels/workbook.xml.rels':
        '<Relationships><Relationship Id="rId1" Target="worksheets/a.xml"/>'
        '<Relationship Id="rId2" Target="worksheets/b.xml"/></Relationships>',
    'xl/worksheets/a.xml':
        '<worksheet><sheetData>${row(['Email'])}</sheetData></worksheet>',
    'xl/worksheets/b.xml':
        '<worksheet><sheetData>$sheet</sheetData></worksheet>',
  };
  final archive = Archive();
  files.forEach((name, xml) => archive.add(ArchiveFile.string(name, xml)));
  return ZipEncoder().encodeBytes(archive);
}

void main() {
  test('Spotify extended history, without podcasts and short plays', () {
    final result = read('Streaming_History_Audio_2025_0.json');
    final play = result.plays.single;
    expect(play.title, 'First Song');
    expect(play.album, 'Album One');
    expect(play.seconds, 210);
    // The timestamp is the end of the play.
    expect(play.playedAt, DateTime.utc(2025, 3, 1, 10).toLocal());
    expect(result.tooShort, 1);
    expect(result.skipped, 1);
  });

  test('Spotify one-year history', () {
    final result = read('StreamingHistory_music_0.json');
    expect(
      result.plays.single.playedAt,
      DateTime.utc(2025, 3, 1, 9, 59, 30).toLocal(),
    );
    expect(result.tooShort, 1);
  });

  test('Takeout JSON keeps YouTube Music only', () {
    final play = read('watch-history.json').plays.single;
    expect(play.youtubeId, 'AAAAAAAAAAA');
    expect(play.title, 'First Song');
    expect(play.artist, 'Artist One');
    expect(play.isDurationEstimated, isTrue);
  });

  test('Takeout HTML in English and French, with time zones', () {
    final plays = read('watch-history.html').plays;
    expect(plays.map((p) => p.title), ['First Song', 'Chanson & Quatre']);
    expect(plays.first.playedAt, DateTime.utc(2025, 4, 5, 18, 20).toLocal());
    expect(plays.last.playedAt, DateTime.utc(2025, 4, 6, 7).toLocal());
    expect(
      parseTakeoutHtmlDate('08.03.2026, 14:03:22'),
      DateTime(2026, 3, 8, 14, 3, 22),
    );
  });

  test('Deezer listening history sheet', () {
    final result = read('deezer-data.xlsx', deezerWorkbook());
    expect(result.plays.single.title, 'First Song');
    expect(result.plays.single.seconds, 240);
    expect(result.plays.single.playedAt, DateTime(2025, 6, 1, 20));
    expect(result.tooShort, 1);
  });

  test('a song imported from another service counts with the Musify song', () {
    final musify = {
      '2026-01': {
        'totalSeconds': 400,
        'songs': {
          'yt1': {
            'ytid': 'yt1',
            'title': 'First Song',
            'artist': 'Artist One - Topic',
            'playCount': 2,
            'seconds': 400,
          },
        },
      },
    };
    final spotify = importedListeningMonths([
      ImportedPlay(
        source: 'spotify',
        playedAt: DateTime(2026, 1, 3),
        seconds: 200,
        title: 'First Song (Remastered)',
        artist: 'Artist One',
      ),
    ], 2026);
    final summary = buildWrappedSummary(
      combineListeningMonths(musify, [spotify]),
      2026,
    );
    expect(summary.topSongs.single.song['ytid'], 'yt1');
    expect(summary.topSongs.single.plays, 3);
    expect(buildWrappedSummary(spotify, 2026).topSongMonthCount, 1);
  });

  group('imports', () {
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

    test(
      'importing a service again replaces it, and it can be removed',
      () async {
        final service = ListeningStatsService(now: () => DateTime(2026, 12, 9));
        Map<String, dynamic> months(int seconds) => {
          '2026-03': {'totalSeconds': seconds, 'songs': {}},
        };
        await service.saveImportedMonths('spotify', months(100));
        await service.saveImportedMonths('deezer', months(50));
        await service.saveImportedMonths('spotify', months(300));
        expect(
          service.importedYearMonths['spotify']!['2026-03']['totalSeconds'],
          300,
        );

        await service.removeImportedSource('spotify');
        expect(service.importedYearMonths.keys, ['deezer']);
      },
    );
  });
}
