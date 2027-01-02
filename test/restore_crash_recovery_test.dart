import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/local_sync/restore_guard.dart';
import 'package:musify/services/storage_migration_service.dart';

final class MemoryFile extends PlatformFile {
  MemoryFile(this.name, this.data);
  @override
  final String name;
  final Uint8List data;
  @override
  Uri get uri => Uri.parse('memory:///$name');
  @override
  Never get xFile => throw UnimplementedError();
  @override
  int? lengthSync() => data.length;
  @override
  Future<int?> length() async => data.length;
  @override
  Future<Uint8List> readAsBytes() async => data;
  @override
  Stream<Uint8List> readAsByteStream() => Stream.value(data);
}

class FakePicker extends FilePickerPlatform {
  FakePicker(this.files);
  final List<PlatformFile> files;
  @override
  Future<List<PlatformFile>> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async => files;
}

const originalUser = {
  'likedSongs': ['original'],
};
const restoredUser = {
  'likedSongs': ['restored'],
};
const localSync = {
  'localSyncEnabled': true,
  'localSyncAutomatic': false,
  'localSyncCategories': ['favourites'],
  'localSyncLastSyncedAt': '2026-01-01T00:00:00.000Z',
};
const originalSettings = {'theme': 'light', ...localSync};
const backupSettings = {
  'theme': 'dark',
  'localSyncEnabled': false,
  'localSyncAutomatic': true,
  'localSyncCategories': ['recap'],
  'localSyncLastSyncedAt': '2020-01-01T00:00:00.000Z',
};
const restoredSettings = {'theme': 'dark', ...localSync};

const restoreFileNames = [
  'user.hive',
  'settings.hive',
  'usernobackup.hive',
  'user.hive.restore.tmp',
  'user.hive.restore.bak',
  'settings.hive.restore.tmp',
  'settings.hive.restore.bak',
  'backup-restore.pending',
];

