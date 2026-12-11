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
import 'package:intl/intl.dart' hide TextDirection;
import 'package:material_ui/material_ui.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/services/listening_stats_service.dart';
import 'package:musify/services/router_service.dart';
import 'package:musify/utilities/recap_share.dart';
import 'package:musify/utilities/wrapped_utils.dart';
import 'package:musify/widgets/no_artwork_cube.dart';

/// Opens the yearly Wrapped when the annual recap is available.
class WrappedButton extends StatelessWidget {
  const WrappedButton({super.key});

  @override
  Widget build(BuildContext context) {
    if (!listeningStatsService.isAnnualRecapAvailable) {
      return const SizedBox.shrink();
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 10, 8, 0),
      child: SizedBox(
        width: double.infinity,
        child: FilledButton.icon(
          onPressed: () => context.push(NavigationManager.wrappedPath),
          icon: const Icon(FluentIcons.sparkle_24_filled),
          label: Text(
            context.l10n!.wrappedOpen('${listeningStatsService.year}'),
          ),
        ),
      ),
    );
  }
}

/// The yearly Wrapped, shown as full-screen story cards.
class WrappedPage extends StatefulWidget {
  const WrappedPage({super.key});

  @override
  State<WrappedPage> createState() => _WrappedPageState();
}

class _WrappedPageState extends State<WrappedPage> {
  late final WrappedSummary _summary = buildWrappedSummary(
    listeningStatsService.yearMonths,
    listeningStatsService.year,
  );
  final _pageController = PageController();
  final List<GlobalKey> _cardKeys = List.generate(7, (_) => GlobalKey());
  int _index = 0;

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  void _goTo(int index) {
    if (index < 0) return;
    if (index >= _cardKeys.length) {
      Navigator.of(context).pop();
      return;
    }
    _pageController.animateToPage(
      index,
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeOutCubic,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              Colors.black,
              Colors.black.withAlpha(240),
            ],
          ),
        ),
        child: SafeArea(
          child: _summary.isEmpty
              ? _buildMessage(context, context.l10n!.wrappedNoPlays)
              : _buildStories(context, _summary),
        ),
      ),
    );
  }

  Widget _buildMessage(BuildContext context, String message) {
    return Stack(
      children: [
        Center(
          child: Padding(
            padding: const EdgeInsets.all(32),
            child: Text(
              message,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white, fontSize: 18),
            ),
          ),
        ),
        const Align(alignment: Alignment.topRight, child: _CloseButton()),
      ],
    );
  }

  Widget _buildStories(BuildContext context, WrappedSummary summary) {
    final cards = [
      _IntroCard(summary: summary),
      _MinutesCard(summary: summary),
      _TopArtistCard(summary: summary),
      _TopSongsCard(summary: summary),
      _RepeatSongCard(summary: summary),
      _MonthsCard(summary: summary),
      _SummaryCard(summary: summary),
    ];
    final colorScheme = Theme.of(context).colorScheme;
    final gradients = [
      [colorScheme.primary, colorScheme.tertiary],
      [colorScheme.tertiaryContainer, colorScheme.primaryContainer],
      [colorScheme.secondary, colorScheme.primary],
      [colorScheme.primaryContainer, colorScheme.secondaryContainer],
      [colorScheme.tertiary, colorScheme.primaryContainer],
      [colorScheme.secondaryContainer, colorScheme.tertiaryContainer],
      [colorScheme.primary, colorScheme.secondary],
    ];

    final size = MediaQuery.sizeOf(context);
    final isMobile = size.width < 600;
    final cardPadding = isMobile
        ? const EdgeInsets.fromLTRB(12, 12, 12, 0)
        : const EdgeInsets.fromLTRB(24, 16, 24, 0);

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 4, 0),
          child: Row(
            children: [
              for (var i = 0; i < cards.length; i++)
                Expanded(
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 300),
                    height: 3,
                    margin: const EdgeInsets.symmetric(horizontal: 2),
                    decoration: BoxDecoration(
                      color: i <= _index ? Colors.white : Colors.white30,
                      borderRadius: BorderRadius.circular(1.5),
                    ),
                  ),
                ),
              const _CloseButton(),
            ],
          ),
        ),
        Expanded(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: (details) {
              final width = context.size?.width ?? 0;
              final isBack =
                  (details.localPosition.dx < width / 3) !=
                  (Directionality.of(context) == TextDirection.rtl);
              _goTo(isBack ? _index - 1 : _index + 1);
            },
            child: PageView.builder(
              controller: _pageController,
              itemCount: cards.length,
              onPageChanged: (index) => setState(() => _index = index),
              itemBuilder: (context, index) => Padding(
                padding: cardPadding,
                child: RepaintBoundary(
                  key: _cardKeys[index],
                  child: _StoryCard(
                    year: summary.year,
                    colors: gradients[index],
                    borderRadius: isMobile ? 20.0 : 32.0,
                    child: cards[index],
                  ),
                ),
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(12),
          child: FilledButton.tonalIcon(
            onPressed: () => shareRecapImage(
              context,
              key: _cardKeys[_index],
              fileName: 'musify-${summary.year}-wrapped-${_index + 1}.png',
            ),
            icon: const Icon(FluentIcons.share_24_regular),
            label: Text(context.l10n!.shareRecap),
          ),
        ),
      ],
    );
  }
}

