/*
 *     Copyright (C) 2026 Valeri Gokadze
 *
 *     Musify is free software: you can redistribute it and/or modify
 *     it under the terms of the GNU General Public License as published by
 *     the Free Software Foundation, either version 3 of the License, or
 *     (at your option) any later version.
 *
 *     Musify is distributed in the hope that it will be useful,
 *     but WITHOUT ANY WARRANTY; without even the implied warranty of
 *     MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 *     GNU General Public License for more details.
 *
 *     You should have received a copy of the GNU General Public License
 *     along with this program.  If not, see <https://www.gnu.org/licenses/>.
 *
 *
 *     For more information about Musify, including how to contribute,
 *     please visit: https://github.com/gokadzev/Musify
 */

import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:musify/utilities/data_export_archive.dart';
import 'package:musify/utilities/listening_stats_utils.dart';
import 'package:xml/xml_events.dart';

/// Services whose listening history can be imported, by source id.
abstract final class ListeningHistorySource {
  static const spotify = 'spotify';
  static const youtubeMusic = 'ytmusic';
  static const deezer = 'deezer';

  static const names = {
    spotify: 'Spotify',
    youtubeMusic: 'YouTube Music',
    deezer: 'Deezer',
  };
}

/// Plays shorter than this are not counted, like Musify's own plays.
const importedPlayMinSeconds = 30;

/// Google Takeout has no listening time: a YouTube Music play counts as an
/// average song.
const estimatedYoutubeMusicPlaySeconds = 210;

/// One play read from another service's data export, as the service wrote
/// it: titles and artists are not matched against YouTube.
class ImportedPlay {
  const ImportedPlay({
    required this.source,
    required this.playedAt,
    required this.seconds,
    required this.title,
    required this.artist,
    this.album,
    this.trackId,
    this.youtubeId,
    this.isDurationEstimated = false,
  });

  /// A [ListeningHistorySource] id.
  final String source;

  /// When the play started, in local time.
  final DateTime playedAt;

  /// Seconds listened.
  final int seconds;

  final String title;
  final String artist;
  final String? album;

  /// The service's own id of the track: Spotify track id, or ISRC for
  /// Deezer.
  final String? trackId;

  /// The YouTube video id, for YouTube Music plays.
  final String? youtubeId;

  /// True when the export has no listening time and [seconds] is
  /// [estimatedYoutubeMusicPlaySeconds].
  final bool isDurationEstimated;

  DateTime get endedAt => playedAt.add(Duration(seconds: seconds));

  /// Identifies the song: its YouTube id, or else its normalized title and
  /// artist, so the same song from two services gets the same key.
  String get songKey => youtubeId ?? 'n:${listeningMatchKey(title, artist)}';

  /// Identifies this play: importing the same export again gives the same
  /// id.
  String get id => '$source|$songKey|${playedAt.millisecondsSinceEpoch}';

  @override
  String toString() => 'ImportedPlay($id, ${seconds}s)';
}

/// Lowercases [text] and drops what differs between services for the same
/// song: bracketed notes (`(Remastered)`, `[Official Video]`), featured
/// artists, YouTube's ` - Topic` channels and punctuation.
String normalizeListeningText(String text) => text
    .toLowerCase()
    .replaceFirst(RegExp(r'\s+-\s+topic$'), '')
    .replaceAll(RegExp(r'[(\[][^)\]]*[)\]]'), ' ')
    .replaceFirst(RegExp(r'\s(feat\.?|ft\.|featuring)\s.*$'), '')
    .replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), ' ')
    .trim();

/// Identifies a song across services from its title and first artist.
String listeningMatchKey(String title, String artist) {
  final firstArtist = artist.split(RegExp(',|&| x | feat')).first.trim();
  // Uploads that are not official audio are often titled "Artist - Song".
  final song = firstArtist.isEmpty
      ? title
      : title.replaceFirst(
          RegExp(
            '^${RegExp.escape(firstArtist)}\\s+[-–]\\s+',
            caseSensitive: false,
          ),
          '',
        );
  return '${normalizeListeningText(firstArtist)}|'
      '${normalizeListeningText(song)}';
}

