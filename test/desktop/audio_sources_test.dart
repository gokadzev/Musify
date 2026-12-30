// ignore_for_file: deprecated_member_use

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
// ignore: implementation_imports
import 'package:just_audio_media_kit/src/audio_sources.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:musify/services/sponsor_block.dart';

void main() {
  final uriSource = AudioSource.uri(Uri.parse('https://example.com/audio'));

  test('SponsorBlock full-song cut falls back to the plain source', () {
    final source = buildSkippedAudioSource(uriSource, [
      {'start': 0, 'end': 200},
    ], songDuration: const Duration(seconds: 200));
    expect(source, isNull);
  });

  test('SponsorBlock outro cut does not append a tail clip', () {
    final source = buildSkippedAudioSource(uriSource, [
      {'start': 180, 'end': 200},
    ], songDuration: const Duration(seconds: 200));
    expect(source, isA<ClippingAudioSource>());
  });

  test('SponsorBlock middle cut keeps the tail', () {
    final source = buildSkippedAudioSource(uriSource, [
      {'start': 100, 'end': 110},
    ], songDuration: const Duration(seconds: 200));
    expect(source, isA<ConcatenatingAudioSource>());
  });

  test('SponsorBlock unknown duration keeps the existing tail', () {
    final source = buildSkippedAudioSource(uriSource, [
      {'start': 100, 'end': 110},
    ]);
    expect(source, isA<ConcatenatingAudioSource>());
  });

  test('SponsorBlock overlapping segments are merged', () {
    final source = buildSkippedAudioSource(uriSource, [
      {'start': 100, 'end': 130},
      {'start': 120, 'end': 140},
    ], songDuration: const Duration(seconds: 200));
    expect(source, isA<ConcatenatingAudioSource>());
    final children = (source as ConcatenatingAudioSource).children;
    expect(children, hasLength(2));
    expect(
      (children.first as ClippingAudioSource).end,
      const Duration(seconds: 100),
    );
    expect(
      (children.last as ClippingAudioSource).start,
      const Duration(seconds: 140),
    );
  });

  test('SponsorBlock unsorted segments are built in start order', () {
    final source = buildSkippedAudioSource(uriSource, [
      {'start': 150, 'end': 160},
      {'start': 20, 'end': 30},
    ], songDuration: const Duration(seconds: 200));
    expect(source, isA<ConcatenatingAudioSource>());
    final children = (source as ConcatenatingAudioSource).children;
    expect(children, hasLength(3));
    expect(
      (children[0] as ClippingAudioSource).end,
      const Duration(seconds: 20),
    );
    expect(
      (children[1] as ClippingAudioSource).start,
      const Duration(seconds: 30),
    );
    expect(
      (children[1] as ClippingAudioSource).end,
      const Duration(seconds: 150),
    );
    expect(
      (children[2] as ClippingAudioSource).start,
      const Duration(seconds: 160),
    );
  });

  test('SponsorBlock ignores invalid segments', () {
    final source = buildSkippedAudioSource(uriSource, [
      {'start': 50, 'end': 50},
      {'start': 80, 'end': 40},
    ], songDuration: const Duration(seconds: 200));
    expect(source, isNull);
  });

  test('a middle cut remains visible when length is short', () {
    final source = buildSkippedAudioSource(uriSource, [
      {'start': 100, 'end': 202},
    ], songDuration: const Duration(seconds: 200));
    expect(source, isA<ConcatenatingAudioSource>());
  });

  test('a mid cut past a short listed duration preserves the real tail', () {
    final source = buildSkippedAudioSource(uriSource, [
      {'start': 90, 'end': 102},
    ], songDuration: const Duration(seconds: 100));

    expect(source, isA<ConcatenatingAudioSource>());
    final concatenated = source as ConcatenatingAudioSource;
    final tail = concatenated.children.last as ClippingAudioSource;
    expect(tail.start, const Duration(seconds: 102));
  });

  test(
    'a mid cut ending just before a short listed duration preserves the tail',
    () {
      final source = buildSkippedAudioSource(uriSource, [
        {'start': 90, 'end': 98},
      ], songDuration: const Duration(seconds: 100));

      expect(source, isA<ConcatenatingAudioSource>());
      final concatenated = source as ConcatenatingAudioSource;
      final tail = concatenated.children.last as ClippingAudioSource;
      expect(tail.start, const Duration(seconds: 98));
    },
  );

  test('SponsorBlock builder does not mutate cached segment maps', () {
    final segments = [
      {'start': 100, 'end': 110},
      {'start': 20, 'end': 30},
    ];
    buildSkippedAudioSource(
      uriSource,
      segments,
      songDuration: const Duration(seconds: 200),
    );
    expect(segments.first['start'], 100);
  });

  test(
    'normalization merges nested and adjacent segments without mutation',
    () {
      final segments = [
        {'start': 30, 'end': 40},
        {'start': 10, 'end': 25},
        {'start': 15, 'end': 20},
        {'start': 25, 'end': 30},
        {'start': 50, 'end': 45},
      ];

      expect(normalizeSponsorBlockSegments(segments), [
        {'start': 10, 'end': 40},
      ]);
      expect(segments, [
        {'start': 30, 'end': 40},
        {'start': 10, 'end': 25},
        {'start': 15, 'end': 20},
        {'start': 25, 'end': 30},
        {'start': 50, 'end': 45},
      ]);
    },
  );

  test('SponsorBlock clips survive the just_audio root playlist wrapper', () {
    final uri = ProgressiveAudioSourceMessage(
      id: 'song',
      uri: 'https://example.com/audio',
      headers: {'User-Agent': 'client', 'Referer': 'https://youtube.com/'},
    );
    final clips = [
      ClippingAudioSourceMessage(
        id: 'first',
        child: uri,
        start: Duration.zero,
        end: const Duration(seconds: 10),
      ),
      ClippingAudioSourceMessage(
        id: 'second',
        child: uri,
        start: const Duration(seconds: 20),
      ),
    ];
    final nested = ConcatenatingAudioSourceMessage(
      id: 'root',
      useLazyPreparation: true,
      shuffleOrder: [0],
      children: [
        ConcatenatingAudioSourceMessage(
          id: 'sponsorblock',
          useLazyPreparation: true,
          shuffleOrder: [0, 1],
          children: clips,
        ),
      ],
    );
    final medias = flattenAudioSource(nested).map(audioSourceToMedia).toList();
    expect(medias, hasLength(2));
    expect(medias.first.start, Duration.zero);
    expect(medias.first.end, const Duration(seconds: 10));
    expect(medias.last.start, const Duration(seconds: 20));
    expect(medias.last.end, isNull);
    for (final media in medias) {
      expect(media.httpHeaders, uri.headers);
      expect(media.uri, uri.uri);
    }
  });
}
