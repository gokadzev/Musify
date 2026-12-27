import '../../channels/channel_id.dart';
import '../../reverse_engineering/clients/comments_client.dart' as re;
import '../../reverse_engineering/youtube_http_client.dart';
import '../videos.dart';

/// Queries related to comments of YouTube videos.
class CommentsClient {
  final YoutubeHttpClient _httpClient;

  /// Initializes an instance of [CommentsClient]
  CommentsClient(this._httpClient);

  /// Returns a [List<Comment>] containing the first batch of comments or null if the video has comments disabled.
  /// You can use [CommentsList.nextPage()] to get the next batch of comments.
  ///
  /// WARNING: As of v2.2.0 this is broken due to yt updates.
  Future<CommentsList?> getComments(Video video) async {
    if (video.watchPage == null) {
      return null;
    }

    final page = await re.CommentsClient.get(_httpClient, video);

    if (page == null || page.comments == null) {
      return null;
    }

    return CommentsList(
      _commentsOf(page),
      page.getCommentsCount(),
      page,
      _httpClient,
    );
  }

  /// The readable comments of a page; unusable ones are skipped.
  List<Comment> _commentsOf(re.CommentsClient page) {
    final comments = <Comment>[];
    for (final e in page.comments ?? const []) {
      try {
        comments.add(Comment(
          e.author,
          ChannelId(e.channelId),
          e.text,
          e.likeCount ?? 0,
          e.publishTime,
          e.repliesCount ?? 0,
          e.isHearted,
          e.continuation,
        ));
      } catch (_) {
        continue;
      }
    }
    return comments;
  }

  Future<CommentsList?> getReplies(Comment comment) async {
    if (comment.continuation == null) {
      return null;
    }

    final page =
        await re.CommentsClient.getReplies(_httpClient, comment.continuation!);

    if (page == null || page.comments == null) {
      return null;
    }

    return CommentsList(
      _commentsOf(page),
      0,
      page,
      _httpClient,
    );
  }
}