/// [plays] without the plays already in [existing] or repeated among
/// [plays]: same source and song, ending within a minute. This
/// catches an export imported twice, Spotify's yearly history (minute
/// precision) next to the extended one, and Takeout's JSON next to its HTML.
List<ImportedPlay> withoutDuplicatePlays(
  Iterable<ImportedPlay> plays, {
  Iterable<ImportedPlay> existing = const [],
}) {
  const tolerance = Duration(minutes: 1);
  final known = <String, List<DateTime>>{};
  void remember(ImportedPlay play) => known
      .putIfAbsent('${play.source}|${play.songKey}', () => [])
      .add(play.endedAt);

  existing.forEach(remember);
  final kept = <ImportedPlay>[];
  for (final play in plays) {
    final ends = known['${play.source}|${play.songKey}'] ?? const [];
    if (ends.any((end) => end.difference(play.endedAt).abs() <= tolerance)) {
      continue;
    }
    remember(play);
    kept.add(play);
  }
  return kept;
}

/// What was found in a data export.
class ListeningHistoryImport {
  List<ImportedPlay> plays = [];

  /// Plays below [importedPlayMinSeconds].
  int tooShort = 0;

  /// Entries that are not songs (podcasts, videos outside YouTube Music) or
  /// that could not be read, such as dates in an unknown language.
  int skipped = 0;

  /// Plays found twice in the export.
  int duplicates = 0;

  bool get isEmpty => plays.isEmpty;

  Map<String, List<ImportedPlay>> get playsBySource {
    final bySource = <String, List<ImportedPlay>>{};
    for (final play in plays) {
      bySource.putIfAbsent(play.source, () => []).add(play);
    }
    return bySource;
  }

  /// Adds a play that was listened for [seconds], ending at [endedAt].
  void _addTimed(
    String source, {
    required String title,
    required String artist,
    required DateTime endedAt,
    required int seconds,
    String? album,
    String? trackId,
  }) {
    if (title.isEmpty) {
      skipped++;
      return;
    }
    if (seconds < importedPlayMinSeconds) {
      tooShort++;
      return;
    }
    plays.add(
      ImportedPlay(
        source: source,
        playedAt: endedAt.subtract(Duration(seconds: seconds)).toLocal(),
        seconds: seconds,
        title: title,
        artist: artist,
        album: album == null || album.isEmpty ? null : album,
        trackId: trackId == null || trackId.isEmpty ? null : trackId,
      ),
    );
  }
}

/// Reads every listening history found in [archive]: Spotify (extended and
/// yearly), YouTube Music from Google Takeout (JSON or HTML) and Deezer.
ListeningHistoryImport readListeningHistory(DataExportArchive archive) {
  final result = ListeningHistoryImport();

  // Extended history: `endsong_*.json` in older exports.
  final extended = [
    ...archive.find(prefix: 'streaming_history_audio', extensions: ['.json']),
    ...archive.find(prefix: 'endsong', extensions: ['.json']),
  ];
  for (final path in extended) {
    _readSpotifyExtended(archive.readJson(path), result);
  }
  final yearly = archive
      .find(prefix: 'streaminghistory', extensions: ['.json'])
      .where((path) => !DataExportArchive.baseName(path).contains('podcast'));
  // The yearly history is a subset of the extended one.
  if (extended.isEmpty) {
    for (final path in yearly) {
      _readSpotifyYearly(archive.readJson(path), result);
    }
  }

  final spotifyFiles = {...extended, ...yearly};
  for (final path in archive.find(extensions: ['.json'])) {
    if (spotifyFiles.contains(path)) continue;
    final json = archive.readJson(path);
    if (json is List) readTakeoutJson(json, result);
  }
  for (final path in archive.find(extensions: ['.html', '.htm'])) {
    final text = archive.readText(path);
    if (text != null && text.contains('music.youtube.com/watch')) {
      readTakeoutHtml(text, result);
    }
  }
  for (final path in archive.find(extensions: ['.xlsx'])) {
    final bytes = archive.readBytes(path);
    if (bytes != null) readDeezerWorkbook(bytes, result);
  }
  // Deezer does not document its export: a CSV with the same columns is
  // read too.
  for (final path in archive.find(extensions: ['.csv'])) {
    final text = archive.readText(path);
    if (text != null) _readDeezerSheet(parseCsvRows(text), result);
  }

  final unique = withoutDuplicatePlays(result.plays);
  result
    ..duplicates = result.plays.length - unique.length
    ..plays = unique;
  return result;
}

