import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/services/io_service.dart';
import 'package:musify/services/legacy_storage_service.dart';

void main() {
  late String oldDir;
  late String newDir;

  /// Writes a box the way 10.6.x did, directly in the documents folder.
  Future<void> writeBox(String dir, String name, Map<String, dynamic> data) {
    Hive.init(dir);
    return Hive.openBox(name).then((box) async {
      await box.putAll(data);
      await box.close();
    });
  }

  setUp(() async {
    oldDir = (await Directory.systemTemp.createTemp('musify_legacy')).path;
    newDir = '$oldDir/Musify';
    await Directory(newDir).create();
    applicationDirPath = newDir;
  });

  tearDown(() async {
    await Hive.close();
    await Directory(oldDir).delete(recursive: true);
  });

  Future<void> recover() async {
    Hive.init(newDir);
    await recoverLegacyStorage(oldDir: oldDir, newDir: newDir);
  }

  test('moves an old library into the Musify folder', () async {
    final audio = File('$oldDir/tracks/a.m4a');
    await audio.create(recursive: true);
    await writeBox(oldDir, 'user', {
      'likedSongs': [
        {'ytid': 'a'},
      ],
    });
    await writeBox(oldDir, 'userNoBackup', {
      'offlineSongs': [
        {'ytid': 'a', 'audioPath': audio.path},
      ],
    });

    await recover();

    expect(File('$oldDir/user.hive').existsSync(), isFalse);
    final user = await Hive.openBox('user');
    expect(user.get('likedSongs'), [
      {'ytid': 'a'},
    ]);
    final offline = (await Hive.openBox('userNoBackup')).get('offlineSongs');
    expect(offline.single['audioPath'], FilePaths.getAudioPath('a'));
    expect(File(FilePaths.getAudioPath('a')).existsSync(), isTrue);
    expect(audio.existsSync(), isFalse);
  });

  test('merges an old library with the box a newer version created', () async {
    await writeBox(oldDir, 'user', {
      'likedSongs': [
        {'ytid': 'old'},
        {'ytid': 'both'},
      ],
      'searchHistory': ['old query'],
    });
    await writeBox(oldDir, 'settings', {'themeMode': 'dark', 'language': 'fr'});
    await writeBox(newDir, 'user', {
      'likedSongs': [
        {'ytid': 'new'},
        {'ytid': 'both'},
      ],
    });
    await writeBox(newDir, 'settings', {'language': 'en'});

    await recover();

    final user = await Hive.openBox('user');
    expect((user.get('likedSongs') as List).map((song) => song['ytid']), [
      'new',
      'both',
      'old',
    ]);
    expect(user.get('searchHistory'), ['old query']);
    final settings = await Hive.openBox('settings');
    expect(settings.get('themeMode'), 'dark');
    expect(settings.get('language'), 'en');
    expect(File('$newDir/legacy_user.hive').existsSync(), isFalse);
  });

  test('runs only once', () async {
    await recover();
    await Hive.close();
    await writeBox(oldDir, 'user', {
      'searchHistory': ['late'],
    });

    await recover();

    expect((await Hive.openBox('user')).get('searchHistory'), isNull);
    expect(File('$oldDir/user.hive').existsSync(), isTrue);
  });

  test('mergeLegacyBox combines maps and keeps newer scalars', () {
    expect(
      mergeLegacyBox(
        {
          'stats': {'2026-10': 3, '2026-11': 1},
          'flag': true,
        },
        {
          'stats': {'2026-11': 2},
          'flag': false,
        },
      ),
      {
        'stats': {'2026-10': 3, '2026-11': 2},
        'flag': false,
      },
    );
  });
}
