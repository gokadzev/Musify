import 'package:collection/collection.dart';
import 'package:html/parser.dart' as parser;

import '../../../youtube_explode_dart.dart';
import '../../extensions/helpers_extension.dart';
import '../../retry.dart';
import '../models/initial_data.dart';
import '../models/youtube_page.dart';

// The WEB client stops issuing continuation tokens after ~200 videos; WEB_REMIX does not.
const _musicContext = {
  'client': {
    'clientName': 'WEB_REMIX',
    'clientVersion': '1.20250922.03.00',
    'hl': 'en',
    'gl': 'US',
  },
};

class PlaylistPage extends YoutubePage<_InitialData> {
  final String playlistId;
  final String? _visitorData;
  final bool _useMusicClient;

  /// Empty [videos] with this set is a failed request, not an empty playlist.
  final bool videosUnavailable;

  late final List<_Video> videos = initialData.playlistVideos;

  /// Whether another page can be asked for, even with no readable videos.
  bool get hasContinuation {
    final token = initialData.continuationToken;
    return token != null && token.isNotEmpty;
  }

  /// Whether a recognized item container holds zero items: known empty.
  bool get hasEmptyItemList => initialData.hasEmptyVideoItems;

  /// Whether an item container contained values that could not be read.
  bool get hasInvalidItemValues => initialData.hasInvalidItemValues;

  /// Whether the playlist is there at all, as opposed to gone.
  bool get exists => initialData.exists;

  late final String? title = initialData.title;
  late final String? description = initialData.description;
  late final String? author = initialData.author;
  late final int? viewCount = initialData.viewCount;
  late final int? videoCount = initialData.videoCount;

  PlaylistPage.id(this.playlistId, _InitialData initialData,
      [this._visitorData,
      this._useMusicClient = false,
      this.videosUnavailable = false])
      : super.fromInitialData(initialData);

  PlaylistPage.parse(String raw, this.playlistId)
      : _visitorData = null,
        _useMusicClient = false,
        videosUnavailable = false,
        super(parser.parse(raw), (root) => _InitialData(root));

  Future<PlaylistPage?> nextPage(YoutubeHttpClient httpClient) async {
    final token = initialData.continuationToken;
    if (token == null || token.isEmpty) return null;

    // A failed continuation throws, so partial lists are never cached whole.
    final data = _useMusicClient
        ? await httpClient.sendPost(
            'browse',
            {
              'context': _musicContext,
              'continuation': token,
            },
            validate: true)
        : await httpClient.sendContinuation('browse', token,
            headers: {
              'x-youtube-client-name': '1',
              'x-goog-visitor-id': _visitorData ?? '',
            },
            validate: true);

    final newInitialData = _InitialData(data);
    // No recognized item container is a failed page, not a real end.
    if (!newInitialData.hasVideoItems) {
      throw TransientFailureException(
          'Playlist continuation page had no readable item list.');
    }
    // A stuck token throws instead of ending the stream as if complete.
    if (newInitialData.continuationToken == token) {
      throw TransientFailureException(
          'Playlist continuation token did not advance.');
    }

    return PlaylistPage.id(
        playlistId, newInitialData, _visitorData, _useMusicClient);
  }

  /// Fetches the first page through the WEB_REMIX client, whose pagination is not capped.
  static Future<PlaylistPage> getViaMusicClient(
      YoutubeHttpClient httpClient, String id) {
    return retry(httpClient, () async {
      final data = await httpClient.sendPost(
          'browse',
          {
            'context': _musicContext,
            'browseId': id.startsWith('VL') ? id : 'VL$id',
          },
          validate: true);
      return PlaylistPage.id(id, _InitialData(data), null, true);
    });
  }