void _readSpotifyExtended(Object? json, ListeningHistoryImport result) {
  if (json is! List) return;
  for (final entry in json) {
    if (entry is! Map) continue;
    final title = entry['master_metadata_track_name']?.toString().trim();
    final endedAt = DateTime.tryParse(entry['ts']?.toString() ?? '');
    final ms = entry['ms_played'];
    // Podcast episodes and audiobooks have no track name.
    if (title == null || endedAt == null || ms is! num) {
      result.skipped++;
      continue;
    }
    result._addTimed(
      ListeningHistorySource.spotify,
      title: title,
      artist:
          entry['master_metadata_album_artist_name']?.toString().trim() ?? '',
      album: entry['master_metadata_album_album_name']?.toString().trim(),
      trackId: entry['spotify_track_uri']?.toString().split(':').last,
      endedAt: endedAt,
      seconds: ms ~/ 1000,
    );
  }
}

void _readSpotifyYearly(Object? json, ListeningHistoryImport result) {
  if (json is! List) return;
  for (final entry in json) {
    if (entry is! Map) continue;
    // `2024-01-31 18:04`, in UTC.
    final endTime = entry['endTime']?.toString() ?? '';
    final endedAt = DateTime.tryParse('${endTime.replaceFirst(' ', 'T')}Z');
    final ms = entry['msPlayed'];
    if (endedAt == null || ms is! num) {
      result.skipped++;
      continue;
    }
    result._addTimed(
      ListeningHistorySource.spotify,
      title: entry['trackName']?.toString().trim() ?? '',
      artist: entry['artistName']?.toString().trim() ?? '',
      endedAt: endedAt,
      seconds: ms ~/ 1000,
    );
  }
}

final _videoIdPattern = RegExp(r'[?&]v=([\w-]{11})');

/// "Watched X" in the languages Takeout writes it in.
final _watchedPrefix = RegExp(
  r'^(Watched|Vous avez regardé|Has visto|Hai guardato|Assistiu a|Viste)\s+',
);
final _watchedSuffix = RegExp(r'\s+(angesehen|bekeken)$');

String _cleanArtist(String artist) =>
    artist.replaceFirst(RegExp(r'\s+-\s+Topic$'), '').trim();

void _addYoutubeMusicPlay(
  ListeningHistoryImport result, {
  required String videoId,
  required String title,
  required String artist,
  required DateTime playedAt,
}) {
  result.plays.add(
    ImportedPlay(
      source: ListeningHistorySource.youtubeMusic,
      playedAt: playedAt.toLocal(),
      seconds: estimatedYoutubeMusicPlaySeconds,
      title: title,
      artist: _cleanArtist(artist),
      youtubeId: videoId,
      isDurationEstimated: true,
    ),
  );
}

/// Reads `watch-history.json` from Google Takeout, keeping YouTube Music.
void readTakeoutJson(List<dynamic> json, ListeningHistoryImport result) {
  // Other JSON lists of an export are not activity logs.
  final first = json.firstOrNull;
  if (first is! Map || !first.containsKey('header')) return;
  for (final entry in json) {
    if (entry is! Map || entry['header'] != 'YouTube Music') continue;

    final videoId = _videoIdPattern
        .firstMatch(entry['titleUrl']?.toString() ?? '')
        ?.group(1);
    final playedAt = DateTime.tryParse(entry['time']?.toString() ?? '');
    final title = (entry['title']?.toString() ?? '')
        .replaceFirst(_watchedPrefix, '')
        .replaceFirst(_watchedSuffix, '')
        .trim();
    // Removed videos keep their URL as title.
    if (videoId == null || playedAt == null || title.startsWith('http')) {
      result.skipped++;
      continue;
    }
    final subtitles = entry['subtitles'];
    final channel = subtitles is List ? subtitles.firstOrNull : null;
    final artist = channel is Map ? channel['name']?.toString() ?? '' : '';
    _addYoutubeMusicPlay(
      result,
      videoId: videoId,
      title: title,
      artist: artist,
      playedAt: playedAt,
    );
  }
}

