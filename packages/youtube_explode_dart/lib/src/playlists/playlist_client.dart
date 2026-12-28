import '../channels/channel_id.dart';
import '../common/common.dart';
import '../exceptions/exceptions.dart';
import '../extensions/helpers_extension.dart';
import '../reverse_engineering/pages/playlist_page.dart';
import '../reverse_engineering/youtube_http_client.dart';
import '../videos/video.dart';
import '../videos/video_id.dart';
import 'playlist.dart';
import 'playlist_id.dart';

/// Queries related to YouTube playlists.
class PlaylistClient {
  final YoutubeHttpClient _httpClient;

  /// Initializes an instance of [PlaylistClient]
  PlaylistClient(this._httpClient);

  /// Gets the metadata associated with the specified playlist.
  Future<Playlist> get(dynamic id) async {
    id = PlaylistId.fromString(id);

    final response =
        await PlaylistPage.get(_httpClient, (id as PlaylistId).value);
    return Playlist(
      id,
      response.title ?? '',
      response.author ?? '',
      response.description ?? '',
      ThumbnailSet(_firstReadableVideoId(response) ?? id.value),
      Engagement(response.viewCount ?? 0, null, null),
      response.videoCount,
    );
  }

  /// Enumerates videos included in the specified playlist.
  ///
  /// Malformed rows are skipped; invalid container values and unreadable pages
  /// throw so partial lists are never cached whole.
  Stream<Video> getVideos(dynamic id) async* {
    id = PlaylistId.fromString(id);
    // Observed ids drive pagination progress; emitted ids dedupe the
    // stream. An unreadable row is observed but not emitted, so a
    // later readable row with the same id still comes through.
    final encounteredVideoIds = <String>{};
    final emittedVideoIds = <String>{};
    PlaylistPage? page;
    try {
      page = await PlaylistPage.getViaMusicClient(_httpClient, id.value);
    } catch (_) {}
    // Uploads and mixes are not served by the music client.
    if (page == null || (page.videos.isEmpty && !page.hasContinuation)) {
      final musicPage = page;
      try {
        page = await PlaylistPage.get(_httpClient, id.value);
      } catch (_) {
        // A recognized empty music list stands over a failed web page.
        if (musicPage == null || !musicPage.hasEmptyItemList) rethrow;
        page = musicPage;
      }
      if (page.videosUnavailable &&
          musicPage != null &&
          musicPage.hasEmptyItemList &&
          page.exists &&
          (page.videoCount ?? 0) == 0) {
        // The music page already showed a recognized empty list.
        page = musicPage;
      }
      if (musicPage != null &&
          musicPage.hasInvalidItemValues &&
          page.videos.isEmpty &&
          !page.hasContinuation) {
        page = musicPage;
      }
    }
    if (page.videosUnavailable) {
      // Throwing keeps callers from caching this emptiness as real.
      throw FatalFailureException(
          'Could not read the videos of playlist ${id.value}.', 0);
    }

    var pagesWithoutNewVideos = 0;
    var hasInvalidItemValues = false;
    while (page != null) {
      hasInvalidItemValues |= page.hasInvalidItemValues;
      final before = encounteredVideoIds.length;
      var emitted = 0;
      for (final video in page.videos) {
        // Reading id/channelId can throw on a mistyped field; skip the row.
        Video? readable;
        String? readableId;
        try {
          final videoId = video.id;
          if (videoId.isEmpty || emittedVideoIds.contains(videoId)) {
            continue;
          }
          encounteredVideoIds.add(videoId);
          final channelId = video.channelId;
          if (channelId.isEmpty) continue;
          readableId = videoId;
          readable = Video(
            VideoId(videoId),
            video.title,
            video.author,
            ChannelId(channelId),
            video.uploadDateRaw.toDateTime(),
            video.uploadDateRaw,
            null,
            video.description,
            video.duration,
            ThumbnailSet(readableId),
            null,
            Engagement(video.viewCount, null, null),
            false,
          );
        } catch (_) {
          readable = null;
        }
        if (readable != null && readableId != null) {
          emittedVideoIds.add(readableId);
          emitted++;
          yield readable;
        }
      }

      if (!page.hasContinuation) break;
      // Pages that keep adding nothing must not paginate forever.
      if (encounteredVideoIds.length == before && emitted == 0) {
        pagesWithoutNewVideos++;
        if (pagesWithoutNewVideos > 3) {
          throw TransientFailureException(
              'Playlist pages stopped adding videos.');
        }
      } else {
        pagesWithoutNewVideos = 0;
      }
      page = await page.nextPage(_httpClient);
    }
    if (hasInvalidItemValues) {
      throw TransientFailureException(
          'Playlist item list contained unreadable values.');
    }
  }

  // A mistyped id field can throw on read; skip those rows.
  String? _firstReadableVideoId(PlaylistPage page) {
    for (final video in page.videos) {
      try {
        if (video.id.isNotEmpty) return video.id;
      } catch (_) {}
    }
    return null;
  }
}
