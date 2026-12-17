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

import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:go_router/go_router.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/constants/app_constants.dart';
import 'package:musify/database/radio_stations.db.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/main.dart';
import 'package:musify/models/radio_model.dart';
import 'package:musify/services/artist_service.dart';
import 'package:musify/services/common_services.dart';
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/services/router_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/theme/interface_style.dart';
import 'package:musify/theme/music_universe_tokens.dart';
import 'package:musify/utilities/app_utils.dart';
import 'package:musify/utilities/flutter_toast.dart';
import 'package:musify/widgets/artist_bar.dart';
import 'package:musify/widgets/confirmation_dialog.dart';
import 'package:musify/widgets/custom_bar.dart';
import 'package:musify/widgets/custom_search_bar.dart';
import 'package:musify/widgets/mini_player_bottom_space.dart';
import 'package:musify/widgets/playlist_bar.dart';
import 'package:musify/widgets/radio_station_card.dart';
import 'package:musify/widgets/section_title.dart';
import 'package:musify/widgets/song_bar.dart';

// Global notifier so the search history stays reactive across the app.
final ValueNotifier<List> searchHistoryNotifier = ValueNotifier<List>(
  Hive.box('user').get('searchHistory', defaultValue: []),
);

void reloadSearchHistoryFromStorage() {
  searchHistoryNotifier.value = Hive.box('user')
      .get('searchHistory', defaultValue: []);
}

const _suggestionsDebounce = Duration(milliseconds: 300);
const _maxHistoryItems = 30;
const _maxItemsPerSection = 15;
const _maxArtists = 3;

/// Immutable snapshot of everything the page can show for one query.
class _SearchResults {
  const _SearchResults({
    this.songs = const [],
    this.artists = const [],
    this.albums = const [],
    this.playlists = const [],
    this.radios = const [],
  });

  final List<dynamic> songs;
  final List<Map<String, dynamic>> artists;
  final List<dynamic> albums;
  final List<dynamic> playlists;
  final List<RadioStation> radios;

  bool get isEmpty =>
      songs.isEmpty &&
      artists.isEmpty &&
      albums.isEmpty &&
      playlists.isEmpty &&
      radios.isEmpty;

  _SearchResults copyWith({
    List<dynamic>? songs,
    List<Map<String, dynamic>>? artists,
    List<dynamic>? albums,
    List<dynamic>? playlists,
    List<RadioStation>? radios,
  }) {
    return _SearchResults(
      songs: songs ?? this.songs,
      artists: artists ?? this.artists,
      albums: albums ?? this.albums,
      playlists: playlists ?? this.playlists,
      radios: radios ?? this.radios,
    );
  }
}

class SearchPage extends StatefulWidget {
  const SearchPage({super.key});

  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  final TextEditingController _searchBar = TextEditingController();
  final FocusNode _inputNode = FocusNode();
  final ValueNotifier<bool> _loading = ValueNotifier(false);

  _SearchResults _results = const _SearchResults();
  List<String> _suggestions = [];

  /// The query the current results belong to. Empty means "no search active".
  String _activeQuery = '';

  /// Filter index for Music Universe Explore chips (0 = All, 1 = Songs, 2 = Playlists, 3 = Albums, 4 = Artists).
  int _selectedFilterIndex = 0;

  Timer? _debounce;
  int _searchRequestId = 0;
  int _suggestionRequestId = 0;

  @override
  void dispose() {
    _debounce?.cancel();
    _searchBar.dispose();
    _inputNode.dispose();
    _loading.dispose();
    super.dispose();
  }

  void _onChanged(String value) {
    _debounce?.cancel();
    final requestId = ++_suggestionRequestId;

    // An emptied field goes back to the history and drops old results.
    if (value.trim().isEmpty) {
      unawaited(_search(''));
      return;
    }

    _debounce = Timer(_suggestionsDebounce, () async {
      try {
        final suggestions = await getSearchSuggestions(value);
        if (!mounted || requestId != _suggestionRequestId) return;
        setState(() => _suggestions = List<String>.from(suggestions));
      } catch (e, stackTrace) {
        logger.log(
          'Error while fetching search suggestions',
          error: e,
          stackTrace: stackTrace,
        );
      }
    });
  }

  Future<void> _submit([String? query]) async {
    if (query != null) {
      _searchBar.value = TextEditingValue(
        text: query,
        selection: TextSelection.collapsed(offset: query.length),
      );
    }
    _inputNode.unfocus();
    await _search(_searchBar.text);
  }