  static Future<PlaylistPage> get(YoutubeHttpClient httpClient, String id) {
    final url = 'https://www.youtube.com/playlist?list=$id&hl=en&persist_hl=1';
    return retry(httpClient, () async {
      final raw = await httpClient.getString(url);
      final page = PlaylistPage.parse(raw, id);
      if (page.initialData.exists && page.videos.isNotEmpty) return page;

      // Fallback: fetch via the browse API. Needed for Mixes and YT Music playlists
      // whose initial HTML page doesn't embed the video list.
      try {
        final data = await httpClient.sendPost(
            'browse',
            {
              'browseId': page.initialData.browseId ?? id,
            },
            headers: {
              'x-youtube-client-name': '1',
              'x-goog-visitor-id': page.initialData.visitorData ?? '',
            },
            validate: true);
        final browsePage = PlaylistPage.id(
            id, _InitialData(data), page.initialData.visitorData);
        if (browsePage.videos.isNotEmpty) return browsePage;
        // A continuation may still lead to the readable rows.
        if (page.hasContinuation) return page;
        if (browsePage.hasContinuation) return browsePage;
        if (!page.initialData.exists || (page.videoCount ?? 0) > 0) {
          // Gone, or it claims videos none of which could be read.
          return PlaylistPage.id(
              id, page.initialData, page.initialData.visitorData, false, true);
        }
        if (page.hasEmptyItemList || browsePage.hasEmptyItemList) {
          // A recognized empty container means the playlist is empty.
          return page;
        }
        // No recognized container anywhere: the list could not be read.
        return PlaylistPage.id(
            id, page.initialData, page.initialData.visitorData, false, true);
      } catch (_) {
        if (page.initialData.exists &&
            (page.hasContinuation ||
                ((page.videoCount ?? 0) == 0 && page.hasEmptyItemList))) {
          // A continuation or a recognized empty list already stands.
          return page;
        }
        // Metadata may be readable, but the list is not known empty.
        return PlaylistPage.id(
            id, page.initialData, page.initialData.visitorData, false, true);
      }
    });
  }
}

class _InitialData extends InitialData {
  _InitialData(super.root);

  String? get visitorData => root.getJson<String>(
      'responseContext/webResponseContextExtensionData/ytConfigData/visitorData');

  String? get browseId {
    final params =
        root.getJson<List<dynamic>>('responseContext/serviceTrackingParams');
    final gfeedback = params
        ?.whereType<JsonMap>()
        .firstWhereOrNull((e) => e['service'] == 'GFEEDBACK');
    final paramList = gfeedback?.getJson<List<dynamic>>('params');
    return (paramList
            ?.whereType<JsonMap>()
            .firstWhereOrNull((e) => e['key'] == 'browse_id'))
        ?.getT<String>('value');
  }

  bool get exists =>
      root.getJson<String>('alerts/0/alertRenderer/type') != 'ERROR';

  late final String? title =
      root.getJson<String>('metadata/playlistMetadataRenderer/title');

  late final String? description =
      root.getJson<String>('metadata/playlistMetadataRenderer/description');

  late final String? author = (root
          .getJson<List<dynamic>>('sidebar/playlistSidebarRenderer/items')
          ?.whereType<JsonMap>()
          .elementAtSafe(1))
      ?.getJson<List<dynamic>>(
        'playlistSidebarSecondaryInfoRenderer/videoOwner/videoOwnerRenderer/title/runs',
      )
      ?.whereType<Map<dynamic, dynamic>>()
      .toList()
      .parseRuns();

  late final int? viewCount = ((root
              .getJson<List<dynamic>>('sidebar/playlistSidebarRenderer/items')
              ?.whereType<JsonMap>()
              .firstOrNull)
          ?.getJson<List<dynamic>>('playlistSidebarPrimaryInfoRenderer/stats')
          ?.whereType<JsonMap>()
          .elementAtSafe(1))
      ?.getJson<String>('simpleText')
      .parseInt();

  late final int? videoCount = () {
    final stats = (root
            .getJson<List<dynamic>>('sidebar/playlistSidebarRenderer/items')
            ?.whereType<JsonMap>()
            .firstWhereOrNull(
                (e) => e['playlistSidebarPrimaryInfoRenderer'] != null))
        ?.getJson<List<dynamic>>('playlistSidebarPrimaryInfoRenderer/stats');
    if (stats == null) return null;

    for (final stat in stats.whereType<JsonMap>()) {
      final text = stat.getJson<String>('runs/0/text');
      final suffix = stat.getJson<String>('runs/1/text');
      if (text != null && suffix != null && suffix.contains('video')) {
        return text.parseInt();
      }
    }
    // Fallback: use the first stat if none was labelled "video".
    final first = stats.whereType<JsonMap>().firstOrNull;
    return first?.getJson<String>('runs/0/text').parseInt();
  }();