void main() {
  late Directory root;
  late FilePickerPlatform originalPicker;
  var counter = 0;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('restore_crash_test');
    originalPicker = FilePickerPlatform.instance;
  });
  tearDown(() async {
    restoreFault = null;
    FilePickerPlatform.instance = originalPicker;
    await Hive.close();
    await root.delete(recursive: true);
  });

  Future<Directory> freshDir(String label) =>
      Directory('${root.path}/${label}_${counter++}').create();

  /// Bytes of a real Hive box holding [entries].
  Future<Uint8List> boxBytes(
    String boxName,
    Map<String, dynamic> entries,
  ) async {
    final seedDir = await freshDir('seed');
    Hive.init(seedDir.path);
    final box = await Hive.openBox(boxName);
    await box.putAll(entries);
    await box.flush();
    final bytes = await File(box.path!).readAsBytes();
    await Hive.close();
    return bytes;
  }

  Future<Map<String, Uint8List>> snapshotDir(Directory dir) async {
    final snapshot = <String, Uint8List>{};
    for (final name in restoreFileNames) {
      final file = File('${dir.path}/$name');
      if (await file.exists()) snapshot[name] = await file.readAsBytes();
    }
    return snapshot;
  }

  Future<Directory> writeSnapshot(Map<String, Uint8List> snapshot) async {
    final dir = await freshDir('replay');
    for (final entry in snapshot.entries) {
      await File('${dir.path}/${entry.key}')
          .writeAsBytes(entry.value, flush: true);
    }
    return dir;
  }

  /// Opens the boxes the way startup does after recovery and reads them.
  Future<({Map user, Map settings, bool marker})> readState(
    Directory dir,
  ) async {
    Hive.init(dir.path);
    final user = await Hive.openBox('user');
    final settings = await Hive.openBox('settings');
    final store = await Hive.openBox('userNoBackup');
    final state = (
      user: {for (final key in user.keys) key: user.get(key)},
      settings: {for (final key in settings.keys) key: settings.get(key)},
      marker: store.containsKey(storageRestorePendingKey),
    );
    await Hive.close();
    return state;
  }

  Future<void> expectNoRestoreFiles(Directory dir) async {
    for (final name in restoreFileNames.skip(3)) {
      expect(
        await File('${dir.path}/$name').exists(),
        isFalse,
        reason: '$name should be gone',
      );
    }
  }

  Future<BuildContext> contextFor(WidgetTester tester) async {
    late BuildContext result;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [
          AppLocalizations.delegate,
          ...GlobalMaterialLocalizations.delegates,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) {
            result = context;
            return const SizedBox();
          },
        ),
      ),
    );
    return result;
  }

  /// A live app directory with the original boxes open, as restoreData
  /// finds it.
  Future<Directory> setUpApp({bool markerPending = false}) async {
    final dir = await freshDir('app');
    Hive.init(dir.path);
    final user = await Hive.openBox('user');
    await user.putAll(originalUser);
    final settings = await Hive.openBox('settings');
    await settings.putAll(originalSettings);
    final store = await Hive.openBox('userNoBackup');
    if (markerPending) await store.put(storageRestorePendingKey, true);
    await user.flush();
    await settings.flush();
    await store.flush();
    return dir;
  }

  void pickBackup(Uint8List userBytes, Uint8List settingsBytes) {
    FilePickerPlatform.instance = FakePicker([
      MemoryFile('user.hive', userBytes),
      MemoryFile('settings.hive', settingsBytes),
    ]);
  }

  /// Runs a restore while snapshotting the directory at every stage, then
  /// replays each snapshot as a crash at that point: recovery must land
  /// on the original pair before the commit point and the restored pair
  /// after it, never a mix and never an empty library.
  Future<void> crashMatrix(
    BuildContext context, {
    required Uint8List settingsBackup,
    required Map<String, dynamic> settingsAfter,
  }) async {
    final userBackup = await boxBytes('user', restoredUser);
    final dir = await setUpApp();
    pickBackup(userBackup, settingsBackup);
    final snapshots = <String, Map<String, Uint8List>>{
      'initial': await snapshotDir(dir),
    };
    restoreFault = (stage) async {
      snapshots[stage] = await snapshotDir(dir);
    };
    final result = await restoreData(context);
    restoreFault = null;
    expect(result.success, isTrue, reason: result.message);
    expect(Hive.box('user').get('likedSongs'), ['restored']);
    await Hive.close();

    const originalStages = [
      'initial',
      'staged:user',
      'staged:settings',
      'marker',
      'pending',
      'bakMoved:user',
      'restored:user',
      'bakMoved:settings',
      'restored:settings',
      'deviceSettingsApplied',
      'pendingRemoval',
    ];
    const restoredStages = ['committed', 'cleaned'];
    expect(snapshots.keys, containsAll([...originalStages, ...restoredStages]));

    for (final stage in [...originalStages, ...restoredStages]) {
      final replayDir = await writeSnapshot(snapshots[stage]!);
      Hive.init(replayDir.path);
      await recoverInterruptedRestore(replayDir.path);
      await Hive.close();
      final state = await readState(replayDir);
      final expectRestored = restoredStages.contains(stage);
      expect(
        state.user,
        expectRestored ? restoredUser : originalUser,
        reason: 'user after crash at $stage',
      );
      expect(
        state.settings,
        expectRestored ? settingsAfter : originalSettings,
        reason: 'settings after crash at $stage',
      );
      // A rolled-back restore clears its own sync marker. A crash
      // between writing that marker and the pending file ('marker')
      // leaves it for a baseline reconciliation, which is safe, and a
      // committed restore keeps it for the same reconciliation.
      expect(
        state.marker,
        expectRestored || stage == 'marker',
        reason: 'marker after crash at $stage',
      );
      await expectNoRestoreFiles(replayDir);
    }
  }

  testWidgets('crash at every restore stage lands on one consistent pair', (
    tester,
  ) async {
    final context = await contextFor(tester);
    await tester.runAsync(() async {
      final settingsBackup = await boxBytes('settings', backupSettings);
      await crashMatrix(
        context,
        settingsBackup: settingsBackup,
        settingsAfter: restoredSettings,
      );
    });
  });

  testWidgets('crash matrix with an empty settings backup', (tester) async {
    final context = await contextFor(tester);
    await tester.runAsync(() async {
      await crashMatrix(
        context,
        settingsBackup: Uint8List(0),
        // Only this device's sync settings survive an empty backup.
        settingsAfter: localSync,
      );
    });
  });

  testWidgets('a failure at every pre-commit stage rolls both boxes back', (
    tester,
  ) async {
    final context = await contextFor(tester);
    await tester.runAsync(() async {
      final userBackup = await boxBytes('user', restoredUser);
      final settingsBackup = await boxBytes('settings', backupSettings);
      for (final stage in [
        'staged:user',
        'staged:settings',
        'marker',
        'pending',
        'bakMoved:user',
        'restored:user',
        'bakMoved:settings',
        'restored:settings',
        'deviceSettingsApplied',
        'pendingRemoval',
      ]) {
        final dir = await setUpApp();
        pickBackup(userBackup, settingsBackup);
        var changed = false;
        restoreFault = (current) async {
          if (current == stage) throw StateError(stage);
        };
        final result = await restoreData(
          context,
          onStorageChanged: (value) => changed = value,
        );
        restoreFault = null;
        expect(result.success, isFalse, reason: stage);
        expect(changed, isFalse, reason: 'changed after failure at $stage');
        expect(Hive.box('user').get('likedSongs'), ['original'], reason: stage);
        expect(Hive.box('settings').get('theme'), 'light', reason: stage);
        expect(
          Hive.box('settings').get('localSyncEnabled'),
          isTrue,
          reason: stage,
        );
        expect(
          Hive.box('userNoBackup').containsKey(storageRestorePendingKey),
          isFalse,
          reason: 'marker after failure at $stage',
        );
        await Hive.close();
        await expectNoRestoreFiles(dir);
      }
    });
  });

  testWidgets('a failure after commit reports the restored state', (
    tester,
  ) async {
    final context = await contextFor(tester);
    await tester.runAsync(() async {
      final userBackup = await boxBytes('user', restoredUser);
      final settingsBackup = await boxBytes('settings', backupSettings);
      for (final stage in ['committed', 'cleaned']) {
        final dir = await setUpApp();
        pickBackup(userBackup, settingsBackup);
        var changed = false;
        restoreFault = (current) async {
          if (current == stage) throw StateError(stage);
        };
        final result = await restoreData(
          context,
          onStorageChanged: (value) => changed = value,
        );
        restoreFault = null;
        expect(result.success, isFalse, reason: stage);
        expect(changed, isTrue, reason: stage);
        expect(Hive.box('user').get('likedSongs'), ['restored'], reason: stage);
        expect(Hive.box('settings').get('theme'), 'dark', reason: stage);
        expect(
          Hive.box('settings').get('localSyncEnabled'),
          isTrue,
          reason: stage,
        );
        await Hive.close();
        // Startup recovery cleans any originals the interruption left.
        Hive.init(dir.path);
        await recoverInterruptedRestore(dir.path);
        await Hive.close();
        await expectNoRestoreFiles(dir);
        final state = await readState(dir);
        expect(state.user, restoredUser, reason: stage);
        expect(state.settings, restoredSettings, reason: stage);
        expect(state.marker, isTrue, reason: stage);
      }
    });
  });

  testWidgets('rollback keeps a sync marker that was already pending', (
    tester,
  ) async {
    final context = await contextFor(tester);
    await tester.runAsync(() async {
      final userBackup = await boxBytes('user', restoredUser);
      final settingsBackup = await boxBytes('settings', backupSettings);
      final dir = await setUpApp(markerPending: true);
      pickBackup(userBackup, settingsBackup);
      Map<String, Uint8List>? snapshot;
      restoreFault = (stage) async {
        if (stage == 'restored:settings') snapshot = await snapshotDir(dir);
      };
      final result = await restoreData(context);
      restoreFault = null;
      expect(result.success, isTrue, reason: result.message);
      await Hive.close();

      final replayDir = await writeSnapshot(snapshot!);
      Hive.init(replayDir.path);
      await recoverInterruptedRestore(replayDir.path);
      await Hive.close();
      final state = await readState(replayDir);
      expect(state.user, originalUser);
      expect(state.settings, originalSettings);
      expect(state.marker, isTrue);
      await expectNoRestoreFiles(replayDir);
    });
  });

  testWidgets('a restore refuses to start over an unfinished one', (
    tester,
  ) async {
    final context = await contextFor(tester);
    await tester.runAsync(() async {
      final userBackup = await boxBytes('user', restoredUser);
      final settingsBackup = await boxBytes('settings', backupSettings);
      final dir = await setUpApp();
      await File('${dir.path}/backup-restore.pending')
          .writeAsString('0', flush: true);
      pickBackup(userBackup, settingsBackup);
      final result = await restoreData(context);
      expect(result.success, isFalse);
      expect(Hive.box('user').get('likedSongs'), ['original']);
      expect(Hive.box('settings').get('theme'), 'light');
      await Hive.close();
      expect(await File('${dir.path}/backup-restore.pending').exists(), isTrue);
    });
  });

  testWidgets('a stale restore copy that cannot be deleted aborts the '
      'restore before it starts', (tester) async {
    final context = await contextFor(tester);
    await tester.runAsync(() async {
      final userBackup = await boxBytes('user', restoredUser);
      final settingsBackup = await boxBytes('settings', backupSettings);
      final dir = await setUpApp();
      // A directory at the stale copy's path stands in for a locked
      // leftover file: deleting it fails, and on Windows renaming the
      // live file onto it would fail too, after which rollback would
      // install the stale copy over the live library.
      await Directory('${dir.path}/settings.hive.restore.bak').create();
      pickBackup(userBackup, settingsBackup);
      final stages = <String>[];
      restoreFault = (stage) async => stages.add(stage);
      final result = await restoreData(context);
      restoreFault = null;
      expect(result.success, isFalse);
      expect(stages, isNot(contains('marker')));
      expect(stages, isNot(contains('pending')));
      expect(Hive.box('user').get('likedSongs'), ['original']);
      expect(Hive.box('settings').get('theme'), 'light');
      expect(
        Hive.box('userNoBackup').containsKey(storageRestorePendingKey),
        isFalse,
      );
      await Hive.close();
      expect(
        await File('${dir.path}/backup-restore.pending').exists(),
        isFalse,
      );
      expect(await File('${dir.path}/user.hive.restore.tmp').exists(), isFalse);
      expect(
        await Directory('${dir.path}/settings.hive.restore.bak').exists(),
        isTrue,
      );
    });
  });

  group('restore recovery before storage migration', () {
    Future<void> writeBox(
      Directory dir,
      String name,
      Map<String, dynamic> entries, {
      String suffix = '',
    }) async {
      await File('${dir.path}/$name.hive$suffix')
          .writeAsBytes(await boxBytes(name, entries), flush: true);
    }

    test('a pending restore in the new folder rolls back before the '
        'legacy library migrates over it', () async {
      final oldDir = await freshDir('documents');
      final newDir = await Directory('${oldDir.path}/Musify').create();
      await writeBox(oldDir, 'user', {
        'likedSongs': ['legacy'],
      });
      await writeBox(oldDir, 'settings', {'theme': 'legacy'});
      await writeBox(newDir, 'user', restoredUser);
      await writeBox(newDir, 'user', originalUser, suffix: '.restore.bak');
      await writeBox(newDir, 'settings', backupSettings);
      await writeBox(
        newDir,
        'settings',
        originalSettings,
        suffix: '.restore.bak',
      );
      await File('${newDir.path}/backup-restore.pending')
          .writeAsString('0', flush: true);

      final markerClearOwed = await recoverInterruptedRestoreBeforeMigration(
        oldDir: oldDir.path,
        newDir: newDir.path,
        migrationNeeded: true,
      );
      await migrateLegacyBoxFiles(oldDir: oldDir.path, newDir: newDir.path);

      // The legacy library migrated intact; the rolled-back original is
      // what migration preserved, not the half-restored pair, and no
      // pending file or copies were stranded in either folder.
      final state = await readState(newDir);
      expect(state.user['likedSongs'], ['legacy']);
      expect(state.settings['theme'], 'legacy');
      final preservedDir = await freshDir('preserved');
      await File('${newDir.path}/user.hive.pre-migration')
          .copy('${preservedDir.path}/user.hive');
      expect((await readState(preservedDir)).user, originalUser);
      expect(markerClearOwed, isTrue);
      await expectNoRestoreFiles(newDir);
      await expectNoRestoreFiles(oldDir);
      expect(await File('${oldDir.path}/user.hive').exists(), isFalse);
    });

    test('a pending restore in the old folder is settled before its '
        'boxes migrate', () async {
      final oldDir = await freshDir('documents');
      final newDir = await Directory('${oldDir.path}/Musify').create();
      await writeBox(oldDir, 'user', restoredUser);
      await writeBox(oldDir, 'user', originalUser, suffix: '.restore.bak');
      await writeBox(oldDir, 'settings', backupSettings);
      await writeBox(
        oldDir,
        'settings',
        originalSettings,
        suffix: '.restore.bak',
      );
      await File('${oldDir.path}/backup-restore.pending')
          .writeAsString('0', flush: true);

      await recoverInterruptedRestoreBeforeMigration(
        oldDir: oldDir.path,
        newDir: newDir.path,
        migrationNeeded: true,
      );
      await migrateLegacyBoxFiles(oldDir: oldDir.path, newDir: newDir.path);

      final state = await readState(newDir);
      expect(state.user, originalUser);
      expect(state.settings, originalSettings);
      await expectNoRestoreFiles(newDir);
      await expectNoRestoreFiles(oldDir);
    });
  });

  group('states left by builds without a pending file', () {
    Future<Directory> writeFiles(Map<String, Uint8List> files) async {
      final dir = await freshDir('legacy');
      for (final entry in files.entries) {
        await File('${dir.path}/${entry.key}')
            .writeAsBytes(entry.value, flush: true);
      }
      return dir;
    }

    test('a missing box recovers its staged copy', () async {
      final dir = await writeFiles({
        'user.hive.restore.tmp': await boxBytes('user', restoredUser),
        'user.hive.restore.bak': await boxBytes('user', originalUser),
        'settings.hive': await boxBytes('settings', originalSettings),
      });
      await recoverInterruptedRestore(dir.path);
      final state = await readState(dir);
      expect(state.user, restoredUser);
      await expectNoRestoreFiles(dir);
    });

    test('a missing box falls back to its original when the staged copy '
        'is not valid', () async {
      final dir = await writeFiles({
        'user.hive.restore.tmp': Uint8List.fromList([1, 2, 3]),
        'user.hive.restore.bak': await boxBytes('user', originalUser),
        'settings.hive': await boxBytes('settings', originalSettings),
      });
      await recoverInterruptedRestore(dir.path);
      final state = await readState(dir);
      expect(state.user, originalUser);
      await expectNoRestoreFiles(dir);
    });

    test('an empty staged settings file is installed, not skipped', () async {
      final dir = await writeFiles({
        'user.hive': await boxBytes('user', originalUser),
        'settings.hive.restore.tmp': Uint8List(0),
        'settings.hive.restore.bak': await boxBytes(
          'settings',
          originalSettings,
        ),
      });
      await recoverInterruptedRestore(dir.path);
      expect(await File('${dir.path}/settings.hive').length(), 0);
      await expectNoRestoreFiles(dir);
    });

    test('a staged copy beside an empty live file without its original '
        'is a leftover, not an install', () async {
      final dir = await writeFiles({
        'user.hive': await boxBytes('user', originalUser),
        'settings.hive': Uint8List(0),
        'settings.hive.restore.tmp': await boxBytes('settings', backupSettings),
      });
      await recoverInterruptedRestore(dir.path);
      expect(await File('${dir.path}/settings.hive').length(), 0);
      await expectNoRestoreFiles(dir);
    });

    test('a zero-byte user file recovers its original beside it', () async {
      final dir = await writeFiles({
        'user.hive': Uint8List(0),
        'user.hive.restore.bak': await boxBytes('user', originalUser),
        'settings.hive': await boxBytes('settings', originalSettings),
      });
      await recoverInterruptedRestore(dir.path);
      final state = await readState(dir);
      expect(state.user, originalUser);
      await expectNoRestoreFiles(dir);
    });

    test('leftover copies beside whole live files are removed', () async {
      final dir = await writeFiles({
        'user.hive': await boxBytes('user', restoredUser),
        'user.hive.restore.bak': await boxBytes('user', originalUser),
        'settings.hive': await boxBytes('settings', restoredSettings),
        'settings.hive.restore.tmp': await boxBytes('settings', backupSettings),
      });
      await recoverInterruptedRestore(dir.path);
      final state = await readState(dir);
      expect(state.user, restoredUser);
      expect(state.settings, restoredSettings);
      await expectNoRestoreFiles(dir);
    });

    test('invalid copies for a missing box block recovery untouched', () async {
      final dir = await writeFiles({
        'user.hive.restore.tmp': Uint8List(0),
        'user.hive.restore.bak': Uint8List.fromList([1, 2, 3]),
        'settings.hive': await boxBytes('settings', originalSettings),
      });
      final before = await snapshotDir(dir);
      await expectLater(recoverInterruptedRestore(dir.path), throwsStateError);
      expect(await snapshotDir(dir), before);
    });

    test('a damaged live file keeps its rescue copies and blocks', () async {
      final dir = await writeFiles({
        'user.hive': Uint8List.fromList([1, 2, 3, 4, 5]),
        'user.hive.restore.bak': await boxBytes('user', originalUser),
        'settings.hive': await boxBytes('settings', originalSettings),
      });
      final before = await snapshotDir(dir);
      await expectLater(recoverInterruptedRestore(dir.path), throwsStateError);
      expect(await snapshotDir(dir), before);
    });

    test('a pending restore whose original is gone blocks untouched', () async {
      final dir = await writeFiles({
        'backup-restore.pending': Uint8List.fromList('0'.codeUnits),
        'user.hive.restore.tmp': await boxBytes('user', restoredUser),
        'settings.hive': await boxBytes('settings', backupSettings),
        'settings.hive.restore.bak': await boxBytes(
          'settings',
          originalSettings,
        ),
      });
      final before = await snapshotDir(dir);
      Hive.init(dir.path);
      await expectLater(recoverInterruptedRestore(dir.path), throwsStateError);
      expect(await snapshotDir(dir), before);
    });

    test('no files at all is a fresh start, not an error', () async {
      final dir = await freshDir('empty');
      await recoverInterruptedRestore(dir.path);
      expect(await dir.list().toList(), isEmpty);
    });
  });
}
