import 'package:meta/meta.dart';

import '../../../youtube_explode_dart.dart';
import '../../extensions/helpers_extension.dart';
import '../../retry.dart';
import '../pages/watch_page.dart';

@internal
class RelatedVideosClient {
  final List<Map<String, dynamic>> contents;

  Iterable<Video> relatedVideos() sync* {
    for (final video in contents) {
      Video? result;
      // One malformed entry must not take the whole list down with it.
      try {
        if (video['compactVideoRenderer'] case final JsonMap renderer) {
          result = _parseCompactVideo(renderer);
        } else if (video['lockupViewModel'] case final JsonMap viewModel) {
          result = _parseLockupView(viewModel);
        }
      } catch (_) {
        result = null;
      }
      if (result != null) yield result;
    }
  }

  Video? _parseLockupView(Map<String, dynamic> data) {
    final videoId = data.getJson<String>(
        'rendererContext/commandContext/onTap/innertubeCommand/watchEndpoint/videoId');
    final title =
        data.getJson<String>('metadata/lockupMetadataViewModel/title/content');
    final channelId = data.getJson<String>(
        'metadata/lockupMetadataViewModel/image/decoratedAvatarViewModel/rendererContext/commandContext/onTap/innertubeCommand/browseEndpoint/browseId');

    if (videoId == null || title == null || channelId == null) {
      return null;
    }

    final duration = data.getJson<String>(
        'contentImage/thumbnailViewModel/overlays/0/thumbnailBottomOverlayViewModel/badges/0/thumbnailBadgeViewModel/text');
    final uploadDate = data.getJson<String>(
        'metadata/lockupMetadataViewModel/metadata/contentMetadataViewModel/metadataRows/1/metadataParts/1/text/content');
    final views = data.getJson<String>(
        'metadata/lockupMetadataViewModel/metadata/contentMetadataViewModel/metadataRows/1/metadataParts/0/text/content');
    final author = data.getJson<String>(
        'metadata/lockupMetadataViewModel/metadata/contentMetadataViewModel/metadataRows/0/metadataParts/0/text/content');

    return Video(
        VideoId(videoId),
        title,
        author ?? '',
        ChannelId(channelId),
        uploadDate?.toDateTime(),
        uploadDate,
        uploadDate?.toDateTime(),
        '',
        duration?.toDuration(),
        ThumbnailSet(videoId),
        [],
        Engagement(
            views?.parseViewCount() ?? views.parseInt() ?? 0, null, null),
        duration == 'LIVE');
  }

  Video? _parseCompactVideo(Map<String, dynamic> data) {
    if (data
        case {
          'videoId': final String videoId,
          'title': {'simpleText': final String title},
          'longBylineText': {
            'runs': [
              {
                'text': final String author,
                'navigationEndpoint': {
                  'browseEndpoint': {'browseId': final String channelId}
                }
              }
            ]
          },
          'publishedTimeText': {
            'simpleText': final String uploadDate,
          },
          'lengthText': {
            'simpleText': final String duration,
          },
          'viewCountText': {
            'simpleText': final String videoCount,
          }
        }) {
      return Video(
        VideoId(videoId),
        title,
        author,
        ChannelId(channelId),
        uploadDate.toDateTime(),
        uploadDate,
        uploadDate.toDateTime(),
        '',
        duration.toDuration(),
        ThumbnailSet(videoId),
        [],
        Engagement(
          videoCount.parseViewCount() ?? videoCount.parseInt() ?? 0,
          null,
          null,
        ),
        false,
      );
    }
    return null;
  }

  String? getContinuationToken() {
    return switch (contents) {
      [
        ...,
        {
          'continuationItemRenderer': {
            'continuationEndpoint': {
              'continuationCommand': {'token': final String token}
            }
          }
        }
      ] =>
        token,
      _ => null,
    };
  }

  const RelatedVideosClient(this.contents);

  Future<RelatedVideosClient?> nextPage(YoutubeHttpClient client) async {
    final continuation = getContinuationToken();
    if (continuation == null) {
      return null;
    }
    final response = await client
        .sendPost('next', {'continuation': continuation}, validate: true);
    if (response
        case {
          'onResponseReceivedEndpoints': [
            {
              'appendContinuationItemsAction': {
                'continuationItems': final List<dynamic> contents,
              }
            }
          ]
        }) {
      return RelatedVideosClient(
          contents.whereType<Map<String, dynamic>>().toList());
    }
    return null;
  }

  static Future<RelatedVideosClient?> get(
    YoutubeHttpClient httpClient,
    Video video,
  ) async {
    final watchPage = video.watchPage ??
        await retry<WatchPage>(
          httpClient,
          () async => WatchPage.get(httpClient, video.id.value),
        );

    final contents = watchPage.initialData.getRelatedVideosContent();
    if (contents == null) {
      return null;
    }
    return RelatedVideosClient(contents);
  }
}

extension _RelatedVideosExtInitialData on WatchPageInitialData {
  List<Map<String, dynamic>>? getRelatedVideosContent() {
    return switch (root) {
      {
        'contents': {
          'twoColumnWatchNextResults': {
            'secondaryResults': {
              'secondaryResults': {
                'results': [
                      _,
                      {
                        'itemSectionRenderer': {
                          'contents': final List<dynamic> results,
                        }
                      },
                      ...
                    ] ||
                    [
                      {
                        'itemSectionRenderer': {
                          'contents': final List<dynamic> results,
                        }
                      },
                      ...
                    ] ||
                    final List<dynamic> results
              }
            }
          },
        }
      } =>
        results.whereType<Map<String, dynamic>>().toList(),
      _ => null,
    };
  }
}
