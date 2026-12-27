import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/constants/clients.dart';
import 'package:musify/services/common_services.dart';
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

StreamManifestWithHeaders manifest(String songId, String url, String agent) => (
  manifest: StreamManifest([
    AudioOnlyStreamInfo.fromJson({
      'videoId': {'value': songId},
      'tag': 140,
      'url': url,
      'container': {'name': 'mp4'},
      'size': {'totalBytes': 100},
      'bitrate': {'bitsPerSecond': 128000},
      'audioCodec': 'mp4a',
      'qualityLabel': 'AUDIO_QUALITY_MEDIUM',
      'fragments': [],
      'codec': 'audio/mp4',
      'audioTrack': null,
    }),
  ]),
  headers: {'user-agent': agent},
);

void main() {
  late Directory directory;
  final originalManifestOf = manifestOf;

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('musify_stream_cache');
    Hive.init(directory.path);
    for (final name in ['settings', 'user', 'userNoBackup', 'cache']) {
      await Hive.openBox(name);
    }
  });
  setUp(() {
    audioQualitySetting.value = 'high';
  });
  tearDown(() {
    manifestOf = originalManifestOf;
  });
  tearDownAll(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  test('each quality keeps its own cached URL and client headers', () async {
    const songId = 'aaaaaaaaaaa';
    var calls = 0;
    manifestOf = (_) async {
      calls++;
      return manifest(songId, 'https://example.com/$calls', 'client-$calls');
    };

    final high = await fetchSongStream(songId, false);
    audioQualitySetting.value = 'low';
    final low = await fetchSongStream(songId, false);
    audioQualitySetting.value = 'high';
    final cachedHigh = await fetchSongStream(songId, false);

    expect(high!.headers, {'user-agent': 'client-1'});
    expect(low!.headers, {'user-agent': 'client-2'});
    expect(cachedHigh!.url, high.url);
    expect(cachedHigh.headers, high.headers);
    expect(calls, 2);
    expect(Hive.box('cache').get('song_${songId}_high_url'), {
      'url': high.url,
      'headers': high.headers,
    });
  });

  test('legacy URL-only cache is resolved again', () async {
    const songId = 'bbbbbbbbbbb';
    await addOrUpdateData<String>(
      'cache',
      'song_${songId}_high_url',
      'https://example.com/old',
    );
    var calls = 0;
    manifestOf = (_) async {
      calls++;
      return manifest(songId, 'https://example.com/new', 'new-client');
    };

    final resolved = await fetchSongStream(songId, false);

    expect(calls, 1);
    expect(resolved!.url, 'https://example.com/new');
    expect(resolved.headers, {'user-agent': 'new-client'});
  });

  test('a persisted stream restores its headers without a manifest', () async {
    const songId = 'ggggggggggg';
    const key = 'song_${songId}_high_url';
    await Hive.box('cache').put(key, {
      'url': 'https://example.com/persisted',
      'headers': {'user-agent': 'persisted-client'},
    });
    await Hive.box('cache').put('${key}_date', DateTime.now());
    manifestOf = (_) => throw StateError('Unexpected manifest request');

    final resolved = await fetchSongStream(songId, false);

    expect(resolved!.url, 'https://example.com/persisted');
    expect(resolved.headers, {'user-agent': 'persisted-client'});
  });

  test('a rejected cached URL discards the in-memory stream too', () async {
    const songId = 'ccccccccccc';
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    String? requestAgent;
    server.listen((request) {
      requestAgent = request.headers.value('user-agent');
      request.response.statusCode = HttpStatus.forbidden;
      request.response.close();
    });
    final oldUrl = 'http://${server.address.address}:${server.port}/old';
    var calls = 0;
    manifestOf = (_) async {
      calls++;
      return manifest(
        songId,
        calls == 1 ? oldUrl : 'https://example.com/fresh',
        'client-$calls',
      );
    };

    await fetchSongStream(songId, false);
    await Hive.box('cache').put(
      'song_${songId}_high_url_date',
      DateTime.now().subtract(const Duration(hours: 2)),
    );
    final retried = await fetchSongStream(songId, false);

    expect(requestAgent, 'client-1');
    expect(calls, 2);
    expect(retried!.url, 'https://example.com/fresh');
    expect(retried.headers, {'user-agent': 'client-2'});
  });

  test('concurrent resolutions keep their own client headers', () async {
    const songId = 'ddddddddddd';
    final firstStarted = Completer<void>();
    final secondStarted = Completer<void>();
    final first = Completer<StreamManifestWithHeaders?>();
    final second = Completer<StreamManifestWithHeaders?>();
    var calls = 0;
    manifestOf = (_) {
      calls++;
      if (calls == 1) {
        firstStarted.complete();
        return first.future;
      }
      secondStarted.complete();
      return second.future;
    };

    final highFuture = fetchSongStream(songId, false);
    await firstStarted.future;
    audioQualitySetting.value = 'low';
    final lowFuture = fetchSongStream(songId, false);
    await secondStarted.future;
    second.complete(manifest(songId, 'https://example.com/low', 'low-client'));
    final low = await lowFuture;
    first.complete(manifest(songId, 'https://example.com/high', 'high-client'));
    final high = await highFuture;

    expect(low!.headers, {'user-agent': 'low-client'});
    expect(high!.headers, {'user-agent': 'high-client'});
    audioQualitySetting.value = 'high';
    final cachedHigh = await fetchSongStream(songId, false);
    expect(cachedHigh!.url, high.url);
    expect(cachedHigh.headers, high.headers);
  });

  test('an invalidated in-flight lookup cannot overwrite a retry', () async {
    const songId = 'eeeeeeeeeee';
    final started = Completer<void>();
    final oldManifest = Completer<StreamManifestWithHeaders?>();
    var calls = 0;
    manifestOf = (_) {
      calls++;
      if (calls == 1) {
        started.complete();
        return oldManifest.future;
      }
      return Future.value(
        manifest(songId, 'https://example.com/new', 'new-client'),
      );
    };

    final old = fetchSongStream(songId, false);
    await started.future;
    await invalidateSongStreamCache(songId);
    final fresh = await fetchSongStream(songId, false);
    oldManifest.complete(
      manifest(songId, 'https://example.com/old', 'old-client'),
    );
    await old;

    final cached = await fetchSongStream(songId, false);
    expect(cached!.url, fresh!.url);
    expect(cached.headers, fresh.headers);
    expect(fresh.headers, {'user-agent': 'new-client'});
    expect(calls, 2);
  });

  test('invalidation waits for an old validation before retrying', () async {
    const songId = 'fffffffffff';
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final validating = Completer<void>();
    final releaseResponse = Completer<void>();
    server.listen((request) async {
      validating.complete();
      await releaseResponse.future;
      request.response.statusCode = HttpStatus.forbidden;
      await request.response.close();
    });
    final oldUrl = 'http://${server.address.address}:${server.port}/old';
    var calls = 0;
    manifestOf = (_) async {
      calls++;
      return manifest(
        songId,
        calls == 1 ? oldUrl : 'https://example.com/new',
        'client-$calls',
      );
    };
    await fetchSongStream(songId, false);
    await Hive.box('cache').put(
      'song_${songId}_high_url_date',
      DateTime.now().subtract(const Duration(hours: 2)),
    );

    final old = fetchSongStream(songId, false);
    await validating.future;
    final invalidation = invalidateSongStreamCache(songId);
    final retry = fetchSongStream(songId, false);
    releaseResponse.complete();
    await invalidation;
    expect(await old, isNull);
    final fresh = await retry;
    final cached = await fetchSongStream(songId, false);

    expect(calls, 2);
    expect(fresh!.url, 'https://example.com/new');
    expect(cached!.url, fresh.url);
    expect(cached.headers, fresh.headers);
  });
}