  String? get continuationToken {
    final items = _videoItems;
    if (items == null) return null;

    // Classic shape: continuationItemRenderer.
    final rendererItem =
        items.firstWhereOrNull((e) => e['continuationItemRenderer'] != null);
    if (rendererItem != null) {
      final endpoint = rendererItem
          .getJson<JsonMap>('continuationItemRenderer/continuationEndpoint');
      if (endpoint != null) {
        // Direct token.
        final token = endpoint.getJson<String>('continuationCommand/token');
        if (token != null) return token;

        // Some responses nest the token inside a commandExecutorCommand.
        final nested = endpoint
            .getJson<List<dynamic>>('commandExecutorCommand/commands')
            ?.whereType<JsonMap>()
            .map((c) => c.getJson<String>('continuationCommand/token'))
            .nonNulls
            .firstOrNull;
        if (nested != null) return nested;
      }
    }

    // Newer shape: continuationItemViewModel (seen alongside lockupViewModel
    // rows). Token sits under continuationCommand -> innertubeCommand ->
    // continuationCommand -> token (yes, doubly nested).
    final viewModelItem =
        items.firstWhereOrNull((e) => e['continuationItemViewModel'] != null);
    if (viewModelItem != null) {
      final token = viewModelItem.getJson<String>(
          'continuationItemViewModel/continuationCommand/innertubeCommand/continuationCommand/token');
      if (token != null) return token;

      // Defensive fallback in case the double-nesting isn't present.
      return viewModelItem.getJson<String>(
          'continuationItemViewModel/continuationCommand/token');
    }

    return null;
  }

  /// Whether a recognized item container is present, even holding zero items.
  bool get hasVideoItems =>
      _itemContainer != null &&
      (_itemContainer!.items.isNotEmpty || !_itemContainer!.hasInvalidValues);

  /// Whether a recognized item container holds zero items: known empty.
  bool get hasEmptyVideoItems =>
      _itemContainer != null &&
      _itemContainer!.items.isEmpty &&
      !_itemContainer!.hasInvalidValues;

  static ({List<JsonMap> items, bool hasInvalidValues}) _itemMaps(
      List<dynamic> items) {
    final maps = items.whereType<JsonMap>().toList();
    return (items: maps, hasInvalidValues: maps.length != items.length);
  }

  late final _itemContainer = _findVideoItems();

  List<JsonMap>? get _videoItems => _itemContainer?.items;

  bool get hasInvalidItemValues => _itemContainer?.hasInvalidValues ?? false;

  /// The flat list of items (videos + continuation marker) for the current page.
  /// Handles both continuation responses and initial page loads.
  ({List<JsonMap> items, bool hasInvalidValues})? _findVideoItems() {
    // Continuation responses arrive under onResponseReceivedActions/Commands.
    final actions = root.getJson<List<dynamic>>('onResponseReceivedActions') ??
        root.getJson<List<dynamic>>('onResponseReceivedCommands');
    if (actions != null) {
      for (final action in actions.whereType<JsonMap>()) {
        final items = action.getJson<List<dynamic>>(
                'appendContinuationItemsAction/continuationItems') ??
            action.getJson<List<dynamic>>(
                'reloadContinuationItemsCommand/continuationItems');
        if (items != null) return _itemMaps(items);
      }
    }

    // Music client: the rows sit in a musicPlaylistShelfRenderer.
    final musicSections = root.getJson<List<dynamic>>(
        'contents/twoColumnBrowseResultsRenderer/secondaryContents/sectionListRenderer/contents');
    for (final section
        in musicSections?.whereType<JsonMap>() ?? const <JsonMap>[]) {
      final contents =
          section.getJson<List<dynamic>>('musicPlaylistShelfRenderer/contents');
      if (contents != null) {
        return _itemMaps(contents);
      }
    }

    // Initial page: tabs → sectionList → itemSection → playlistVideoListRenderer.
    final tabs = root
        .getJson<List<dynamic>>('contents/twoColumnBrowseResultsRenderer/tabs');
    if (tabs == null) return null;

    for (final tab in tabs.whereType<JsonMap>()) {
      final sections = tab.getJson<List<dynamic>>(
          'tabRenderer/content/sectionListRenderer/contents');
      if (sections == null) continue;

      for (final section in sections.whereType<JsonMap>()) {
        final itemContents =
            section.getJson<List<dynamic>>('itemSectionRenderer/contents');
        if (itemContents == null) continue;

        for (final item in itemContents.whereType<JsonMap>()) {
          final contents =
              item.getJson<List<dynamic>>('playlistVideoListRenderer/contents');
          if (contents != null) {
            return _itemMaps(contents);
          }
        }

        // Newer layout: the videos sit directly in itemSectionRenderer/contents
        // as lockupViewModel entries, with no playlistVideoListRenderer wrapper
        // at all. Confirmed against live playlists on 2026-09-27 (see
        // https://github.com/OrionZ43/youtube_explode_dart/commit/cf8f881).
        if (itemContents.any((e) =>
            e is Map &&
            (e.containsKey('lockupViewModel') ||
                e.containsKey('continuationItemRenderer')))) {
          return _itemMaps(itemContents);
        }
      }
    }
    return null;
  }

