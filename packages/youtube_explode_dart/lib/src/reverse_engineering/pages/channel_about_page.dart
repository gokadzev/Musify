import 'package:collection/collection.dart';
import 'package:html/parser.dart' as parser;

import '../../../youtube_explode_dart.dart';
import '../../extensions/helpers_extension.dart';
import '../../retry.dart';
import '../models/initial_data.dart';
import '../models/youtube_page.dart';

///
class ChannelAboutPage extends YoutubePage<_InitialData> {
  ///
  String? get description => initialData.description;

  ///
  int? get viewCount => initialData.viewCount;

  ///
  String? get joinDate => initialData.joinDate;

  ///
  String get title => initialData.title;

  ///
  List<JsonMap> get avatar => initialData.avatar;

  ///
  String? get country => initialData.country;

  ///
  List<ChannelLink> get channelLinks => initialData.channelLinks;

  ///
  ChannelAboutPage.parse(String raw)
      : super(parser.parse(raw), (root) => _InitialData(root));

  ///
  static Future<ChannelAboutPage> get(YoutubeHttpClient httpClient, String id) {
    final url = 'https://www.youtube.com/channel/$id/about?hl=en';

    return retry(httpClient, () async {
      final raw = await httpClient.getString(url);
      final result = ChannelAboutPage.parse(raw);

      return result;
    });
  }

  ///
  static Future<ChannelAboutPage> getByUsername(
    YoutubeHttpClient httpClient,
    String username,
  ) {
    final url = 'https://www.youtube.com/user/$username/about?hl=en';

    return retry(httpClient, () async {
      final raw = await httpClient.getString(url);
      final result = ChannelAboutPage.parse(raw);

      return result;
    });
  }
}

final _urlExp = RegExp(r'q=([^=]*)$');

class _InitialData extends InitialData {
  late final JsonMap content = _getContentContext();

  _InitialData(super.root);

  JsonMap _getContentContext() {
    // A shape change anywhere in the chain reads as an empty about page.
    final tabs = root
        .getJson<List<dynamic>>('contents/twoColumnBrowseResultsRenderer/tabs');
    final tabWithContent = tabs
        ?.whereType<JsonMap>()
        .firstWhereOrNull((e) => e['tabRenderer']?['content'] != null);
    final sectionContents = tabWithContent
        ?.getJson<JsonMap>('tabRenderer/content/sectionListRenderer')
        ?.getJson<List<dynamic>>('contents');
    final firstSection = sectionContents?.whereType<JsonMap>().firstOrNull;
    final itemContents =
        firstSection?.getJson<List<dynamic>>('itemSectionRenderer/contents');
    final firstItem = itemContents?.whereType<JsonMap>().firstOrNull;
    return firstItem?.getJson<JsonMap>('channelAboutFullMetadataRenderer') ??
        const {};
  }

  late final String? description =
      content.getJson<String>('description/simpleText');

  late final List<ChannelLink> channelLinks = _channelLinks();

  List<ChannelLink> _channelLinks() {
    final primary = content.getJson<List<dynamic>>('primaryLinks');
    if (primary != null) {
      return [
        for (final e in primary.whereType<JsonMap>())
          ChannelLink(
            e.getJson<String>('title/simpleText') ?? '',
            extractUrl(
              e.getJson<String>(
                    'navigationEndpoint/commandMetadata/webCommandMetadata/url',
                  ) ??
                  e.getJson<String>(
                    'navigationEndpoint/urlEndpoint/url',
                  ) ??
                  '',
            ),
            Uri.parse(
              jsonMapOrNull(
                    e.getJson<List<dynamic>>('icon/thumbnails')?.firstOrNull,
                  )?.getT<String>('url') ??
                  '',
            ),
          ),
      ];
    }
    final links = content.getJson<List<dynamic>>('links');
    if (links == null) return const [];
    return [
      for (final e in links.whereType<JsonMap>())
        if (e.getJson<JsonMap>('channelExternalLinkViewModel')
            case final viewModel?)
          // A link without a readable address is dropped, not the page.
          if (viewModel.getJson<String>('link/content') case final link?
              when link.isNotEmpty)
            ChannelLink(
              viewModel.getJson<String>('title/content') ?? '',
              Uri.parse('https://$link'),
              // Youtube doesn't provide icons anymore.
              Uri(),
            ),
    ];
  }

  late final int? viewCount =
      content.getJson<String>('viewCountText/simpleText').parseInt();

  late final String? joinDate =
      content.getJson<String>('joinedDateText/runs/1/text');

  late final String title = content.getJson<String>('title/simpleText') ?? '';

  late final List<JsonMap> avatar = content
          .getJson<List<dynamic>>('avatar/thumbnails')
          ?.whereType<JsonMap>()
          .where((e) => e['url'] is String)
          .toList() ??
      const [];

  late final String? country = content.getJson<String>('country/simpleText');

  Uri extractUrl(String text) =>
      Uri.parse(Uri.decodeFull(_urlExp.firstMatch(text)?.group(1) ?? ''));
}