  Future<void> _search(String rawQuery) async {
    final query = rawQuery.trim();
    final requestId = ++_searchRequestId;

    // Anything still pending for suggestions is now irrelevant.
    _debounce?.cancel();
    _suggestionRequestId++;

    if (query.isEmpty) {
      _loading.value = false;
      setState(() {
        _activeQuery = '';
        _suggestions = [];
        _results = const _SearchResults();
      });
      return;
    }

    bool isStale() => !mounted || requestId != _searchRequestId;

    void update(_SearchResults Function(_SearchResults current) change) {
      if (isStale()) return;
      setState(() => _results = change(_results));
    }

    _loading.value = true;
    setState(() {
      _activeQuery = query;
      _suggestions = [];
      // Radio stations are local, so they show up immediately.
      _results = _SearchResults(radios: _searchRadioStations(query));
    });
    _saveToHistory(query);

    // Started once so the songs fallback can reuse it without a second request.
    final artistsFuture = _guard<List<Map<String, dynamic>>>(
      'artists',
      () async =>
          (await searchArtists(query))
              .whereType<Map>()
              .map(Map<String, dynamic>.from)
              .toList(),
      const [],
    );

    final songsFuture = _guard<List<dynamic>>('songs', () async {
      final songs = await fetchSongsList(query);
      if (songs.isNotEmpty) return songs;

      final artists = await artistsFuture;
      if (artists.isEmpty) return const [];
      return _fetchSongsForArtist(query, artists.first);
    }, const []);

    final albumsFuture = _guard<List<dynamic>>(
      'albums',
      () => getPlaylists(query: query, type: 'album'),
      const [],
    );

    final playlistsFuture = _guard<List<dynamic>>(
      'playlists',
      () => getPlaylists(query: query, type: 'playlist'),
      const [],
    );

    // Each section appears as soon as its own request finishes.
    await Future.wait([
      artistsFuture.then((v) => update((r) => r.copyWith(artists: v))),
      songsFuture.then((v) => update((r) => r.copyWith(songs: v))),
      albumsFuture.then((v) => update((r) => r.copyWith(albums: v))),
      playlistsFuture.then((v) => update((r) => r.copyWith(playlists: v))),
    ]);

    if (!isStale()) _loading.value = false;
  }

  /// Runs [task], logging and returning [fallback] on failure so one broken
  /// source never blocks the others.
  Future<T> _guard<T>(
    String label,
    Future<T> Function() task,
    T fallback,
  ) async {
    try {
      return await task();
    } catch (e, stackTrace) {
      logger.log(
        'Error while searching online $label',
        error: e,
        stackTrace: stackTrace,
      );
      return fallback;
    }
  }

  /// When a query only matches an artist, look up songs by the artist's name.
  Future<List<dynamic>> _fetchSongsForArtist(
    String query,
    Map<String, dynamic> artist,
  ) async {
    final name = artist['title']?.toString().trim();
    if (name == null || name.isEmpty) return const [];

    final fallbackQueries = <String>{
      if (name.toLowerCase() != query.toLowerCase()) name,
      '$name songs',
      '$name music',
    };

    for (final fallbackQuery in fallbackQueries) {
      final songs = await fetchSongsList(fallbackQuery);
      if (songs.isNotEmpty) return songs;
    }
    return const [];
  }

  List<RadioStation> _searchRadioStations(String query) {
    final needle = query.toLowerCase();
    return radioStationsDB
        .where(
          (station) =>
              station.name.toLowerCase().contains(needle) ||
              (station.genre?.toLowerCase().contains(needle) ?? false),
        )
        .toList();
  }

  void _saveToHistory(String query) {
    // Re-searching an old query moves it back to the top.
    final updated = List.from(searchHistoryNotifier.value)
      ..remove(query)
      ..insert(0, query);
    if (updated.length > _maxHistoryItems) {
      updated.removeRange(_maxHistoryItems, updated.length);
    }
    _writeHistory(updated);
  }

  Future<void> _removeFromHistory(String query) async {
    final confirm = await _showConfirmationDialog() ?? false;
    if (!confirm) return;
    _writeHistory(List.from(searchHistoryNotifier.value)..remove(query));
  }

  void _writeHistory(List updated) {
    searchHistoryNotifier.value = updated;
    unawaited(addOrUpdateData<List>('user', 'searchHistory', updated));
  }