  List<_Video> get playlistVideos {
    final items = _videoItems;
    if (items == null) return const [];

    final result = <_Video>[];
    for (final item in items) {
      // One malformed row must not take the whole playlist down with it.
      try {
        final renderer = item.getJson<JsonMap>('playlistVideoRenderer') ??
            item.getJson<JsonMap>(
                'richItemRenderer/content/playlistVideoRenderer');
        if (renderer != null) {
          final video = _RendererVideo(renderer);
          if (video.id.isNotEmpty) result.add(video);
          continue;
        }

        // YouTube moved playlist rows (both on the initial page and on
        // continuation/pagination requests) to a component-based
        // `lockupViewModel` layout. Playlists also list channels and other
        // playlists this way, so only keep entries that are actually videos.
        final lockup = item.getJson<JsonMap>('lockupViewModel');
        if (lockup != null &&
            lockup['contentType'] == 'LOCKUP_CONTENT_TYPE_VIDEO') {
          final video = _LockupVideo(lockup);
          if (video.id.isNotEmpty) result.add(video);
          continue;
        }

        final musicRow =
            item.getJson<JsonMap>('musicResponsiveListItemRenderer');
        if (musicRow != null) {
          final video = _MusicVideo(musicRow);
          // Rows for unavailable tracks carry no video id.
          if (video.id.isNotEmpty) result.add(video);
        }
      } catch (_) {
        continue;
      }
    }
    return result;
  }
}

/// A single entry of a playlist page, in either of the two layouts YouTube
/// serves: the classic `playlistVideoRenderer` or the newer `lockupViewModel`.
abstract class _Video {
  String get id;
  String get author;
  String get channelId;
  String get title;
  String get description;
  Duration? get duration;
  int get viewCount;
  String? get uploadDateRaw;
}

/// The classic playlist row: `playlistVideoRenderer` (or the same, nested
/// inside `richItemRenderer`).
class _RendererVideo implements _Video {
  final JsonMap root;
  _RendererVideo(this.root);

  @override
  String get id => root.getT<String>('videoId') ?? '';

  @override
  String get author =>
      root
          .getJson<List<dynamic>>('ownerText/runs')
          ?.whereType<Map<dynamic, dynamic>>()
          .toList()
          .parseRuns() ??
      root
          .getJson<List<dynamic>>('shortBylineText/runs')
          ?.whereType<Map<dynamic, dynamic>>()
          .toList()
          .parseRuns() ??
      '';

  @override
  String get channelId =>
      root.getJson<String>(
          'ownerText/runs/0/navigationEndpoint/browseEndpoint/browseId') ??
      root.getJson<String>(
          'shortBylineText/runs/0/navigationEndpoint/browseEndpoint/browseId') ??
      root.getJson<String>(
          'shortBylineText/runs/0/navigationEndpoint/showDialogCommand/panelLoadingStrategy/inlineContent/dialogViewModel/customContent/listViewModel/listItems/0/listItemViewModel/rendererContext/commandContext/onTap/innertubeCommand/browseEndpoint/browseId') ??
      '';

  @override
  String get title =>
      root
          .getJson<List<dynamic>>('title/runs')
          ?.whereType<Map<dynamic, dynamic>>()
          .toList()
          .parseRuns() ??
      '';

  @override
  String get description =>
      root
          .getJson<List<dynamic>>('descriptionSnippet')
          ?.whereType<Map<dynamic, dynamic>>()
          .toList()
          .parseRuns() ??
      '';