final _htmlCell = RegExp(
  r'<a href="https://music\.youtube\.com/watch\?v=([\w-]{11})[^"]*">([^<]*)</a>'
  r'(?:<br>\s*<a href="[^"]*">([^<]*)</a>)?<br>([^<]*)<br>',
);

/// Reads `watch-history.html` from Google Takeout, keeping YouTube Music.
///
/// Dates are written in the account's language with no stable format:
/// [parseTakeoutHtmlDate] reads the common languages, other entries are
/// skipped (the JSON export avoids this).
void readTakeoutHtml(String html, ListeningHistoryImport result) {
  for (final cell in html.split('class="outer-cell')) {
    if (!cell.contains('>YouTube Music<')) continue;
    final match = _htmlCell.firstMatch(cell);
    if (match == null) {
      result.skipped++;
      continue;
    }
    final playedAt = parseTakeoutHtmlDate(_unescape(match.group(4)!));
    final title = _unescape(match.group(2)!).trim();
    if (playedAt == null || title.startsWith('http')) {
      result.skipped++;
      continue;
    }
    _addYoutubeMusicPlay(
      result,
      videoId: match.group(1)!,
      title: title,
      artist: _unescape(match.group(3) ?? ''),
      playedAt: playedAt,
    );
  }
}

String _unescape(String text) => text
    .replaceAllMapped(
      RegExp('&#(x?)([0-9a-fA-F]+);'),
      (m) => String.fromCharCode(
        int.parse(m.group(2)!, radix: m.group(1)!.isEmpty ? 10 : 16),
      ),
    )
    .replaceAll('&nbsp;', ' ')
    .replaceAll('&quot;', '"')
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&amp;', '&');

/// Month name prefixes in English, French, German, Spanish, Italian and
/// Portuguese, without accents.
const _monthPrefixes = {
  'jan': 1, 'ene': 1, 'gen': 1, //
  'feb': 2, 'fev': 2, //
  'mar': 3, 'maer': 3, //
  'apr': 4, 'avr': 4, 'abr': 4, //
  'may': 5, 'mai': 5, 'mag': 5, //
  'jun': 6, 'juin': 6, 'giu': 6, //
  'jul': 7, 'juil': 7, 'lug': 7, //
  'aug': 8, 'aout': 8, 'ago': 8, //
  'sep': 9, 'set': 9, //
  'oct': 10, 'okt': 10, 'ott': 10, 'out': 10, //
  'nov': 11, //
  'dec': 12, 'dez': 12, 'dic': 12,
};

String _withoutAccents(String text) => text
    .replaceAll(RegExp('[àâä]'), 'a')
    .replaceAll(RegExp('[éèêë]'), 'e')
    .replaceAll(RegExp('[ûüù]'), 'u')
    .replaceAll(RegExp('[îï]'), 'i')
    .replaceAll(RegExp('[ôö]'), 'o');

/// UTC offsets, in hours, of the time zone names Takeout writes most.
const _zoneOffsets = {
  'utc': 0.0, 'gmt': 0.0, 'wet': 0.0, 'bst': 1.0, 'west': 1.0, //
  'cet': 1.0, 'mez': 1.0, 'cest': 2.0, 'mesz': 2.0, //
  'eet': 2.0, 'eest': 3.0, 'msk': 3.0, //
  'est': -5.0, 'edt': -4.0, 'cst': -6.0, 'cdt': -5.0, //
  'mst': -7.0, 'mdt': -6.0, 'pst': -8.0, 'pdt': -7.0, //
  'jst': 9.0, 'kst': 9.0, 'aest': 10.0, 'aedt': 11.0,
};

/// The UTC offset written after a Takeout HTML time (`CEST`, `GMT+2`,
/// `UTC-03:30`), or null when there is none or it is unknown.
Duration? _zoneOffset(String text) {
  final match = RegExp(
    r'\b([A-Za-z]{2,5})(?:([+\-−])(\d{1,2})(?::?(\d{2}))?)?\s*$',
  ).firstMatch(text.trim());
  if (match == null) return null;
  final base = _zoneOffsets[match.group(1)!.toLowerCase()];
  if (base == null) return null;
  var minutes = (base * 60).round();
  if (match.group(2) != null) {
    final sign = match.group(2) == '+' ? 1 : -1;
    minutes +=
        sign *
        (int.parse(match.group(3)!) * 60 + int.parse(match.group(4) ?? '0'));
  }
  return Duration(minutes: minutes);
}