  @override
  Widget build(BuildContext context) {
    final primaryColor = Theme.of(context).colorScheme.primary;
    final showQueries = _suggestions.isNotEmpty || _activeQuery.isEmpty;
    final isMusicUniverse = interfaceStyleNotifier.value.isThemed;
    final isGoldenHour =
        interfaceStyleNotifier.value == InterfaceStyle.goldenHour;
    final tokens = isMusicUniverse ? MusicUniverseTokens.of(context) : null;

    return Scaffold(
      appBar: isGoldenHour ? null : AppBar(title: Text(context.l10n!.search)),
      body: SingleChildScrollView(
        padding: isGoldenHour
            ? EdgeInsets.zero
            : commonSingleChildScrollViewPadding,
        child: Column(
          children: [
            if (isGoldenHour)
              SizedBox(
                height: 202,
                width: double.infinity,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Image.asset(
                      'assets/images/gh_search_hero.png',
                      fit: BoxFit.cover,
                      alignment: Alignment.topCenter,
                    ),
                    DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          stops: const [0.0, 0.52, 1.0],
                          colors: [
                            tokens!.background.withValues(alpha: 0.28),
                            tokens.background.withValues(alpha: 0.45),
                            tokens.background,
                          ],
                        ),
                      ),
                    ),
                    SafeArea(
                      bottom: false,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(20, 12, 20, 14),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            Row(
                              children: [
                                for (var i = 0; i < 5; i++) ...[
                                  Container(
                                    width: 3,
                                    height:
                                        const [9.0, 18.0, 12.0, 20.0, 10.0][i],
                                    decoration: BoxDecoration(
                                      borderRadius: BorderRadius.circular(2),
                                      gradient: LinearGradient(
                                        begin: Alignment.topCenter,
                                        end: Alignment.bottomCenter,
                                        colors: [
                                          tokens.accentGradientStart,
                                          tokens.accentGradientEnd,
                                        ],
                                      ),
                                    ),
                                  ),
                                  if (i < 4) const SizedBox(width: 2.5),
                                ],
                                const SizedBox(width: 8),
                                Text(
                                  'Musify.',
                                  style: TextStyle(
                                    fontFamily: 'PlayfairDisplay',
                                    color: tokens.textPrimary,
                                    fontSize: 20,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                              ],
                            ),
                            const Spacer(),
                            Text(
                              context.l10n!.search,
                              style: TextStyle(
                                fontFamily: 'PlayfairDisplay',
                                color: tokens.textPrimary,
                                fontSize: 34,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '${context.l10n!.songs}, ${context.l10n!.artists.toLowerCase()}, ${context.l10n!.playlists.toLowerCase()}',
                              style: TextStyle(
                                color: tokens.textSecondary,
                                fontSize: 12.5,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            Padding(
              padding: isGoldenHour
                  ? commonSingleChildScrollViewPadding
                  : EdgeInsets.zero,
              child: Column(
                children: [
                  CustomSearchBar(
                    loadingProgressNotifier: _loading,
                    controller: _searchBar,
                    focusNode: _inputNode,
                    labelText: '${context.l10n!.search}...',
                    onChanged: _onChanged,
                    onSubmitted: (_) => _submit(),
                  ),
                  if (isMusicUniverse && !showQueries)
                    _buildMusicUniverseFilterChips(context),
                  AnimatedSwitcher(
                    duration: const Duration(milliseconds: 200),
                    child: showQueries
                        ? _buildQueries()
                        : _buildResults(context, primaryColor),
                  ),
                  const MiniPlayerBottomSpace(),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMusicUniverseFilterChips(BuildContext context) {
    final tokens = MusicUniverseTokens.of(context);
    final l10n = context.l10n!;
    final chips = [
      (label: l10n.all, icon: FluentIcons.checkmark_24_regular),
      (label: l10n.songs, icon: FluentIcons.music_note_2_24_regular),
      (label: l10n.playlists, icon: FluentIcons.apps_list_24_regular),
      (label: l10n.albums, icon: FluentIcons.cd_16_regular),
      (label: l10n.artists, icon: FluentIcons.person_24_regular),
    ];
    return SizedBox(
      height: 46,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.only(bottom: 10),
        itemCount: chips.length,
        separatorBuilder: (_, __) => const SizedBox(width: 8),
        itemBuilder: (context, index) {
          final selected = _selectedFilterIndex == index;
          final chip = chips[index];
          return ChoiceChip(
            showCheckmark: false,
            avatar: Icon(
              chip.icon,
              size: 16,
              color: selected ? tokens.onAccent : tokens.textPrimary,
            ),
            label: Text(chip.label),
            selected: selected,
            onSelected: (_) => setState(() => _selectedFilterIndex = index),
            selectedColor: tokens.primaryAccent,
            backgroundColor: tokens.cardSurface,
            shape: const StadiumBorder(),
            side: BorderSide(
              color: selected ? tokens.primaryAccent : tokens.cardBorder,
            ),
            labelStyle: TextStyle(
              color: selected ? tokens.onAccent : tokens.textPrimary,
              fontWeight: FontWeight.w600,
              fontSize: 13,
            ),
          );
        },
      ),
    );
  }

  /// Suggestions while typing, otherwise the saved search history.
  Widget _buildQueries() {
    return ValueListenableBuilder<List>(
      key: const ValueKey('queries'),
      valueListenable: searchHistoryNotifier,
      builder: (context, history, _) {
        final items = _suggestions.isNotEmpty
            ? _suggestions
            : history.map((e) => e.toString()).toList();
        final isHistory = _suggestions.isEmpty;

        return Column(
          children: [
            for (var i = 0; i < items.length; i++)
              CustomBar(
                items[i],
                FluentIcons.search_24_regular,
                borderRadius: getItemBorderRadius(i, items.length),
                onTap: () => _submit(items[i]),
                onLongPress: isHistory
                    ? () => _removeFromHistory(items[i])
                    : null,
              ),
          ],
        );
      },
    );
  }

  Widget _buildResults(BuildContext context, Color primaryColor) {
    final l10n = context.l10n!;
    final results = _results;

    final isMusicUniverse = interfaceStyleNotifier.value.isThemed;
    final isGoldenHour =
        interfaceStyleNotifier.value == InterfaceStyle.goldenHour;
    final filter = isMusicUniverse ? _selectedFilterIndex : 0;

    return Column(
      key: const ValueKey('results'),
      children: [
        if ((filter == 0 || filter == 4) && isGoldenHour && results.artists.isNotEmpty)
          _buildGoldenHourArtistsCarousel(context, results.artists)
        else if (filter == 0 || filter == 4)
          ..._section<Map<String, dynamic>>(
          title: l10n.artists,
          icon: FluentIcons.person_24_filled,
          color: primaryColor,
          items: results.artists,
          limit: _maxArtists,
          itemBuilder: (artist, index, borderRadius) {
            final artistId =
                artist['ytid']?.toString() ?? artist['title']?.toString() ?? '';
            if (artistId.isEmpty) return const SizedBox.shrink();

            return ArtistBar(
              key: listItemKey('search_artist', index, artist),
              artist: artist,
              borderRadius: borderRadius,
              onTap: () => context.push(
                '${NavigationManager.searchPath}/artist/${Uri.encodeComponent(artistId)}',
                extra: artist,
              ),
            );
          },
        ),
        if (filter == 0 || filter == 1)
          ..._section<dynamic>(
          title: l10n.songs,
          icon: FluentIcons.music_note_1_24_filled,
          color: primaryColor,
          items: results.songs,
          itemBuilder: (song, index, borderRadius) => SongBar(
            song,
            true,
            key: listItemKey('search_song', index, song),
            showMusicDuration: true,
            borderRadius: borderRadius,
          ),
        ),
        if (filter == 0 || filter == 3)
          ..._section<dynamic>(
          title: l10n.albums,
          icon: FluentIcons.album_24_filled,
          color: primaryColor,
          items: results.albums,
          itemBuilder: (album, index, borderRadius) => PlaylistBar(
            key: listItemKey('search_album', index, album),
            album['title'],
            playlistId: album['ytid'],
            playlistArtwork: album['image'],
            cubeIcon: FluentIcons.cd_16_filled,
            isAlbum: true,
            borderRadius: borderRadius,
          ),
        ),
        if (filter == 0 || filter == 2)
          ..._section<dynamic>(
          title: l10n.playlists,
          icon: FluentIcons.text_bullet_list_24_filled,
          color: primaryColor,
          items: results.playlists,
          padLast: true,
          itemBuilder: (playlist, index, borderRadius) => PlaylistBar(
            key: listItemKey('search_playlist', index, playlist),
            playlist['title'],
            playlistId: playlist['ytid'],
            playlistArtwork: playlist['image'],
            cubeIcon: FluentIcons.apps_list_24_filled,
            borderRadius: borderRadius,
          ),
        ),
        if (filter == 0)
          ..._section<RadioStation>(
          title: l10n.radioStations,
          icon: FluentIcons.speaker_2_24_filled,
          color: primaryColor,
          items: results.radios,
          padLast: true,
          itemBuilder: (station, index, _) => RadioStationCard(
            key: listItemKey('search_radio_station', index, station),
            station: station,
            onPressed: () => _playRadio(station),
          ),
        ),
      ],
    );
  }

  /// A titled block of results; empty input produces no widgets at all.
  List<Widget> _section<T>({
    required String title,
    required IconData icon,
    required Color color,
    required List<T> items,
    required Widget Function(T item, int index, BorderRadius borderRadius)
    itemBuilder,
    int limit = _maxItemsPerSection,
    bool padLast = false,
  }) {
    if (items.isEmpty) return const [];

    final count = items.length > limit ? limit : items.length;

    return [
      SectionTitle(title, color, icon: icon),
      for (var i = 0; i < count; i++)
        Padding(
          padding: padLast && i == count - 1
              ? commonListViewBottomPadding
              : EdgeInsets.zero,
          child: itemBuilder(items[i], i, getItemBorderRadius(i, count)),
        ),
    ];
  }

  Future<void> _playRadio(RadioStation station) async {
    final success = await audioHandler.playRadioStream(
      id: station.id,
      name: station.name,
      streamUrl: station.streamUrl,
      image: station.image,
      genre: station.genre,
    );
    if (!success && mounted) {
      showToast(context, context.l10n!.failedPlayingRadio);
    }
  }

  Future<bool?> _showConfirmationDialog() {
    return showDialog<bool>(
      context: context,
      builder: (dialogContext) => ConfirmationDialog(
        confirmationMessage: dialogContext.l10n!.removeSearchQueryQuestion,
        submitMessage: dialogContext.l10n!.confirm,
        onCancel: () => Navigator.of(dialogContext).pop(false),
        onSubmit: () => Navigator.of(dialogContext).pop(true),
      ),
    );
  }

  Widget _buildGoldenHourArtistsCarousel(
    BuildContext context,
    List<Map<String, dynamic>> artists,
  ) {
    final tokens = MusicUniverseTokens.of(context);
    final count = artists.length.clamp(0, _maxArtists);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 10, 4, 10),
          child: Row(
            children: [
              Icon(
                FluentIcons.person_24_filled,
                color: tokens.primaryAccent,
                size: 18,
              ),
              const SizedBox(width: 8),
              Text(
                context.l10n!.artists,
                style: TextStyle(
                  color: tokens.textPrimary,
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
        SizedBox(
          height: 82,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: count,
            separatorBuilder: (_, __) => const SizedBox(width: 10),
            itemBuilder: (context, index) {
              final artist = artists[index];
              final artistId =
                  artist['ytid']?.toString() ??
                  artist['title']?.toString() ??
                  '';
              final title = normalizeArtistDisplayTitle(
                artist['title']?.toString() ?? context.l10n!.artist,
              );
              final image =
                  normalizeArtistThumbnailUrl(artist['image']?.toString()) ??
                  '';
              return InkWell(
                borderRadius: BorderRadius.circular(18),
                onTap: artistId.isEmpty
                    ? null
                    : () => context.push(
                        '${NavigationManager.searchPath}/artist/${Uri.encodeComponent(artistId)}',
                        extra: artist,
                      ),
                child: Ink(
                  width: 210,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(18),
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        tokens.cardSurface,
                        const Color(0xFF1A2221),
                      ],
                    ),
                    border: Border.all(color: tokens.cardBorder),
                  ),
                  child: Row(
                    children: [
                      CircleAvatar(
                        radius: 24,
                        backgroundColor: tokens.surfaceElevated,
                        backgroundImage: image.isNotEmpty
                            ? CachedNetworkImageProvider(image)
                            : null,
                        child: image.isEmpty
                            ? Icon(
                                FluentIcons.person_24_regular,
                                color: tokens.primaryAccent,
                              )
                              : null,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: tokens.textPrimary,
                                fontSize: 13.5,
                                fontWeight: FontWeight.w700,
                                height: 1.15,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              context.l10n!.artist,
                              style: TextStyle(
                                color: tokens.textSecondary,
                                fontSize: 11,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 6),
                      Container(
                        width: 30,
                        height: 30,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: tokens.primaryAccent.withValues(alpha: 0.7),
                          ),
                        ),
                        child: Icon(
                          FluentIcons.play_16_filled,
                          color: tokens.primaryAccent,
                          size: 14,
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
        const SizedBox(height: 8),
      ],
    );
  }
}
