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

import 'package:cached_network_image/cached_network_image.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/constants/app_constants.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/main.dart';
import 'package:musify/screens/wrapped_page.dart';
import 'package:musify/services/common_services.dart';
import 'package:musify/services/listening_stats_service.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/theme/interface_style.dart';
import 'package:musify/theme/music_universe_tokens.dart';
import 'package:musify/utilities/app_utils.dart';
import 'package:musify/utilities/async_loader.dart';
import 'package:musify/utilities/listening_stats_utils.dart';
import 'package:musify/widgets/announcement_box.dart';
import 'package:musify/widgets/listening_recap_card.dart';
import 'package:musify/widgets/mini_player_bottom_space.dart';
import 'package:musify/widgets/music_universe/mu_section_header.dart';
import 'package:musify/widgets/music_universe/mu_surface_card.dart';
import 'package:musify/widgets/playlist_cube.dart';
import 'package:musify/widgets/recommended_songs_section.dart';
import 'package:musify/widgets/section_header.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  _HomePageState createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  late final Future<List> _suggestedPlaylistsFuture;
  late Future<List> _recommendedSongsFuture;

  @override
  void initState() {
    super.initState();
    _suggestedPlaylistsFuture = getPlaylists(
      playlistsNum: recommendedCubesNumber,
    );
    _recommendedSongsFuture = getRecommendedSongs();
    externalRecommendations.addListener(_refreshRecommendedSongs);
  }

  @override
  void dispose() {
    externalRecommendations.removeListener(_refreshRecommendedSongs);
    super.dispose();
  }

  void _refreshRecommendedSongs() {
    if (!mounted) return;
    setState(() {
      _recommendedSongsFuture = getRecommendedSongs();
    });
  }

  @override
  Widget build(BuildContext context) {
    final playlistHeight = MediaQuery.sizeOf(context).height * 0.25 / 1.1;
    final isMusicUniverse = interfaceStyleNotifier.value.isThemed;
    final muTokens = isMusicUniverse ? MusicUniverseTokens.of(context) : null;

    return Scaffold(
      appBar: isMusicUniverse
          ? AppBar(
              title: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _MusicUniverseWaveLogo(
                    start: muTokens!.accentGradientStart,
                    end: muTokens.accentGradientEnd,
                  ),
                  const SizedBox(width: 10),
                  const Text('Musify.'),
                ],
              ),
            )
          : AppBar(title: const Text('Musify.')),
      body: SingleChildScrollView(
        padding: commonSingleChildScrollViewPadding,
        child: Column(
          children: [
            ValueListenableBuilder<String?>(
              valueListenable: announcementURL,
              builder: (_, _url, __) {
                if (_url == null) return const SizedBox.shrink();
                final isSponsorshipAnnouncement = isSponsorshipAnnouncementUrl(
                  _url,
                );
                final _message = isSponsorshipAnnouncement
                    ? context.l10n!.sponsorProject
                    : context.l10n!.newAnnouncement;
                final _icon = isSponsorshipAnnouncement
                    ? FluentIcons.heart_24_filled
                    : FluentIcons.megaphone_24_filled;

                return AnnouncementBox(
                  message: _message,
                  url: _url,
                  icon: _icon,
                  onDismiss: () async {
                    announcementURL.value = null;
                  },
                );
              },
            ),
            _buildMusicUniverseHero(context),
            _buildSuggestedPlaylists(playlistHeight),
            _buildSuggestedPlaylists(playlistHeight, showOnlyLiked: true),
            _buildCurrentMonthRecapSection(),
            _buildRecommendedSongsSection(),
            const MiniPlayerBottomSpace(),
          ],
        ),
      ),
    );
  }

  Widget _buildSuggestedPlaylists(
    double playlistHeight, {
    bool showOnlyLiked = false,
  }) {
    if (showOnlyLiked) {
      return ValueListenableBuilder<List<Map>>(
        valueListenable: userLikedPlaylists,
        builder: (_, likedPlaylists, __) => _buildSuggestedPlaylistsSection(
          playlistHeight,
          likedPlaylists
              .where((playlist) => !isArtistPlaylist(playlist))
              .take(recommendedCubesNumber)
              .toList(),
          showOnlyLiked: true,
        ),
      );
    }

    return AsyncLoader<List<dynamic>>(
      future: _suggestedPlaylistsFuture,
      builder: (context, playlists) =>
          _buildSuggestedPlaylistsSection(playlistHeight, playlists),
    );
  }

  Widget _buildSuggestedPlaylistsSection(
    double playlistHeight,
    List<dynamic> playlists, {
    bool showOnlyLiked = false,
  }) {
    if (playlists.isEmpty) return const SizedBox.shrink();

    final sectionTitle = showOnlyLiked
        ? context.l10n!.backToFavorites
        : context.l10n!.suggestedPlaylists;
    final itemsNumber = playlists.length.clamp(0, recommendedCubesNumber);
    final isLargeScreen = MediaQuery.of(context).size.width > 480;
    final isMusicUniverse = interfaceStyleNotifier.value.isThemed;

    return Column(
      children: [
        if (isMusicUniverse)
          MuSectionHeader(title: sectionTitle)
        else
          SectionHeader(
            title: sectionTitle,
            icon: showOnlyLiked
                ? FluentIcons.heart_24_filled
                : FluentIcons.list_24_filled,
          ),
        ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: isMusicUniverse ? 192 : playlistHeight,
          ),
          child: isMusicUniverse
              ? _buildMusicUniversePlaylistStrip(playlists, itemsNumber)
              : (isLargeScreen
                    ? _buildHorizontalList(
                        playlists,
                        itemsNumber,
                        playlistHeight,
                      )
                    : _buildCarouselView(
                        playlists,
                        itemsNumber,
                        playlistHeight,
                      )),
        ),
      ],
    );
  }

  Widget _buildMusicUniversePlaylistStrip(
    List<dynamic> playlists,
    int itemCount,
  ) {
    final tokens = MusicUniverseTokens.of(context);
    return ListView.builder(
      scrollDirection: Axis.horizontal,
      itemCount: itemCount,
      itemBuilder: (context, index) {
        final playlist = playlists[index];
        final ytid = playlist['ytid']?.toString() ?? '';
        final title = playlist['title']?.toString() ?? '';
        final imageUrl =
            (playlist['highResImage'] ?? playlist['image'])?.toString() ?? '';
        return Padding(
          padding: const EdgeInsets.only(right: 12),
          child: SizedBox(
            width: 134,
            child: InkWell(
              borderRadius: BorderRadius.circular(18),
              onTap: ytid.isEmpty
                  ? null
                  : () => context.push('/home/playlist/$ytid'),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(18),
                    child: SizedBox(
                      width: 134,
                      height: 134,
                      child: imageUrl.isNotEmpty
                          ? CachedNetworkImage(
                              imageUrl: imageUrl,
                              fit: BoxFit.cover,
                              errorWidget: (_, __, ___) =>
                                  PlaylistCube(playlist, size: 134),
                            )
                          : PlaylistCube(playlist, size: 134),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: tokens.textPrimary,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      height: 1.2,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildHorizontalList(
    List<dynamic> playlists,
    int itemCount,
    double height,
  ) {
    return ListView.builder(
      scrollDirection: Axis.horizontal,
      itemCount: itemCount,
      itemBuilder: (context, index) {
        final playlist = playlists[index];
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: GestureDetector(
            onTap: () => context.push('/home/playlist/${playlist['ytid']}'),
            child: PlaylistCube(playlist, size: height),
          ),
        );
      },
    );
  }

  Widget _buildCarouselView(
    List<dynamic> playlists,
    int itemCount,
    double height,
  ) {
    return CarouselView.weighted(
      flexWeights: const <int>[3, 2, 1],
      itemSnapping: true,
      onTap: (index) =>
          context.push('/home/playlist/${playlists[index]['ytid']}'),
      children: List.generate(itemCount, (index) {
        return PlaylistCube(playlists[index], size: height * 2);
      }),
    );
  }

  Widget _buildRecommendedSongsSection() {
    return AsyncLoader<List<dynamic>>(
      future: _recommendedSongsFuture,
      builder: (context, data) {
        if (data.isEmpty) return const SizedBox.shrink();
        return _buildRecommendedForYouSection(context, data);
      },
    );
  }

  Widget _buildCurrentMonthRecapSection() {
    return ValueListenableBuilder<bool>(
      valueListenable: wrappedEnabled,
      builder: (_, isEnabled, __) {
        if (!isEnabled) return const SizedBox.shrink();

        final currentMonthKey = listeningStatsMonthKey(DateTime.now());
        final monthStats = listeningStatsService.monthStats(currentMonthKey);
        final songs = listeningStatsService.monthTopSongs(currentMonthKey);
        final displayMinutes = monthDisplayMinutes(monthStats);
        if (displayMinutes <= 0 && songs.isEmpty) {
          return const SizedBox.shrink();
        }

        final previewSongs = songs.take(wrappedShareSongsLimit).toList();
        final periodLabel = formatMonthPeriodLabel(
          Localizations.localeOf(context),
          currentMonthKey,
        );
        final isMusicUniverse = interfaceStyleNotifier.value.isThemed;
        final isGoldenHour =
            interfaceStyleNotifier.value == InterfaceStyle.goldenHour;
        final colorScheme = Theme.of(context).colorScheme;

        final recapContent = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (isMusicUniverse)
              MuSectionHeader(
                title: context.l10n!.timeMachine,
                padding: const EdgeInsets.fromLTRB(4, 4, 4, 10),
              )
            else
              SectionHeader(
                title: context.l10n!.timeMachine,
                icon: FluentIcons.data_trending_24_filled,
              ),
            ListeningRecapCard(
              periodLabel: periodLabel,
              minutes: displayMinutes,
              songs: previewSongs,
              onSongTap: (index) => _playRecapSongs(previewSongs, index),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 10, 8, 0),
              child: Row(
                children: [
                  Expanded(
                    child: FilledButton.tonalIcon(
                      onPressed: () => context.push('/home/timeMachine'),
                      icon: const Icon(FluentIcons.arrow_right_24_regular),
                      label: Text(
                        context.l10n!.listeningStats,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const WrappedButton(),
          ],
        );

        if (isGoldenHour) {
          final tokens = MusicUniverseTokens.of(context);
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: MuSurfaceCard(
              padding: EdgeInsets.zero,
              onTap: () => context.push('/home/timeMachine'),
              child: Row(
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.horizontal(
                      left: Radius.circular(tokens.cardRadius),
                    ),
                    child: Image.asset(
                      'assets/images/gh_time_machine.png',
                      width: 118,
                      height: 126,
                      fit: BoxFit.cover,
                    ),
                  ),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            context.l10n!.timeMachine.toUpperCase(),
                            style: TextStyle(
                              color: tokens.primaryAccent,
                              fontSize: 10,
                              fontWeight: FontWeight.w700,
                              letterSpacing: 1.2,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            context.l10n!.listeningStats,
                            style: TextStyle(
                              fontFamily: 'PlayfairDisplay',
                              color: tokens.textPrimary,
                              fontSize: 18,
                              fontWeight: FontWeight.w800,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          const SizedBox(height: 6),
                          Text(
                            '$displayMinutes min · $periodLabel',
                            style: TextStyle(
                              color: tokens.textSecondary,
                              fontSize: 12,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.only(right: 14),
                    child: Container(
                      width: 36,
                      height: 36,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(color: tokens.cardBorder),
                      ),
                      child: Icon(
                        FluentIcons.arrow_right_24_regular,
                        color: tokens.textPrimary,
                        size: 18,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        }

        if (isMusicUniverse) {
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: MuSurfaceCard(
              useHeroGradient: true,
              padding: const EdgeInsets.all(14),
              child: recapContent,
            ),
          );
        }

        return Container(
          margin: const EdgeInsets.symmetric(vertical: 12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            gradient: LinearGradient(
              colors: [
                colorScheme.primaryContainer.withAlpha(80),
                colorScheme.secondaryContainer.withAlpha(60),
              ],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: recapContent,
          ),
        );
      },
    );
  }

  Future<void> _playRecapSongs(
    List<Map<String, dynamic>> songs,
    int index,
  ) async {
    if (songs.isEmpty) return;
    await audioHandler.playPlaylistSong(
      playlist: {'title': context.l10n!.timeMachine, 'list': songs},
      songIndex: index,
    );
  }

  Widget _buildRecommendedForYouSection(
    BuildContext context,
    List<dynamic> data,
  ) {
    return RecommendedSongsSection(
      title: context.l10n!.recommendedForYou,
      songs: data,
      listKeyPrefix: 'home_recommended',
    );
  }

  String _greetingLabel(BuildContext context) {
    final hour = DateTime.now().hour;
    if (hour < 12) return 'Good Morning';
    if (hour < 17) return 'Good Afternoon';
    return 'Good Evening';
  }

  Widget _buildMusicUniverseHero(BuildContext context) {
    if (!interfaceStyleNotifier.value.isThemed) {
      return const SizedBox.shrink();
    }
    final tokens = MusicUniverseTokens.of(context);
    final isGoldenHour =
        interfaceStyleNotifier.value == InterfaceStyle.goldenHour;
    final isLight =
        !isGoldenHour && Theme.of(context).brightness == Brightness.light;
    final heroAsset = isGoldenHour
        ? 'assets/images/gh_hero.png'
        : (isLight
              ? 'assets/images/mu_hero_light.png'
              : 'assets/images/mu_hero_dark.png');

    return Column(
      children: [
        AsyncLoader<List<dynamic>>(
          future: _suggestedPlaylistsFuture,
          builder: (context, playlists) {
            final featured = playlists.isNotEmpty ? playlists.first : null;
            final title = featured?['title']?.toString() ?? '';
            final ytid = featured?['ytid']?.toString() ?? '';

            final radius = BorderRadius.circular(24);
            return Padding(
              padding: const EdgeInsets.only(top: 6, bottom: 14),
              child: Material(
                color: Colors.transparent,
                borderRadius: radius,
                child: InkWell(
                  onTap: ytid.isEmpty
                      ? null
                      : () => context.push('/home/playlist/$ytid'),
                  borderRadius: radius,
                  child: ClipRRect(
                    borderRadius: radius,
                    child: SizedBox(
                      height: 186,
                      width: double.infinity,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          Image.asset(
                            heroAsset,
                            fit: BoxFit.cover,
                            alignment: Alignment.centerRight,
                          ),
                          DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.centerLeft,
                                end: Alignment.centerRight,
                                stops: const [0.0, 0.58, 1.0],
                                colors: isLight
                                    ? [
                                        const Color(0xFFFAF3FA)
                                            .withValues(alpha: 0.92),
                                        const Color(0xFFFAF3FA)
                                            .withValues(alpha: 0.55),
                                        Colors.transparent,
                                      ]
                                    : [
                                        const Color(0xFF100C24)
                                            .withValues(alpha: 0.90),
                                        const Color(0xFF140E2E)
                                            .withValues(alpha: 0.50),
                                        Colors.transparent,
                                      ],
                              ),
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.all(18),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                Expanded(
                                  child: Column(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        _greetingLabel(context),
                                        style: TextStyle(
                                          fontFamily: isGoldenHour
                                              ? 'PlayfairDisplay'
                                              : null,
                                          color: tokens.textPrimary,
                                          fontSize: isGoldenHour ? 26 : 22,
                                          fontWeight: FontWeight.w800,
                                          letterSpacing: -0.5,
                                        ),
                                      ),
                                      const SizedBox(height: 6),
                                      if (title.isNotEmpty)
                                        Text(
                                          title,
                                          style: TextStyle(
                                            color: tokens.textSecondary,
                                            fontSize: 13,
                                            fontWeight: FontWeight.w600,
                                          ),
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                    ],
                                  ),
                                ),
                                if (ytid.isNotEmpty) ...[
                                  const SizedBox(width: 12),
                                  Container(
                                    width: 48,
                                    height: 48,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      gradient: LinearGradient(
                                        begin: Alignment.topLeft,
                                        end: Alignment.bottomRight,
                                        colors: [
                                          tokens.accentGradientStart,
                                          tokens.accentGradientEnd,
                                        ],
                                      ),
                                      boxShadow: [
                                        BoxShadow(
                                          color: tokens.primaryAccent
                                              .withValues(alpha: 0.45),
                                          blurRadius: 14,
                                          offset: const Offset(0, 4),
                                        ),
                                      ],
                                    ),
                                    child: const Icon(
                                      FluentIcons.play_24_filled,
                                      color: Colors.white,
                                      size: 22,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
        if (!offlineMode.value)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Row(
              children: [
                _QuickPillTile(
                  label: context.l10n!.recentlyPlayed,
                  icon: FluentIcons.history_24_filled,
                  accent: tokens.primaryAccent,
                  onTap: () => context.go('/library/userSongs/recents'),
                ),
                const SizedBox(width: 10),
                _QuickPillTile(
                  label: context.l10n!.likedSongs,
                  icon: FluentIcons.heart_24_filled,
                  accent: tokens.secondaryAccent,
                  onTap: () => context.go('/library/userSongs/liked'),
                ),
                const SizedBox(width: 10),
                _QuickPillTile(
                  label: context.l10n!.offlineSongs,
                  icon: FluentIcons.cloud_off_24_filled,
                  accent: tokens.primaryAccent,
                  onTap: () => context.go('/library/userSongs/offline'),
                ),
                const SizedBox(width: 10),
                _QuickPillTile(
                  label: context.l10n!.radioStations,
                  icon: FluentIcons.sound_source_24_filled,
                  accent: tokens.secondaryAccent,
                  onTap: () => context.go('/library/radioStations'),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

class _MusicUniverseWaveLogo extends StatelessWidget {
  const _MusicUniverseWaveLogo({required this.start, required this.end});

  final Color start;
  final Color end;

  @override
  Widget build(BuildContext context) {
    const heights = [10.0, 20.0, 14.0, 22.0, 12.0];
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < heights.length; i++) ...[
          Container(
            width: 3.5,
            height: heights[i],
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(2),
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [start, end],
              ),
            ),
          ),
          if (i < heights.length - 1) const SizedBox(width: 2.5),
        ],
      ],
    );
  }
}

class _QuickPillTile extends StatelessWidget {
  const _QuickPillTile({
    required this.label,
    required this.icon,
    required this.accent,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final Color accent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = MusicUniverseTokens.of(context);
    final radius = BorderRadius.circular(16);
    return Expanded(
      child: Material(
        color: Colors.transparent,
        borderRadius: radius,
        child: InkWell(
          onTap: onTap,
          borderRadius: radius,
          child: Ink(
            padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 6),
            decoration: BoxDecoration(
              color: tokens.cardSurface,
              borderRadius: radius,
              border: Border.all(color: tokens.cardBorder),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, color: accent, size: 22),
                const SizedBox(height: 6),
                Text(
                  label,
                  style: TextStyle(
                    color: tokens.textPrimary,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
