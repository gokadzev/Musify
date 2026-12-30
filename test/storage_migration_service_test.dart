import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:musify/services/storage_migration_service.dart';

void main() {
  late Directory root;
  late Directory oldDir;
  late Directory newDir;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('musify_storage_migration');
    oldDir = Directory('${root.path}/Documents');
    newDir = Directory('${oldDir.path}/Musify');
    await oldDir.create();
    await newDir.create();
  });

  tearDown(() async {
    await root.delete(recursive: true);
  });

  test('migrates legacy boxes when the new folder already exists', () async {
    final oldSettings = File('${oldDir.path}/settings.hive');
    final existingSettings = File('${newDir.path}/settings.hive');
    final oldUser = File('${oldDir.path}/user.hive');
    await oldSettings.writeAsString('legacy settings');
    await existingSettings.writeAsString('new empty settings');
    await oldUser.writeAsString('legacy user');

    await migrateLegacyBoxFiles(oldDir: oldDir.path, newDir: newDir.path);

    expect(await existingSettings.readAsString(), 'legacy settings');
    expect(
      await File('${existingSettings.path}.pre-migration').readAsString(),
      'new empty settings',
    );
    expect(
      await File('${newDir.path}/user.hive').readAsString(),
      'legacy user',
    );
    expect(await oldSettings.exists(), isFalse);
    expect(await oldUser.exists(), isFalse);
    expect(
      await needsStorageMigration(oldDir: oldDir.path, newDir: newDir.path),
      isTrue,
    );
  });

  test(
    'recovers legacy boxes even when an earlier run wrote the marker',
    () async {
      final oldSettings = File('${oldDir.path}/settings.hive');
      final existingSettings = File('${newDir.path}/settings.hive');
      await oldSettings.writeAsString('legacy settings');
      await existingSettings.writeAsString('empty box from earlier release');
      await markStorageMigrated(newDir.path);

      expect(
        await needsStorageMigration(oldDir: oldDir.path, newDir: newDir.path),
        isTrue,
      );
      await migrateLegacyBoxFiles(oldDir: oldDir.path, newDir: newDir.path);

      expect(await existingSettings.readAsString(), 'legacy settings');
      expect(
        await File('${existingSettings.path}.pre-migration').readAsString(),
        'empty box from earlier release',
      );
      expect(await File('${newDir.path}/.storage_migrated').exists(), isFalse);
    },
  );

  test(
    'does not touch either location after migration is marked complete',
    () async {
      final newSettings = File('${newDir.path}/settings.hive');
      await newSettings.writeAsString('new');
      await markStorageMigrated(newDir.path);

      await migrateLegacyBoxFiles(oldDir: oldDir.path, newDir: newDir.path);

      expect(await newSettings.readAsString(), 'new');
      expect(await File('${newSettings.path}.pre-migration').exists(), isFalse);
      expect(
        await needsStorageMigration(oldDir: oldDir.path, newDir: newDir.path),
        isFalse,
      );
    },
  );

  test('retry after a partial migration leaves both targets recoverable', () async {
    final oldSettings = File('${oldDir.path}/settings.hive');
    final oldUser = File('${oldDir.path}/user.hive');
    await oldSettings.writeAsString('new settings');
    await oldUser.writeAsString('new user');
    await File('${newDir.path}/settings.hive').writeAsString('old settings');

    await migrateLegacyBoxFiles(oldDir: oldDir.path, newDir: newDir.path);

    expect(await File('${newDir.path}/settings.hive').readAsString(), 'new settings');
    expect(await File('${newDir.path}/settings.hive.pre-migration').readAsString(), 'old settings');
    expect(await File('${newDir.path}/user.hive').readAsString(), 'new user');
    expect(await oldSettings.exists(), isFalse);
    expect(await oldUser.exists(), isFalse);

    await markStorageMigrated(newDir.path);
    await migrateLegacyBoxFiles(oldDir: oldDir.path, newDir: newDir.path);
    expect(await File('${newDir.path}/settings.hive').readAsString(), 'new settings');
  });

  test('same-directory migration is a no-op', () async {
    final file = File('${oldDir.path}/settings.hive');
    await file.writeAsString('unchanged');

    expect(
      await needsStorageMigration(
        oldDir: oldDir.path,
        newDir: oldDir.path,
      ),
      isFalse,
    );
    await migrateLegacyBoxFiles(
      oldDir: oldDir.path,
      newDir: oldDir.path,
    );
    expect(await file.readAsString(), 'unchanged');
  });
}
