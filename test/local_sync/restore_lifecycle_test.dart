import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/library_merge_service.dart';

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

void main() {
  late Directory dir;
  late FilePickerPlatform originalPicker;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('restore_changed_test');
    Hive.init(dir.path);
    await Hive.openBox('user');
    await Hive.openBox('userNoBackup');
    await Hive.openBox('settings');
    await Hive.box('user').put('likedSongs', ['original']);
    originalPicker = FilePickerPlatform.instance;
  });
  tearDown(() async {
    restoreFault = null;
    LibraryMergeService.fault = null;
    FilePickerPlatform.instance = originalPicker;
    await Hive.close();
    await dir.delete(recursive: true);
  });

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

  testWidgets('a cancelled picker leaves the storage-change flag untouched', (
    tester,
  ) async {
    FilePickerPlatform.instance = FakePicker([]);
    final context = await contextFor(tester);
    var changed = false;
    final result = await restoreData(
      context,
      onStorageChanged: (value) => changed = value,
    );
    expect(result.success, isFalse);
    expect(changed, isFalse);
    expect(Hive.box('user').get('likedSongs'), ['original']);
  });

  testWidgets('a successful restore reports changed storage', (tester) async {
    await tester.runAsync(() async {
      final sourceUser = await Hive.openBox('sourceuser');
      await sourceUser.put('likedSongs', ['restored']);
      await sourceUser.flush();
      final userBytes = await File(sourceUser.path!).readAsBytes();
      final sourceSettings = await Hive.openBox('sourcesettings');
      await sourceSettings.put('theme', 'dark');
      await sourceSettings.flush();
      final settingsBytes = await File(sourceSettings.path!).readAsBytes();
      FilePickerPlatform.instance = FakePicker([
        MemoryFile('user.hive', userBytes),
        MemoryFile('settings.hive', settingsBytes),
      ]);
    });
    final context = await contextFor(tester);
    var changed = false;
    final result = await tester.runAsync(
      () => restoreData(context, onStorageChanged: (value) => changed = value),
    );
    expect(result!.success, isTrue);
    expect(changed, isTrue);
    expect(Hive.box('user').get('likedSongs'), ['restored']);
  });

  testWidgets('merge adds backup songs and playlists without replacing data', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final user = Hive.box('user');
      await user.putAll({
        'likedSongs': [
          {
            'ytid': 'shared',
            'title': 'Local',
            'audioPath': '/local/audio',
            'hasLocalArtwork': true,
          },
        ],
        'likedPlaylists': [
          {'ytid': 'local-playlist', 'downloadedAt': 123, 'isOffline': true},
        ],
        'customPlaylists': [
          {
            'ytid': 'shared-playlist',
            'title': 'Same name',
            'source': 'user-created',
            'list': [
              {'ytid': 'local'},
              {'ytid': 'local'},
            ],
          },
        ],
        'searchHistory': ['keep'],
      });
      await Hive.box('settings').put('theme', 'local');
      await Hive.box('userNoBackup').put('localSyncBaselineV2', {
        'likedSongs': ['baseline'],
      });
      final source = await Hive.openBox('sourceuser');
      await source.putAll({
        'likedSongs': [
          {'ytid': 'shared', 'title': 'Backup'},
          {
            'ytid': 'new',
            'audioPath': '/other/device',
            'hasLocalArtwork': true,
            'title': 'New',
          },
          {'ytid': 'new', 'title': 'Duplicate'},
        ],
        'customPlaylists': [
          {
            'ytid': 'shared-playlist',
            'title': 'Backup name',
            'source': 'user-created',
            'list': [
              {'ytid': 'local'},
              {'ytid': 'new'},
            ],
          },
          {
            'ytid': 'different-playlist',
            'title': 'Same name',
            'source': 'user-created',
            'list': [
              {'ytid': 'new'},
              {'ytid': 'new'},
            ],
          },
        ],
        'playlistFolders': [
          {
            'id': 'folder',
            'playlists': [
              {
                'ytid': 'shared-playlist',
                'source': 'user-created',
                'list': [
                  {'ytid': 'folder-song'},
                ],
              },
            ],
          },
        ],
        'likedPlaylists': [
          {
            'ytid': 'imported-playlist',
            'downloadedAt': 456,
            'isOffline': true,
            'list': [
              {'ytid': 'new', 'audioPath': '/other/device'},
              {'ytid': 'new'},
            ],
          },
        ],
        'searchHistory': ['not imported'],
      });
      await source.flush();
      FilePickerPlatform.instance = FakePicker([
        MemoryFile('user.hive', await File(source.path!).readAsBytes()),
      ]);
    });
    final context = await contextFor(tester);
    var changed = false;
    for (var i = 0; i < 2; i++) {
      final result = await tester.runAsync(
        () => restoreData(
          context,
          mode: BackupRestoreMode.merge,
          onStorageChanged: (value) => changed = value,
        ),
      );
      expect(result!.success, isTrue, reason: result.message);
    }
    final user = Hive.box('user');
    final liked = user.get('likedSongs') as List;
    expect(liked.map((song) => song['ytid']), ['shared', 'new']);
    expect(liked.first['title'], 'Local');
    expect(liked.first['audioPath'], '/local/audio');
    expect(liked.first['hasLocalArtwork'], isTrue);
    expect(liked.last.containsKey('audioPath'), isFalse);
    expect(liked.last.containsKey('hasLocalArtwork'), isFalse);
    final likedPlaylists = user.get('likedPlaylists') as List;
    expect(likedPlaylists.first['downloadedAt'], 123);
    expect(likedPlaylists.first['isOffline'], isTrue);
    expect(likedPlaylists.last.containsKey('downloadedAt'), isFalse);
    expect(likedPlaylists.last.containsKey('isOffline'), isFalse);
    expect(likedPlaylists.last['list'], [
      {'ytid': 'new'},
    ]);
    final playlists = user.get('customPlaylists') as List;
    expect(playlists.map((playlist) => playlist['ytid']), [
      'shared-playlist',
      'different-playlist',
    ]);
    expect((playlists.first['list'] as List).map((song) => song['ytid']), [
      'local',
      'local',
      'new',
      'folder-song',
    ]);
    expect((playlists.last['list'] as List).length, 1);
    expect(user.get('searchHistory'), ['keep']);
    expect(Hive.box('settings').get('theme'), 'local');
    expect(Hive.box('userNoBackup').get('localSyncBaselineV2'), {
      'likedSongs': ['baseline'],
    });
    expect(changed, isFalse);
  });

  testWidgets('merge rejects corrupt backups without changing the library', (
    tester,
  ) async {
    FilePickerPlatform.instance = FakePicker([
      MemoryFile('user.hive', Uint8List.fromList([1, 2, 3])),
    ]);
    final context = await contextFor(tester);
    final result = await tester.runAsync(
      () => restoreData(context, mode: BackupRestoreMode.merge),
    );
    expect(result!.success, isFalse);
    expect(Hive.box('user').get('likedSongs'), ['original']);
  });

  testWidgets('failed merge rolls back library writes', (tester) async {
    await tester.runAsync(() async {
      await Hive.box('user').put('likedSongs', [
        {'ytid': 'local'},
      ]);
      final source = await Hive.openBox('sourceuser');
      await source.put('likedSongs', [
        {'ytid': 'backup'},
      ]);
      await source.flush();
      FilePickerPlatform.instance = FakePicker([
        MemoryFile('user.hive', await File(source.path!).readAsBytes()),
      ]);
    });

    LibraryMergeService.fault = (stage) async {
      if (stage == 'backupWritten') throw StateError('injected failure');
    };
    final context = await contextFor(tester);
    final result = await tester.runAsync(
      () => restoreData(context, mode: BackupRestoreMode.merge),
    );
    expect(result!.success, isFalse);
    expect(Hive.box('user').get('likedSongs'), [
      {'ytid': 'local'},
    ]);
    expect(
      Hive.box('userNoBackup').containsKey('localSyncPendingMergeV2'),
      isFalse,
    );
  });
  test('a concurrent edit matching the intended merge is not rolled back', () async {
    final user = Hive.box('user');
    await user.put('likedSongs', [
      {'ytid': 'local'},
    ]);
    LibraryMergeService.fault = (stage) async {
      if (stage == 'backupPrepared') {
        await user.put('likedSongs', [
          {'ytid': 'local'},
          {'ytid': 'backup'},
        ]);
      }
    };
    await expectLater(
      LibraryMergeService.mergeBackup({
        'likedSongs': [
          {'ytid': 'backup'},
        ],
      }),
      throwsStateError,
    );
    expect(user.get('likedSongs'), [
      {'ytid': 'local'},
      {'ytid': 'backup'},
    ]);
    expect(
      Hive.box('userNoBackup').containsKey('localSyncPendingMergeV2'),
      isFalse,
    );
  });

  for (final entry in {
    'customPlaylists': {'title': 'Missing ID', 'list': []},
    'likedPlaylists': {'title': 'Missing ID'},
    'playlistFolders': {'name': 'Missing ID', 'playlists': []},
  }.entries) {
    test('merge rejects ${entry.key} without IDs without writing', () async {
      final user = Hive.box('user');
      await expectLater(
        LibraryMergeService.mergeBackup({
          'likedSongs': [
            {'ytid': 'backup'},
          ],
          entry.key: [entry.value],
        }),
        throwsFormatException,
      );
      expect(user.get('likedSongs'), ['original']);
    });
  }
  for (final failRollback in [false, true]) {
    testWidgets(
      'a failed restore reports whether rollback failed: $failRollback',
      (tester) async {
        await tester.runAsync(() async {
          final sourceUser = await Hive.openBox('sourceuser');
          await sourceUser.put('likedSongs', ['restored']);
          await sourceUser.flush();
          final sourceSettings = await Hive.openBox('sourcesettings');
          await sourceSettings.put('theme', 'dark');
          await sourceSettings.flush();
          FilePickerPlatform.instance = FakePicker([
            MemoryFile('user.hive', await File(sourceUser.path!).readAsBytes()),
            MemoryFile(
              'settings.hive',
              await File(sourceSettings.path!).readAsBytes(),
            ),
          ]);
        });
        final context = await contextFor(tester);
        var changed = false;
        restoreFault = (stage) async {
          if (stage == 'restored:user' ||
              (failRollback && stage == 'rollback:user')) {
            throw StateError(stage);
          }
        };
        final result = await tester.runAsync(
          () => restoreData(
            context,
            onStorageChanged: (value) => changed = value,
          ),
        );
        expect(result!.success, isFalse);
        expect(changed, failRollback);
        if (failRollback) {
          // A mixed pair is never reopened: the restore stays pending
          // and the boxes stay closed until startup recovery settles
          // them back on the original pair.
          expect(Hive.isBoxOpen('user'), isFalse);
          await tester.runAsync(() async {
            restoreFault = null;
            final directory = File(Hive.box('userNoBackup').path!).parent.path;
            await recoverInterruptedRestore(directory);
            await Hive.openBox('user');
            await Hive.openBox('settings');
          });
        }
        expect(Hive.box('user').get('likedSongs'), ['original']);
      },
    );
  }
}