  @override
  Duration? get duration =>
      root.getJson<String>('lengthText/simpleText')?.toDuration();

  @override
  int get viewCount =>
      root.getJson<String>('viewCountText/simpleText').parseInt() ??
      _videoInfo?.split('•').elementAtSafe(0)?.stripNonDigits().parseInt() ??
      0;

  @override
  String? get uploadDateRaw => _videoInfo?.split('•').elementAtSafe(1);

  String? get _videoInfo => root
      .getJson<List<dynamic>>('videoInfo/runs')
      ?.whereType<Map<dynamic, dynamic>>()
      .toList()
      .parseRuns();
}

/// The layout YouTube moved playlists to: every entry is a `lockupViewModel`
/// with a flat `contentId` and a `lockupMetadataViewModel` for the text.
class _LockupVideo implements _Video {
  final JsonMap root;
  _LockupVideo(this.root);

  JsonMap? get _metadata =>
      root.getJson<JsonMap>('metadata/lockupMetadataViewModel');

  @override
  String get id => root.getT<String>('contentId') ?? '';

  @override
  String get title =>
      _metadata?.getJson<String>('title/content') ??
      root.getJson<String>('metadata/lockupMetadataViewModel/title/content') ??
      '';

  /// The channel name is the first metadata row under the title.
  @override
  String get author =>
      _metadata?.getJson<String>(
          'metadata/contentMetadataViewModel/metadataRows/0/metadataParts/0/text/content') ??
      '';

  @override
  String get channelId =>
      _metadata?.getJson<String>('image/decoratedAvatarViewModel/avatar/avatarViewModel/rendererContext/commandContext/onTap/innertubeCommand/browseEndpoint/browseId') ??
      _metadata?.getJson<String>(
          'image/decoratedAvatarViewModel/rendererContext/commandContext/onTap/innertubeCommand/browseEndpoint/browseId') ??
      _metadata?.getJson<String>(
          'metadata/contentMetadataViewModel/metadataRows/0/metadataParts/0/text/commandRuns/0/onTap/innertubeCommand/browseEndpoint/browseId') ??
      '';

  @override
  String get description => '';

  /// Duration lives in the badge drawn over the thumbnail ("4:20").
  @override
  Duration? get duration {
    final overlays =
        root.getJson<List<dynamic>>('contentImage/thumbnailViewModel/overlays');
    if (overlays == null) return null;
    for (final overlay in overlays.whereType<JsonMap>()) {
      final badges = overlay
          .getJson<List<dynamic>>('thumbnailBottomOverlayViewModel/badges');
      if (badges == null) continue;
      for (final badge in badges.whereType<JsonMap>()) {
        final text = badge.getJson<String>('thumbnailBadgeViewModel/text');
        final parsed = text?.toDuration();
        if (parsed != null) return parsed;
      }
    }
    return null;
  }

  /// Not served in this layout.
  @override
  int get viewCount => 0;

  @override
  String? get uploadDateRaw => null;
}

/// A row of the WEB_REMIX layout: `musicResponsiveListItemRenderer`.
class _MusicVideo implements _Video {
  final JsonMap root;
  _MusicVideo(this.root);

  List<Map<dynamic, dynamic>> _runs(int column) =>
      root
          .getJson<List<dynamic>>(
              'flexColumns/$column/musicResponsiveListItemFlexColumnRenderer/text/runs')
          ?.whereType<Map<dynamic, dynamic>>()
          .toList() ??
      const [];

  @override
  String get id => root.getJson<String>('playlistItemData/videoId') ?? '';

  @override
  String get title => _runs(0).parseRuns();

  @override
  String get author => _runs(1).parseRuns();

  // Tracks without an artist page still need a syntactically valid channel id.
  @override
  String get channelId =>
      root.getJson<String>(
          'flexColumns/1/musicResponsiveListItemFlexColumnRenderer/text/runs/0/navigationEndpoint/browseEndpoint/browseId') ??
      'UC0000000000000000000000';

  @override
  String get description => '';

  @override
  Duration? get duration => root
      .getJson<String>(
          'fixedColumns/0/musicResponsiveListItemFixedColumnRenderer/text/runs/0/text')
      ?.toDuration();

  @override
  int get viewCount => 0;

  @override
  String? get uploadDateRaw => null;
}
