import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/services/backup/auto_backup_service.dart';
import 'package:musify/services/backup/backup_archive.dart';

final _library = <String, Map<dynamic, dynamic>>{
  'user': {
    'likedSongs': [
      {'ytid': 'a', 'title': 'Song'},
    ],
  },
  'settings': {'themeIndex': 2},
};

void main() {
  test('a backup round-trips, in plain and with a password', () async {
    final plain = await encodeBackup(_library, appVersion: '1.0.0');
    expect(readBackupManifest(plain)['boxes'], ['user', 'settings']);
    expect(await decodeBackup(plain), _library);

    final key = await BackupKey.derive('correct horse');
    final sealed = await encodeBackup(_library, appVersion: '1.0.0', key: key);
    expect(isEncryptedBackup(readBackupManifest(sealed)), isTrue);
    await expectLater(
      decodeBackup(sealed, password: 'wrong'),
      throwsA(
        isA<BackupException>().having(
          (e) => e.reason,
          'reason',
          BackupFailure.wrongPassword,
        ),
      ),
    );
    expect(await decodeBackup(sealed, password: 'correct horse'), _library);
  });

  group('schedule', () {
    late Directory root;
    late Directory folder;
    final service = AutoBackupService.instance;

    List<String> backups() =>
        folder.listSync().map((f) => f.uri.pathSegments.last).toList();

    setUp(() async {
      root = await Directory.systemTemp.createTemp('musify_auto_backup');
      folder = await Directory('${root.path}/backups').create();
      Hive.init(root.path);
      await (await Hive.openBox('user')).putAll(_library['user']!);
      await (await Hive.openBox('settings')).putAll(_library['settings']!);
      await (await Hive.openBox('userNoBackup')).putAll({
        'autoBackup.enabled': true,
        'autoBackup.folder': {'uri': folder.path, 'name': 'backups'},
      });
      service.initialise();
    });

    tearDown(() async {
      service.stop();
      await Hive.close();
      await root.delete(recursive: true);
    });

    // First in this file: the service waits an hour after any attempt.
    test('runs only once the interval has passed', () async {
      final now = DateTime.now();
      await Hive.box('userNoBackup').put(
        'autoBackup.lastSuccess',
        now.subtract(const Duration(hours: 12)).toIso8601String(),
      );
      service.initialise();
      await service.runIfDue();
      expect(backups(), isEmpty);

      await Hive.box('userNoBackup').put(
        'autoBackup.lastSuccess',
        now.subtract(const Duration(hours: 25)).toIso8601String(),
      );
      service.initialise();
      await service.runIfDue();
      expect(backups(), hasLength(1));
    });

    test('keeps only the newest backups', () async {
      await service.setKeep(3);
      for (var day = 1; day <= 5; day++) {
        final name = AutoBackupService.backupFileName(DateTime(2026, 1, day));
        await File('${folder.path}/$name').writeAsString('old');
      }
      expect(await service.backUpNow(), isNull);
      expect(backups(), hasLength(3));
      expect(
        backups(),
        isNot(contains(endsWith('20260101-000000.musifybackup'))),
      );
    });
  });
}