/// Reads a Takeout HTML date such as `Dec 8, 2026, 2:03:22 PM CET`,
/// `8 déc. 2026, 14:03:22 UTC+1` or `08.12.2026, 14:03:22 MEZ`. The time is
/// converted from the time zone written after it, or read as local time.
DateTime? parseTakeoutHtmlDate(String text) {
  final time = RegExp(
    r'(\d{1,2}):(\d{2})(?::(\d{2}))?\s*([ap]\.?\s?m\.?)?',
    caseSensitive: false,
  ).firstMatch(text);
  if (time == null) return null;
  final datePart = text.substring(0, time.start);

  int? day;
  int? month;
  int? year;
  final numeric = RegExp(r'(\d{1,2})[./-](\d{1,2})[./-](\d{4})')
      .firstMatch(datePart);
  if (numeric != null) {
    // Takeout spells months out in English, so numeric dates are day first.
    day = int.parse(numeric.group(1)!);
    month = int.parse(numeric.group(2)!);
    year = int.parse(numeric.group(3)!);
  } else {
    final lower = _withoutAccents(datePart.toLowerCase());
    for (final word in RegExp('[a-z]+').allMatches(lower)) {
      final name = word.group(0)!;
      final prefix = _monthPrefixes.keys
          .where(name.startsWith)
          .fold('', (best, p) => p.length > best.length ? p : best);
      if (prefix.isNotEmpty) {
        month = _monthPrefixes[prefix];
        break;
      }
    }
    final numbers = RegExp(r'\d+')
        .allMatches(datePart)
        .map((m) => int.parse(m.group(0)!))
        .toList();
    year = numbers.where((n) => n > 1900).firstOrNull;
    day = numbers.where((n) => n >= 1 && n <= 31).firstOrNull;
  }
  if (day == null || month == null || year == null) return null;
  if (month < 1 || month > 12) return null;

  var hour = int.parse(time.group(1)!);
  final meridiem = time.group(4)?.toLowerCase();
  if (meridiem != null) {
    final isPm = meridiem.startsWith('p');
    if (hour == 12) hour = 0;
    if (isPm) hour += 12;
  }
  final minute = int.parse(time.group(2)!);
  final second = int.parse(time.group(3) ?? '0');
  final offset = _zoneOffset(text.substring(time.end));
  if (offset == null) return DateTime(year, month, day, hour, minute, second);
  return DateTime.utc(
    year,
    month,
    day,
    hour,
    minute,
    second,
  ).subtract(offset).toLocal();
}

/// Reads the listening history sheet of Deezer's personal data export
/// (`deezer-data_*.xlsx`).
void readDeezerWorkbook(List<int> bytes, ListeningHistoryImport result) {
  final Archive zip;
  try {
    zip = ZipDecoder().decodeBytes(bytes);
  } on Object {
    return;
  }
  String? text(String name) {
    final file = zip.findFile(name);
    return file == null
        ? null
        : utf8.decode(file.content, allowMalformed: true);
  }

  final workbook = text('xl/workbook.xml');
  final rels = text('xl/_rels/workbook.xml.rels');
  if (workbook == null || rels == null) return;

  final targets = <String, String>{};
  for (final element in _startElements(rels, 'Relationship')) {
    final id = _attribute(element, 'Id');
    final target = _attribute(element, 'Target');
    if (id == null || target == null) continue;
    targets[id] = target.startsWith('/')
        ? target.substring(1)
        : 'xl/${target.replaceFirst('./', '')}';
  }
  final sheets = <String, String>{};
  for (final element in _startElements(workbook, 'sheet')) {
    final name = _attribute(element, 'name');
    final target = targets[_attribute(element, 'r:id') ?? ''];
    if (name != null && target != null) sheets[name] = target;
  }

  final shared = _sharedStrings(text('xl/sharedStrings.xml'));
  bool isHistory(String name) {
    final lower = name.toLowerCase();
    return lower.contains('listen') || lower.contains('coute');
  }

  final ordered = [
    ...sheets.keys.where(isHistory),
    ...sheets.keys.where((name) => !isHistory(name)),
  ];
  for (final name in ordered) {
    final xml = text(sheets[name]!);
    if (xml != null && _readDeezerSheet(_rows(xml, shared), result)) return;
  }
}