class _CloseButton extends StatelessWidget {
  const _CloseButton();

  @override
  Widget build(BuildContext context) {
    return IconButton(
      tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
      color: Colors.white,
      icon: const Icon(FluentIcons.dismiss_24_regular),
      onPressed: () => Navigator.of(context).pop(),
    );
  }
}

class _StoryCard extends StatelessWidget {
  const _StoryCard({
    required this.year,
    required this.colors,
    required this.child,
    this.borderRadius = 28,
  });

  final int year;
  final List<Color> colors;
  final Widget child;
  final double borderRadius;

  @override
  Widget build(BuildContext context) {
    final foreground =
        ThemeData.estimateBrightnessForColor(colors.first) == Brightness.dark
        ? Colors.white
        : Colors.black;

    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(borderRadius),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: colors,
        ),
        boxShadow: [
          BoxShadow(
            color: colors.first.withAlpha(60),
            blurRadius: 16,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: DefaultTextStyle.merge(
        style: TextStyle(color: foreground),
        child: IconTheme.merge(
          data: IconThemeData(color: foreground),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 28, 24, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: child),
                const SizedBox(height: 12),
                Row(
                  children: [
                    const ImageIcon(
                      AssetImage('assets/icons/musify_icon.png'),
                      size: 18,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      'Musify Wrapped · $year',
                      style: const TextStyle(fontWeight: FontWeight.w800),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

const _labelStyle = TextStyle(fontSize: 18, fontWeight: FontWeight.w700);
const _headlineStyle = TextStyle(
  fontSize: 40,
  fontWeight: FontWeight.w900,
  height: 1.05,
);

class _IntroCard extends StatelessWidget {
  const _IntroCard({required this.summary});

  final WrappedSummary summary;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        FittedBox(
          child: Text(
            '${summary.year}',
            style: const TextStyle(
              fontSize: 120,
              fontWeight: FontWeight.w900,
              height: 1,
            ),
          ),
        ),
        const Text('Wrapped', style: _headlineStyle),
        const SizedBox(height: 16),
        Text(context.l10n!.wrappedIntro, style: _labelStyle),
      ],
    );
  }
}

class _MinutesCard extends StatelessWidget {
  const _MinutesCard({required this.summary});

  final WrappedSummary summary;

  @override
  Widget build(BuildContext context) {
    final locale = Localizations.localeOf(context).toString();
    final topMonth = summary.topMonth;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Text(context.l10n!.wrappedListenedFor, style: _labelStyle),
        FittedBox(
          child: Text(
            NumberFormat.decimalPattern(locale).format(summary.totalMinutes),
            style: const TextStyle(fontSize: 96, fontWeight: FontWeight.w900),
          ),
        ),
        Text(context.l10n!.minutesListened, style: _labelStyle),
        if (topMonth != null) ...[
          const SizedBox(height: 32),
          Text(
            context.l10n!.wrappedTopMonth(
              DateFormat.MMMM(locale).format(DateTime(summary.year, topMonth)),
            ),
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
          ),
        ],
      ],
    );
  }
}

class _TopArtistCard extends StatelessWidget {
  const _TopArtistCard({required this.summary});

  final WrappedSummary summary;

  @override
  Widget build(BuildContext context) {
    final artists = summary.topArtists;
    if (artists.isEmpty) return const SizedBox.shrink();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Text(context.l10n!.wrappedTopArtist, style: _labelStyle),
        const SizedBox(height: 8),
        Text(
          artists.first.name,
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
          style: _headlineStyle,
        ),
        const SizedBox(height: 32),
        for (var i = 1; i < artists.length; i++)
          _RankRow(rank: i + 1, title: artists[i].name),
      ],
    );
  }
}

class _TopSongsCard extends StatelessWidget {
  const _TopSongsCard({required this.summary});

  final WrappedSummary summary;

