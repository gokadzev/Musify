import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/services/audio_service.dart';
import 'package:musify/utilities/sharing_intent.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late MusifyAudioHandler handler;

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp(
      'musify_sharing_intent',
    );
    Hive.init(directory.path);
    for (final name in ['user', 'userNoBackup', 'settings', 'cache']) {
      await Hive.openBox(name);
    }
  });

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    handler = MusifyAudioHandler();
  });

  tearDown(() async {
    await handler.audioPlayer.dispose();
    debugDefaultTargetPlatformOverride = null;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  });

  tearDownAll(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  test('ignores null, empty, whitespace and non-YouTube shared text', () async {
    for (final value in [null, '', '   ', 'https://example.com/song']) {
      var errorCalls = 0;
      await consumeYoutubeSharedTextIntent(
        value,
        audioHandler: handler,
        onError: (_, _) => errorCalls++,
      );
      expect(errorCalls, 0);
    }
  });

  test('malformed YouTube links do not reach the playback handler', () async {
    var errorCalls = 0;
    for (final value in [
      'https://youtube.com/',
      'https://youtu.be/',
      'https://youtube.com/watch?v=',
    ]) {
      await handleYoutubeSharedTextIntent(
        value,
        audioHandler: handler,
        onError: (_, _) => errorCalls++,
      );
    }
    expect(errorCalls, 0);
  });
}