Iterable<XmlStartElementEvent> _startElements(String xml, String name) =>
    parseEvents(xml)
        .whereType<XmlStartElementEvent>()
        .where((e) => e.name == name || e.name.endsWith(':$name'));

String? _attribute(XmlStartElementEvent element, String name) {
  for (final attribute in element.attributes) {
    if (attribute.name == name) return attribute.value;
  }
  return null;
}

List<String> _sharedStrings(String? xml) {
  if (xml == null) return const [];
  final strings = <String>[];
  StringBuffer? current;
  var inText = false;
  for (final event in parseEvents(xml)) {
    if (event is XmlStartElementEvent) {
      if (event.name == 'si') current = StringBuffer();
      inText = event.name == 't' && !event.isSelfClosing;
    } else if (event is XmlEndElementEvent) {
      if (event.name == 'si' && current != null) {
        strings.add(current.toString());
        current = null;
      }
      if (event.name == 't') inText = false;
    } else if (event is XmlTextEvent && inText) {
      current?.write(event.value);
    } else if (event is XmlCDATAEvent && inText) {
      current?.write(event.value);
    }
  }
  return strings;
}

int _columnIndex(String reference) {
  var index = 0;
  for (final code in reference.codeUnits) {
    if (code < 65 || code > 90) break;
    index = index * 26 + code - 64;
  }
  return index - 1;
}

/// Cell values of each row, as strings. Shared and inline strings are
/// resolved, numbers are kept as written.
Iterable<List<String>> _rows(String xml, List<String> shared) sync* {
  var row = <String>[];
  var column = 0;
  String? type;
  final value = StringBuffer();
  var inValue = false;
  for (final event in parseEvents(xml)) {
    if (event is XmlStartElementEvent) {
      switch (event.name) {
        case 'row':
          row = [];
        case 'c':
          column = _columnIndex(_attribute(event, 'r') ?? '');
          if (column < 0) column = row.length;
          type = _attribute(event, 't');
          value.clear();
        case 'v' || 't':
          inValue = !event.isSelfClosing;
      }
    } else if (event is XmlTextEvent && inValue) {
      value.write(event.value);
    } else if (event is XmlEndElementEvent) {
      switch (event.name) {
        case 'v' || 't':
          inValue = false;
        case 'c':
          while (row.length <= column) {
            row.add('');
          }
          final raw = value.toString();
          row[column] = type == 's'
              ? shared.elementAtOrNull(int.tryParse(raw) ?? -1) ?? ''
              : raw;
        case 'row':
          yield row;
      }
    }
  }
}

/// Reads a sheet whose header names a title, an artist, a listening time
/// and a date. Returns false when the sheet is not a listening history.
bool _readDeezerSheet(
  Iterable<List<String>> rows,
  ListeningHistoryImport result,
) {
  int? title;
  int? artist;
  int? album;
  int? isrc;
  int? seconds;
  int? date;
  var isHeader = true;
  for (final row in rows) {
    if (isHeader) {
      isHeader = false;
      for (var i = 0; i < row.length; i++) {
        final name = _withoutAccents(row[i].toLowerCase());
        if (name.contains('album')) {
          album ??= i;
        } else if (name.contains('title') || name.contains('titre')) {
          title ??= i;
        } else if (name.contains('isrc')) {
          isrc ??= i;
        } else if (name.contains('artist')) {
          artist ??= i;
        } else if (name.contains('listening time') ||
            name.contains('duree') ||
            name.contains('duration')) {
          seconds ??= i;
        } else if (name.contains('date')) {
          date ??= i;
        }
      }
      if (title == null || artist == null || seconds == null || date == null) {
        return false;
      }
      continue;
    }

    String cell(int index) => row.elementAtOrNull(index)?.trim() ?? '';
    final startedAt = _sheetDate(cell(date!));
    final listened = num.tryParse(cell(seconds!));
    if (startedAt == null || listened == null) {
      result.skipped++;
      continue;
    }
    result._addTimed(
      ListeningHistorySource.deezer,
      title: cell(title!),
      artist: cell(artist!),
      album: album == null ? null : cell(album),
      trackId: isrc == null ? null : cell(isrc),
      endedAt: startedAt.add(Duration(seconds: listened.toInt())),
      seconds: listened.toInt(),
    );
  }
  return !isHeader;
}

