import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/constants/clients.dart';
import 'package:musify/services/common_services.dart';
import 'package:musify/services/io_service.dart';
import 'package:musify/services/offline_downloads_service.dart';
import 'package:musify/services/playlist_download_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

class _UnmountedContext extends Fake implements BuildContext {
  @override
  bool get mounted => false;
}

StreamManifestWithHeaders _manifest(
  String id, {
  String url = 'https://example.com/audio',
}) => (
  manifest: StreamManifest([
    AudioOnlyStreamInfo.fromJson({
      'videoId': {'value': id},
      'tag': 140,
      'url': url,
      'container': {'name': 'mp4'},
      'size': {'totalBytes': 4},
      'bitrate': {'bitsPerSecond': 128000},
      'audioCodec': 'mp4a',
      'qualityLabel': 'AUDIO_QUALITY_MEDIUM',
      'fragments': [],
      'codec': 'audio/mp4',
      'audioTrack': null,
    }),
  ]),
  headers: <String, String>{},
);

void main() {
  late Directory directory;
  final originalManifest = manifestOf;
  final originalAudioStream = offlineAudioStream;

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('musify_offline_test');
    applicationDirPath = directory.path;
    Hive.init(directory.path);
    for (final name in ['settings', 'user', 'userNoBackup', 'cache']) {
      await Hive.openBox(name);
    }
    await FilePaths.ensureDirectoriesExist();
  });

  setUp(() {
    userOfflineSongs.value = [];
    offlinePlaylistService.offlinePlaylists.value = [];
    sponsorBlockSupport.value = false;
    manifestOf = (id) async => _manifest(id);
  });

  tearDown(() async {
    manifestOf = originalManifest;
    offlineAudioStream = originalAudioStream;
    await Hive.box('userNoBackup').flush();
  });

  tearDownAll(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  Future<void> waitForPartialData(String id) async {
    final tracks = Directory('${directory.path}/${FilePaths.tracksDir}');
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (true) {
      await for (final entry in tracks.list()) {
        if (entry is File &&
            entry.path.startsWith(FilePaths.getAudioPath(id)) &&
            entry.path.endsWith('.part') &&
            await entry.length() > 0) {
          return;
        }
      }
      if (DateTime.now().isAfter(deadline))
        fail('Partial download did not start');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  test(
    'overlapping playlists share a download and publish it atomically',
    () async {
      const id = 'shared00001';
      final audio = File(FilePaths.getAudioPath(id));
      await audio.writeAsBytes([9, 9]);
      final started = Completer<void>();
      final content = StreamController<List<int>>();
      var streams = 0;
      offlineAudioStream = (_) {
        streams++;
        if (!started.isCompleted) started.complete();
        return content.stream;
      };

      final first = offlinePlaylistService.downloadPlaylist(
        _UnmountedContext(),
        {
          'ytid': 'playlist-a',
          'list': [
            {'ytid': id},
            {'ytid': id},
          ],
        },
      );
      final second = offlinePlaylistService.downloadPlaylist(
        _UnmountedContext(),
        {
          'ytid': 'playlist-b',
          'list': [
            {'ytid': id},
          ],
        },
      );
      await started.future.timeout(const Duration(seconds: 5));
      content.add([1, 2]);
      await waitForPartialData(id);

      expect(streams, 1);
      expect(await audio.readAsBytes(), [9, 9]);
      content.add([3, 4]);
      await content.close();
      await Future.wait([first, second]);

      expect(await audio.readAsBytes(), [1, 2, 3, 4]);
      expect(
        userOfflineSongs.value.whereType<Map>().where((s) => s['ytid'] == id),
        hasLength(1),
      );
      expect(offlinePlaylistService.isPlaylistDownloaded('playlist-a'), isTrue);
      expect(offlinePlaylistService.isPlaylistDownloaded('playlist-b'), isTrue);
    },
  );

  test(
    'failed shared download preserves the old file and can be retried',
    () async {
      const id = 'retry000001';
      final audio = File(FilePaths.getAudioPath(id));
      await audio.writeAsBytes([8, 8]);
      final started = Completer<void>();
      final content = StreamController<List<int>>();
      var streams = 0;
      offlineAudioStream = (_) {
        streams++;
        if (!started.isCompleted) started.complete();
        return content.stream;
      };

      final first = makeSongOffline({'ytid': id});
      final second = makeSongOffline({'ytid': id});
      await started.future.timeout(const Duration(seconds: 5));
      content.add([1, 2]);
      await waitForPartialData(id);
      content.addError(StateError('download failed'), StackTrace.empty);
      await content.close();

      expect(await Future.wait([first, second]), [false, false]);
      expect(streams, 1);
      expect(await audio.readAsBytes(), [8, 8]);
      expect(isSongAlreadyOffline(id), isFalse);
      expect(
        Directory('${directory.path}/${FilePaths.tracksDir}').listSync().where(
          (entry) =>
              entry.path.startsWith(audio.path) && entry.path.endsWith('.part'),
        ),
        isEmpty,
      );

      offlineAudioStream = (_) {
        streams++;
        return Stream.value([5, 6, 7, 8]);
      };
      expect(await makeSongOffline({'ytid': id}), isTrue);
      expect(streams, 2);
      expect(await audio.readAsBytes(), [5, 6, 7, 8]);
      expect(isSongAlreadyOffline(id), isTrue);
    },
  );

  test('downloads of different songs can run concurrently', () async {
    final startedA = Completer<void>();
    final startedB = Completer<void>();
    final contentA = StreamController<List<int>>();
    final contentB = StreamController<List<int>>();
    offlineAudioStream = (stream) {
      if (stream.videoId.value == 'parallel001') {
        startedA.complete();
        return contentA.stream;
      }
      startedB.complete();
      return contentB.stream;
    };

    final first = makeSongOffline({'ytid': 'parallel001'});
    final second = makeSongOffline({'ytid': 'parallel002'});
    await Future.wait([startedA.future, startedB.future])
        .timeout(const Duration(seconds: 5));
    contentB.add([2, 2, 2, 2]);
    await contentB.close();
    expect(await second, isTrue);
    contentA.add([1, 1, 1, 1]);
    await contentA.close();
    expect(await first, isTrue);
  });

  test('the real download stream saves the complete audio', () async {
    const id = 'http0000001';
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var requests = 0;
    server.listen((request) async {
      if (request.method == 'GET') {
        requests++;
        request.response.add([1, 2, 3, 4]);
      }
      await request.response.close();
    });
    final url = 'http://${server.address.address}:${server.port}/audio';
    manifestOf = (songId) async => _manifest(songId, url: url);

    expect(await makeSongOffline({'ytid': id}), isTrue);
    expect(requests, 1);
    expect(await File(FilePaths.getAudioPath(id)).readAsBytes(), [1, 2, 3, 4]);
  });
}
