import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/services/local_files_service.dart';

void main() {
  late Directory root;
  final track = {
    'id': 'local:abc',
    'ytid': 'local:abc',
    'title': 'Track',
    'artist': 'Artist',
    'audioPath': '/music/track.mp3',
    'hasLocalArtwork': false,
  };

  setUp(() async {
    root = await Directory.systemTemp.createTemp('musify_local_links_');
    Hive.init(root.path);
    await Hive.openBox('userNoBackup');
    localFiles.value = [track];
  });

  tearDown(() async {
    await Hive.close();
    await root.delete(recursive: true);
  });

  test('a linked local file plays in place of the online song', () async {
    expect(linkedLocalFile('dQw4w9WgXcQ'), isNull);

    await setLinkedLocalFile('dQw4w9WgXcQ', 'local:abc');

    expect(linkedLocalFile('dQw4w9WgXcQ'), track);
    expect(Hive.box('userNoBackup').get('localFileLinks'), {
      'dQw4w9WgXcQ': 'local:abc',
    });
  });

  test('removing the link restores the online song', () async {
    await setLinkedLocalFile('dQw4w9WgXcQ', 'local:abc');
    await setLinkedLocalFile('dQw4w9WgXcQ', null);

    expect(linkedLocalFile('dQw4w9WgXcQ'), isNull);
    expect(Hive.box('userNoBackup').get('localFileLinks'), isEmpty);
  });

  test('local tracks and links to missing tracks resolve to nothing', () async {
    await setLinkedLocalFile('dQw4w9WgXcQ', 'local:missing');

    expect(linkedLocalFile('dQw4w9WgXcQ'), isNull);
    expect(linkedLocalFile('local:abc'), isNull);
    expect(linkedLocalFile(null), isNull);
  });

  test('removing a local file drops the links to it', () async {
    await setLinkedLocalFile('dQw4w9WgXcQ', 'local:abc');
    await setLinkedLocalFile('9bZkp7q19f0', 'local:other');

    await removeLocalFile('local:abc');

    expect(linkedLocalFile('dQw4w9WgXcQ'), isNull);
    expect(Hive.box('userNoBackup').get('localFileLinks'), {
      '9bZkp7q19f0': 'local:other',
    });
  });
}
