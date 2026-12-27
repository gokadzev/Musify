import 'package:youtube_explode_dart/youtube_explode_dart.dart';

/// Clients tried in order - the next one is used only if the previous fails
const fallbackClients = [YoutubeApiClient.visionOs, YoutubeApiClient.android];

// Client that produced the stream URL of each song, so playback can send
// the matching headers.
final Map<String, YoutubeApiClient> _songClients = {};

// Headers of stream URLs that outlive this process, e.g. URLs read back from
// the cache after a restart. Keyed by song id.
final Map<String, Map<String, String>> _rememberedStreamHeaders = {};

Future<StreamManifest> getManifestWithFallback(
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
      _songClients[songId] = client;
      return manifest;
    } catch (e, s) {
      lastError = e;
      lastStack = s;
    }
  }

  Error.throwWithStackTrace(lastError!, lastStack!);
}

/// Headers googlevideo.com expects for URLs minted by the client that served
/// [songId]; a mismatched User-Agent can cause HTTP 403.
///
/// A URL minted earlier, in this process or a previous one, keeps the headers
/// of the client that minted it, so a cached URL is never played with another
/// client's headers.
Map<String, String> streamPlaybackHeaders(String? songId) {
  final mintingClient = songId == null ? null : _songClients[songId];
  if (mintingClient != null) return _headersOfClient(mintingClient);

  final remembered = rememberedStreamHeaders(songId);
  if (remembered != null) return remembered;

  return _headersOfClient(fallbackClients.first);
}

/// Keeps the headers that belong to a stream URL stored in the cache.
void rememberStreamHeaders(String? songId, Map<String, String> headers) {
  if (songId == null || songId.isEmpty || headers.isEmpty) return;
  _rememberedStreamHeaders[songId] = headers;
}

/// Headers remembered for [songId]'s stream URL, if any.
Map<String, String>? rememberedStreamHeaders(String? songId) =>
    songId == null ? null : _rememberedStreamHeaders[songId];

/// Drops what is known about [songId]'s stream, so the next request resolves
/// it with a client that is asked again.
void forgetStreamHeaders(String? songId) {
  if (songId == null) return;
  _rememberedStreamHeaders.remove(songId);
  _songClients.remove(songId);
}

Map<String, String> _headersOfClient(YoutubeApiClient client) {
  final userAgent = client.payload['context']?['client']?['userAgent'];
  return {
    if (userAgent is String) 'user-agent': userAgent,
    for (final entry in client.headers.entries) entry.key: '${entry.value}',
  };
}