/// Rows of a CSV file, with quoted fields (`"a, b"`, `""` for a quote).
Iterable<List<String>> parseCsvRows(String text) sync* {
  var row = <String>[];
  final field = StringBuffer();
  var quoted = false;
  for (var i = 0; i < text.length; i++) {
    final char = text[i];
    if (quoted) {
      if (char != '"') {
        field.write(char);
      } else if (i + 1 < text.length && text[i + 1] == '"') {
        field.write('"');
        i++;
      } else {
        quoted = false;
      }
    } else if (char == '"') {
      quoted = true;
    } else if (char == ',') {
      row.add(field.toString());
      field.clear();
    } else if (char == '\n') {
      row.add(field.toString());
      field.clear();
      yield row;
      row = [];
    } else if (char != '\r') {
      field.write(char);
    }
  }
  if (field.isNotEmpty || row.isNotEmpty) {
    row.add(field.toString());
    yield row;
  }
}

/// A date written as text (`2024-01-31 18:04:12`, local time) or as an
/// Excel serial number.
DateTime? _sheetDate(String value) {
  final parsed = DateTime.tryParse(value);
  if (parsed != null) return parsed;
  final serial = double.tryParse(value);
  if (serial == null) return null;
  // Counted in UTC so daylight saving changes don't shift the time.
  final date = DateTime.utc(
    1899,
    12,
    30,
  ).add(Duration(milliseconds: (serial * Duration.millisecondsPerDay).round()));
  return DateTime(
    date.year,
    date.month,
    date.day,
    date.hour,
    date.minute,
    date.second,
  );
}

/// The plays of [year] as Time Machine months (`2026-03` to
/// `{totalSeconds, songs}`), each month keeping its [songLimit] most played
/// songs like Time Machine does. Songs without a YouTube id are keyed by
/// their [ImportedPlay.songKey].
Map<String, dynamic> importedListeningMonths(
  Iterable<ImportedPlay> plays,
  int year, {
  int songLimit = wrappedMonthlyHistorySongsLimit,
}) {
  final months = <String, Map<String, dynamic>>{};
  for (final play in plays) {
    if (play.playedAt.year != year) continue;
    final month = months.putIfAbsent(
      listeningStatsMonthKey(play.playedAt),
      () => {'totalSeconds': 0, 'songs': <String, dynamic>{}},
    );
    month['totalSeconds'] = (month['totalSeconds'] as int) + play.seconds;

    final songs = month['songs'] as Map<String, dynamic>;
    final song = songs.putIfAbsent(
      play.songKey,
      () => <String, dynamic>{
        if (play.youtubeId case final id?) ...{
          'ytid': id,
          'image': 'https://i.ytimg.com/vi/$id/hqdefault.jpg',
        },
        'title': play.title,
        'artist': play.artist,
        'seconds': 0,
        'playCount': 0,
        'lastPlayed': play.playedAt.toIso8601String(),
      },
    ) as Map<String, dynamic>;
    song['seconds'] = (song['seconds'] as int) + play.seconds;
    song['playCount'] = (song['playCount'] as int) + 1;
    song['listeningCount'] = song['playCount'];
    if (play.playedAt.isAfter(DateTime.parse(song['lastPlayed'] as String))) {
      song['lastPlayed'] = play.playedAt.toIso8601String();
    }
  }

  for (final month in months.values) {
    final songs = month['songs'] as Map<String, dynamic>;
    final kept = songs.entries.toList()
      ..sort((a, b) {
        final aSong = a.value as Map<String, dynamic>;
        final bSong = b.value as Map<String, dynamic>;
        final byPlays = (bSong['playCount'] as int).compareTo(
          aSong['playCount'] as int,
        );
        return byPlays != 0
            ? byPlays
            : (bSong['seconds'] as int).compareTo(aSong['seconds'] as int);
      });
    month['songs'] = Map<String, dynamic>.fromEntries(kept.take(songLimit));
  }
  return months;
}