  @override
  Widget build(BuildContext context) {
    final songs = summary.topSongs;
    if (songs.isEmpty) return const SizedBox.shrink();
    final top = songs.first;
    final otherSongs = songs.skip(1).take(4).toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Text(context.l10n!.wrappedTopSongs, style: _labelStyle),
        const SizedBox(height: 16),
        _Artwork(song: top.song, size: 140),
        const SizedBox(height: 12),
        Expanded(
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  top.song['title'] ?? '',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 24,
                    fontWeight: FontWeight.w900,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '${top.song['artist']} · ${context.l10n!.wrappedPlays(top.plays)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                ),
                if (otherSongs.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  for (var i = 0; i < otherSongs.length; i++)
                    _RankRow(
                      rank: i + 2,
                      title: otherSongs[i].song['title'] ?? '',
                      subtitle: otherSongs[i].song['artist'] ?? '',
                      song: otherSongs[i].song,
                    ),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _RepeatSongCard extends StatelessWidget {
  const _RepeatSongCard({required this.summary});

  final WrappedSummary summary;

  @override
  Widget build(BuildContext context) {
    final top = summary.topSongs.first;
    final monthCount = summary.topSongMonthCount;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Text(context.l10n!.wrappedRepeatSong, style: _labelStyle),
        const SizedBox(height: 20),
        Center(child: _Artwork(song: top.song, size: 160)),
        const SizedBox(height: 20),
        Text(
          top.song['title']?.toString() ?? '',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: _headlineStyle,
        ),
        const SizedBox(height: 6),
        Text(
          '${top.song['artist'] ?? ''} · '
          '${context.l10n!.wrappedPlays(top.plays)}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 24),
        Row(
          children: [
            const Icon(FluentIcons.trophy_24_filled),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                monthCount > 0
                    ? context.l10n!.wrappedRepeatSongMonths(monthCount)
                    : context.l10n!.wrappedRepeatSongNoMonths,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class _MonthsCard extends StatelessWidget {
  const _MonthsCard({required this.summary});

  final WrappedSummary summary;

  @override
  Widget build(BuildContext context) {
    final locale = Localizations.localeOf(context).toString();
    final months = summary.topSongByMonth.keys.toList()..sort();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(context.l10n!.wrappedSongOfTheMonth, style: _labelStyle),
        const SizedBox(height: 12),
        Expanded(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: AlignmentDirectional.topStart,
            child: SizedBox(
              width: MediaQuery.sizeOf(context).width - 72,
              child: Column(
                children: [
                  for (final month in months)
                    _RankRow(
                      label: DateFormat.MMM(locale)
                          .format(DateTime(summary.year, month)),
                      title: summary.topSongByMonth[month]!.song['title'] ?? '',
                      subtitle:
                          summary.topSongByMonth[month]!.song['artist'] ?? '',
                      song: summary.topSongByMonth[month]!.song,
                    ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _SummaryCard extends StatelessWidget {
  const _SummaryCard({required this.summary});

  final WrappedSummary summary;

  @override
  Widget build(BuildContext context) {
    final locale = Localizations.localeOf(context).toString();

    Widget column(String title, List<String> items) => Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w800),
          ),
          const SizedBox(height: 8),
          for (var i = 0; i < items.length; i++)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(
                '${i + 1}. ${items[i]}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
        ],
      ),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        if (summary.topSongs.isNotEmpty) ...[
          Center(child: _Artwork(song: summary.topSongs.first.song, size: 170)),
          const SizedBox(height: 28),
        ],
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            column(context.l10n!.wrappedTopArtists, [
              for (final artist in summary.topArtists) artist.name,
            ]),
            const SizedBox(width: 16),
            column(context.l10n!.wrappedTopSongs, [
              for (final song in summary.topSongs)
                song.song['title']?.toString() ?? '',
            ]),
          ],
        ),
        const SizedBox(height: 20),
        Text(
          context.l10n!.minutesListened,
          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w800),
        ),
        Text(
          NumberFormat.decimalPattern(locale).format(summary.totalMinutes),
          style: const TextStyle(fontSize: 40, fontWeight: FontWeight.w900),
        ),
      ],
    );
  }
}

class _RankRow extends StatelessWidget {
  const _RankRow({
    required this.title,
    this.subtitle,
    this.rank,
    this.label,
    this.song,
  });

  final int? rank;
  final String? label;
  final String title;
  final String? subtitle;
  final Map<String, dynamic>? song;

  @override
  Widget build(BuildContext context) {
    final song = this.song;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          SizedBox(
            width: 44,
            child: Text(
              label ?? '#$rank',
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w900),
            ),
          ),
          if (song != null) ...[
            _Artwork(song: song, size: 40),
            const SizedBox(width: 10),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                if (subtitle != null)
                  Text(
                    subtitle!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Artwork extends StatelessWidget {
  const _Artwork({required this.song, required this.size});

  final Map<String, dynamic> song;
  final double size;

  @override
  Widget build(BuildContext context) {
    final placeholder = NullArtworkWidget(
      size: size,
      iconSize: size / 2.5,
      borderRadius: size / 10,
    );
    final image = song['image']?.toString();
    if (image == null || image.trim().isEmpty) return placeholder;

    // YouTube's 4:3 thumbnails letterbox a 16:9 frame: zoom past the black
    // bands so the cover fills the square.
    final isLetterboxed =
        image.contains('ytimg.com') &&
        image.contains('default.jpg') &&
        !image.contains('maxresdefault');
    return ClipRRect(
      borderRadius: BorderRadius.circular(size / 10),
      child: CachedNetworkImage(
        imageUrl: image,
        width: size,
        height: size,
        imageBuilder: (_, provider) => Transform.scale(
          scale: isLetterboxed ? 4 / 3 : 1,
          child: Image(
            image: provider,
            width: size,
            height: size,
            fit: BoxFit.cover,
          ),
        ),
        placeholder: (_, _) => SizedBox.square(dimension: size),
        errorWidget: (_, _, _) => placeholder,
      ),
    );
  }
}
