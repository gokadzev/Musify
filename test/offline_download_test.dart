import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:http/http.dart' as http;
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

class _StreamHttpClient extends http.BaseClient {
  _StreamHttpClient(this.respond);

  final Future<http.StreamedResponse> Function(http.BaseRequest) respond;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      respond(request);
}

StreamManifestWithHeaders _manifest(
  String id, {
  String url = 'https://example.com/audio',
  List<Map<String, dynamic>> fragments = const [],
  Map<String, String> headers = const {},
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
      'fragments': fragments,
      'codec': 'audio/mp4',
      'audioTrack': null,
    }),
  ]),
  headers: headers,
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
    offlineAudioIdleTimeout = const Duration(seconds: 30);
    offlinePlaylistService.downloadTimeout = (count) =>
        Duration(minutes: count * 2);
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
      offlineAudioStream = (_, _) {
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
      offlineAudioStream = (_, _) {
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

      offlineAudioStream = (_, _) {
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
    offlineAudioStream = (stream, _) {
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

  test('an incomplete stream cannot replace an existing audio file', () async {
    const id = 'incomplete1';
    final audio = File(FilePaths.getAudioPath(id));
    await audio.writeAsBytes([9, 9]);
    offlineAudioStream = (_, _) => Stream.value([1, 2]);

    expect(await makeSongOffline({'ytid': id}), isFalse);
    expect(await audio.readAsBytes(), [9, 9]);
    expect(isSongAlreadyOffline(id), isFalse);
  });

  test('the real download stream saves the complete audio', () async {
    const id = 'http0000001';
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var requests = 0;
    var headRequests = 0;
    String? userAgent;
    server.listen((request) async {
      if (request.method == 'GET') {
        requests++;
        userAgent = request.headers.value('user-agent');
        request.response.add([1, 2, 3, 4]);
      } else if (request.method == 'HEAD') {
        headRequests++;
      }
      await request.response.close();
    });
    final url = 'http://${server.address.address}:${server.port}/audio';
    manifestOf = (songId) async =>
        _manifest(songId, url: url, headers: {'user-agent': 'manifest-client'});

    expect(await makeSongOffline({'ytid': id}), isTrue);
    expect(requests, 1);
    expect(headRequests, 0);
    expect(userAgent, 'manifest-client');
    expect(await File(FilePaths.getAudioPath(id)).readAsBytes(), [1, 2, 3, 4]);
  });

  test(
    'cancelling a playlist stops its active download and queued songs',
    () async {
      const id = 'cancel00001';
      final started = Completer<void>();
      final cancelled = Completer<void>();
      final content = StreamController<List<int>>(onCancel: cancelled.complete);
      var streams = 0;
      offlineAudioStream = (_, _) {
        streams++;
        started.complete();
        return content.stream;
      };

      final playlist = offlinePlaylistService.downloadPlaylist(
        _UnmountedContext(),
        {
          'ytid': 'cancel-playlist',
          'list': [
            for (var i = 0; i < 4; i++) {'ytid': id},
          ],
        },
      );
      await started.future.timeout(const Duration(seconds: 5));
      content.add([1, 2]);
      await waitForPartialData(id);

      await offlinePlaylistService
          .cancelDownload(_UnmountedContext(), 'cancel-playlist')
          .timeout(const Duration(seconds: 5));
      await playlist;
      await cancelled.future.timeout(const Duration(seconds: 5));

      expect(streams, 1);
      expect(isSongAlreadyOffline(id), isFalse);
      expect(await File(FilePaths.getAudioPath(id)).exists(), isFalse);
      expect(
        Directory('${directory.path}/${FilePaths.tracksDir}').listSync().where(
          (entry) => entry.path.startsWith(FilePaths.getAudioPath(id)),
        ),
        isEmpty,
      );
      expect(
        offlinePlaylistService.isPlaylistDownloading('cancel-playlist'),
        isFalse,
      );
    },
  );

  test('the first progress notification sees the playlist as active', () async {
    final notifier = offlinePlaylistService.getProgressNotifier(
      'initial-progress',
    );
    final activeStates = <bool>[];
    void observe() {
      if (notifier.value.total > 0) {
        activeStates.add(
          offlinePlaylistService.isPlaylistDownloading('initial-progress'),
        );
      }
    }

    notifier.addListener(observe);
    addTearDown(() => notifier.removeListener(observe));
    offlineAudioStream = (_, _) => Stream.value([1, 2, 3, 4]);
    await offlinePlaylistService.downloadPlaylist(_UnmountedContext(), {
      'ytid': 'initial-progress',
      'list': [
        {'ytid': 'progress001'},
      ],
    });
    expect(activeStates, isNotEmpty);
    expect(activeStates, everyElement(isTrue));
  });

  test('cancelling one playlist preserves a shared song download', () async {
    const id = 'sharecancel';
    final started = Completer<void>();
    final content = StreamController<List<int>>();
    var streams = 0;
    offlineAudioStream = (_, _) {
      streams++;
      started.complete();
      return content.stream;
    };

    Future<void> startPlaylist(String id) =>
        offlinePlaylistService.downloadPlaylist(_UnmountedContext(), {
          'ytid': id,
          'list': [
            {'ytid': 'sharecancel'},
          ],
        });

    final first = startPlaylist('shared-cancel-a');
    final second = startPlaylist('shared-cancel-b');
    await started.future.timeout(const Duration(seconds: 5));
    content.add([1, 2]);
    await waitForPartialData(id);
    await offlinePlaylistService
        .cancelDownload(_UnmountedContext(), 'shared-cancel-a')
        .timeout(const Duration(seconds: 5));
    await first;
    expect(content.hasListener, isTrue);
    content.add([3, 4]);
    await content.close();
    await second;

    expect(streams, 1);
    expect(isSongAlreadyOffline(id), isTrue);
    expect(
      offlinePlaylistService.isPlaylistDownloaded('shared-cancel-a'),
      isFalse,
    );
    expect(
      offlinePlaylistService.isPlaylistDownloaded('shared-cancel-b'),
      isTrue,
    );
  });

  test(
    'deleting downloads cancels standalone and playlist downloads',
    () async {
      final started = <String, Completer<void>>{
        'delete00001': Completer<void>(),
        'delete00002': Completer<void>(),
      };
      final cancelled = <String, Completer<void>>{
        'delete00001': Completer<void>(),
        'delete00002': Completer<void>(),
      };
      offlineAudioStream = (stream, _) {
        final id = stream.videoId.value;
        final controller = StreamController<List<int>>(
          onCancel: () => cancelled[id]!.complete(),
        );
        started[id]!.complete();
        return controller.stream;
      };

      final standalone = makeSongOffline({'ytid': 'delete00001'});
      final playlist = offlinePlaylistService.downloadPlaylist(
        _UnmountedContext(),
        {
          'ytid': 'delete-playlist',
          'list': [
            {'ytid': 'delete00002'},
          ],
        },
      );
      await Future.wait(started.values.map((c) => c.future))
          .timeout(const Duration(seconds: 5));
      await offlinePlaylistService.deleteAllDownloads().timeout(
        const Duration(seconds: 5),
      );
      expect(await standalone, isFalse);
      await playlist;
      await Future.wait(cancelled.values.map((c) => c.future));
      expect(userOfflineSongs.value, isEmpty);
      expect(offlinePlaylistService.activeDownloads, isEmpty);
      expect(
        Directory('${directory.path}/${FilePaths.tracksDir}').listSync(),
        isEmpty,
      );
    },
  );

  test('playlist timeout stops workers before resetting their state', () async {
    const id = 'timeout0001';
    final started = Completer<void>();
    final cancelled = Completer<void>();
    final content = StreamController<List<int>>(onCancel: cancelled.complete);
    offlinePlaylistService.downloadTimeout = (_) =>
        const Duration(milliseconds: 100);
    offlineAudioStream = (_, _) {
      started.complete();
      return content.stream;
    };

    final playlist = offlinePlaylistService.downloadPlaylist(
      _UnmountedContext(),
      {
        'ytid': 'timeout-playlist',
        'list': [
          {'ytid': id},
        ],
      },
    );
    await started.future.timeout(const Duration(seconds: 5));
    await playlist.timeout(const Duration(seconds: 5));
    await cancelled.future.timeout(const Duration(seconds: 5));
    expect(
      offlinePlaylistService.isPlaylistDownloading('timeout-playlist'),
      isFalse,
    );
    expect(isSongAlreadyOffline(id), isFalse);
  });

  test('new song downloads are blocked until deletion finishes', () async {
    final deleting = Completer<void>();
    final release = Completer<void>();
    final cleanup = withOfflineDownloadsStopped(() async {
      deleting.complete();
      await release.future;
    });
    await deleting.future;
    offlineAudioStream = (_, _) => Stream.value([1, 2, 3, 4]);
    expect(await makeSongOffline({'ytid': 'blocked0001'}), isFalse);
    release.complete();
    await cleanup;
    expect(await makeSongOffline({'ytid': 'blocked0001'}), isTrue);
  });

  test(
    'a stalled standalone download times out and releases its stream',
    () async {
      final cancelled = Completer<void>();
      final content = StreamController<List<int>>(onCancel: cancelled.complete);
      offlineAudioIdleTimeout = const Duration(milliseconds: 100);
      offlineAudioStream = (_, _) => content.stream;

      expect(await makeSongOffline({'ytid': 'stalled0001'}), isFalse);
      await cancelled.future.timeout(const Duration(seconds: 5));
      expect(isSongAlreadyOffline('stalled0001'), isFalse);
      expect(
        await File(FilePaths.getAudioPath('stalled0001')).exists(),
        isFalse,
      );
    },
  );

  test(
    'cancellation while resolving a manifest does not start a download',
    () async {
      final requested = Completer<void>();
      final manifest = Completer<StreamManifestWithHeaders?>();
      manifestOf = (_) {
        requested.complete();
        return manifest.future;
      };
      var streams = 0;
      offlineAudioStream = (_, _) {
        streams++;
        return Stream.value([1, 2, 3, 4]);
      };
      final playlist = offlinePlaylistService.downloadPlaylist(
        _UnmountedContext(),
        {
          'ytid': 'manifest-playlist',
          'list': [
            {'ytid': 'manifest001'},
          ],
        },
      );
      await requested.future.timeout(const Duration(seconds: 5));
      await offlinePlaylistService
          .cancelDownload(_UnmountedContext(), 'manifest-playlist')
          .timeout(const Duration(seconds: 5));
      await playlist;
      manifest.complete(_manifest('manifest001'));
      await Future<void>.delayed(Duration.zero);
      expect(streams, 0);
      expect(isSongAlreadyOffline('manifest001'), isFalse);
    },
  );

  test('interrupted HTTP response retries are bounded and reported', () async {
    var requests = 0;
    final client = YoutubeHttpClient(
      _StreamHttpClient((request) async {
        requests++;
        return http.StreamedResponse(
          Stream<List<int>>.error(http.ClientException('interrupted')),
          200,
          request: request,
        );
      }),
    );
    final youtube = YoutubeExplode(httpClient: client);
    addTearDown(youtube.close);
    final stream = _manifest('errors00001').manifest.audioOnly.single;

    await expectLater(
      client.getStream(stream, streamClient: youtube.videos.streamsClient),
      emitsError(isA<http.ClientException>()),
    );
    expect(requests, 6);
  });

  test('empty HTTP responses do not retry forever', () async {
    var requests = 0;
    final client = YoutubeHttpClient(
      _StreamHttpClient((request) async {
        requests++;
        return http.StreamedResponse(
          const Stream<List<int>>.empty(),
          200,
          request: request,
        );
      }),
    );
    final youtube = YoutubeExplode(httpClient: client);
    addTearDown(youtube.close);
    final stream = _manifest('empty000001').manifest.audioOnly.single;

    await expectLater(
      client.getStream(stream, streamClient: youtube.videos.streamsClient),
      emitsError(isA<http.ClientException>()),
    );
    expect(requests, 6);
  });

  test(
    'an oversized HTTP response fails instead of publishing a partial file',
    () async {
      var requests = 0;
      final client = YoutubeHttpClient(
        _StreamHttpClient((request) async {
          requests++;
          return http.StreamedResponse(
            Stream.value([1, 2, 3, 4, 5]),
            200,
            request: request,
          );
        }),
      );
      final youtube = YoutubeExplode(httpClient: client);
      addTearDown(youtube.close);
      final stream = _manifest('oversize001').manifest.audioOnly.single;

      await expectLater(
        client.getStream(
          stream,
          streamClient: youtube.videos.streamsClient,
          errorCount: 5,
        ),
        emitsError(isA<http.ClientException>()),
      );
      expect(requests, 1);
    },
  );

  test(
    'closing the HTTP client does not complete an incomplete download',
    () async {
      late final YoutubeHttpClient client;
      client = YoutubeHttpClient(
        _StreamHttpClient((request) async {
          Stream<List<int>> response() async* {
            yield [1, 2];
            client.close();
          }

          return http.StreamedResponse(response(), 200, request: request);
        }),
      );
      final youtube = YoutubeExplode(httpClient: client);
      addTearDown(youtube.close);
      final stream = _manifest('closed00001').manifest.audioOnly.single;

      await expectLater(
        client.getStream(stream, streamClient: youtube.videos.streamsClient),
        emitsInOrder([
          [1, 2],
          emitsError(isA<HttpClientClosedException>()),
        ]),
      );
    },
  );

  test(
    'an interrupted HTTP response resumes from the received bytes',
    () async {
      var requests = 0;
      final ranges = <String?>[];
      final client = YoutubeHttpClient(
        _StreamHttpClient((request) async {
          requests++;
          ranges.add(request.url.queryParameters['range']);
          Stream<List<int>> response() async* {
            if (requests == 1) {
              yield [1, 2];
              throw http.ClientException('interrupted');
            }
            yield [3, 4];
          }

          return http.StreamedResponse(response(), 200, request: request);
        }),
      );
      final youtube = YoutubeExplode(httpClient: client);
      addTearDown(youtube.close);
      final stream = _manifest('resume00001').manifest.audioOnly.single;

      final chunks = await client
          .getStream(stream, streamClient: youtube.videos.streamsClient)
          .toList();
      expect(chunks.expand((chunk) => chunk), [1, 2, 3, 4]);
      expect(ranges, ['0-3', '2-3']);
    },
  );

  test('cancelling an HTTP stream cancels its response subscription', () async {
    final started = Completer<void>();
    final cancelled = Completer<void>();
    final response = StreamController<List<int>>(
      onListen: started.complete,
      onCancel: cancelled.complete,
    );
    final client = YoutubeHttpClient(
      _StreamHttpClient(
        (request) async => http.StreamedResponse(response.stream, 200),
      ),
    );
    final youtube = YoutubeExplode(httpClient: client);
    addTearDown(youtube.close);
    final stream = _manifest('cancelhttp1').manifest.audioOnly.single;
    final subscription = client
        .getStream(stream, streamClient: youtube.videos.streamsClient)
        .listen((_) {});
    await started.future.timeout(const Duration(seconds: 5));
    await subscription.cancel().timeout(const Duration(seconds: 5));
    await cancelled.future.timeout(const Duration(seconds: 5));
  });

  test(
    'cancelling an HTTP stream aborts a request waiting for headers',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final started = Completer<void>();
      server.listen((_) => started.complete());
      final client = YoutubeHttpClient();
      final youtube = YoutubeExplode(httpClient: client);
      addTearDown(youtube.close);
      final stream = _manifest(
        'waitheaders',
        url: 'http://${server.address.address}:${server.port}/audio',
      ).manifest.audioOnly.single;
      final subscription = client
          .getStream(stream, streamClient: youtube.videos.streamsClient)
          .listen((_) {});
      await started.future.timeout(const Duration(seconds: 5));
      await subscription.cancel().timeout(const Duration(seconds: 5));
    },
  );

  test(
    'playlist cancellation aborts the real download before response headers',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final started = Completer<String>();
      server.listen((request) => started.complete(request.method));
      manifestOf = (songId) async => _manifest(
        songId,
        url: 'http://${server.address.address}:${server.port}/audio',
        headers: {'user-agent': 'manifest-client'},
      );

      final playlist = offlinePlaylistService.downloadPlaylist(
        _UnmountedContext(),
        {
          'ytid': 'waiting-headers',
          'list': [
            {'ytid': 'realcancel1'},
          ],
        },
      );
      expect(await started.future.timeout(const Duration(seconds: 5)), 'GET');
      await offlinePlaylistService
          .cancelDownload(_UnmountedContext(), 'waiting-headers')
          .timeout(const Duration(seconds: 5));
      await playlist;
      expect(isSongAlreadyOffline('realcancel1'), isFalse);
    },
  );

  test('cancelling a fragmented download aborts an active response', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final started = Completer<void>();
    server.listen((request) async {
      request.response.add([1]);
      await request.response.flush();
      started.complete();
    });
    final client = YoutubeHttpClient();
    final youtube = YoutubeExplode(httpClient: client);
    addTearDown(youtube.close);
    final stream = _manifest(
      'fragment001',
      url: 'http://${server.address.address}:${server.port}/audio',
      fragments: [
        {'path': '/part'},
      ],
    ).manifest.audioOnly.single;
    final subscription = client
        .getStream(stream, streamClient: youtube.videos.streamsClient)
        .listen((_) {});
    await started.future.timeout(const Duration(seconds: 5));
    await subscription.cancel().timeout(const Duration(seconds: 5));
  });

  test(
    'fragmented downloads concatenate responses and forward headers',
    () async {
      final paths = <String>[];
      final client = YoutubeHttpClient(
        _StreamHttpClient((request) async {
          paths.add(request.url.path);
          expect(request.headers['user-agent'], 'manifest-client');
          return http.StreamedResponse(
            Stream.value(paths.length == 1 ? [1, 2] : [3, 4]),
            200,
            request: request,
          );
        }),
      );
      final youtube = YoutubeExplode(httpClient: client);
      addTearDown(youtube.close);
      final stream = _manifest(
        'fragment002',
        fragments: [
          {'path': '/first'},
          {'path': '/second'},
        ],
      ).manifest.audioOnly.single;

      final chunks = await client
          .getStream(
            stream,
            headers: {'user-agent': 'manifest-client'},
            streamClient: youtube.videos.streamsClient,
          )
          .toList();
      expect(paths, ['/audio/first', '/audio/second']);
      expect(chunks.expand((chunk) => chunk), [1, 2, 3, 4]);
    },
  );

  test('cancelling a fragmented response cancels its subscription', () async {
    final started = Completer<void>();
    final cancelled = Completer<void>();
    final response = StreamController<List<int>>(
      onListen: started.complete,
      onCancel: cancelled.complete,
    );
    final client = YoutubeHttpClient(
      _StreamHttpClient(
        (request) async => http.StreamedResponse(response.stream, 200),
      ),
    );
    final youtube = YoutubeExplode(httpClient: client);
    addTearDown(youtube.close);
    final stream = _manifest(
      'fragment003',
      fragments: [
        {'path': '/part'},
      ],
    ).manifest.audioOnly.single;
    final subscription = client
        .getStream(stream, streamClient: youtube.videos.streamsClient)
        .listen((_) {});

    await started.future.timeout(const Duration(seconds: 5));
    await subscription.cancel().timeout(const Duration(seconds: 5));
    await cancelled.future.timeout(const Duration(seconds: 5));
  });
}
