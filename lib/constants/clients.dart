import 'package:youtube_explode_dart/youtube_explode_dart.dart';

/// Clients tried in order - the next one is used only if the previous fails.
const fallbackClients = [
  YoutubeApiClient.visionOs,
  YoutubeApiClient.iosProducer,
];

typedef StreamManifestWithHeaders = ({
  StreamManifest manifest,
  Map<String, String> headers,
});

Future<StreamManifestWithHeaders> getManifestWithFallback(
  YoutubeExplode yt,
  String songId, {
  required Duration timeout,
}) async {
  Object? lastError;
  StackTrace? lastStack;

  for (final client in fallbackClients) {
    try {
      final manifest = await yt.videos.streams
          .getManifest(songId, ytClients: [client])
          .timeout(timeout);
      if (manifest.audioOnly.isEmpty) {
        throw VideoUnavailableException('No audio streams for "$songId"');
      }
      final userAgent = client.payload['context']?['client']?['userAgent'];
      return (
        manifest: manifest,
        headers: {
          if (userAgent is String) 'user-agent': userAgent,
          for (final entry in client.headers.entries)
            entry.key: '${entry.value}',
        },
      );
    } catch (e, s) {
      lastError = e;
      lastStack = s;
    }
  }

  Error.throwWithStackTrace(lastError!, lastStack!);
}
