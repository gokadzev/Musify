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

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/constants/app_constants.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/main.dart' show logger;
import 'package:musify/services/common_services.dart';
import 'package:musify/services/playlist_download_service.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/services/router_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/theme/interface_style.dart';
import 'package:musify/theme/music_universe_tokens.dart';
import 'package:musify/utilities/app_utils.dart';
import 'package:musify/utilities/async_loader.dart';
import 'package:musify/utilities/flutter_toast.dart';
import 'package:musify/utilities/offline_playlist_dialogs.dart';
import 'package:musify/utilities/playlist_dialogs.dart';
import 'package:musify/utilities/playlist_utils.dart';
import 'package:musify/widgets/confirmation_dialog.dart';
import 'package:musify/widgets/mini_player_bottom_space.dart';
import 'package:musify/widgets/music_universe/mu_section_header.dart';
import 'package:musify/widgets/music_universe/mu_surface_card.dart';
import 'package:musify/widgets/playlist_bar.dart';
import 'package:musify/widgets/section_header.dart';

class LibraryPage extends StatefulWidget {
  const LibraryPage({super.key});

  @override
  _LibraryPageState createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LibraryPage> {
  late Future<List<dynamic>> _addedPlaylistsFuture;

  @override
  void initState() {
    super.initState();
    _addedPlaylistsFuture = getUserPlaylistsNotInFolders();
    userPlaylists.addListener(_refreshAddedPlaylists);
    userPlaylistFolders.addListener(_refreshAddedPlaylists);
    offlineMode.addListener(_onOfflineModeChanged);
  }

  @override
  void dispose() {
    userPlaylists.removeListener(_refreshAddedPlaylists);
    userPlaylistFolders.removeListener(_refreshAddedPlaylists);
    offlineMode.removeListener(_onOfflineModeChanged);
    super.dispose();
  }

  void _onOfflineModeChanged() {
    if (!offlineMode.value) _refreshAddedPlaylists();
  }

  void _refreshAddedPlaylists() {
    setState(() {
      _addedPlaylistsFuture = getUserPlaylistsNotInFolders();
    });
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([
        pinnedPlaylistIds,
        offlineMode,
        showLocalFiles,
        userCustomPlaylists,
        userPlaylistFolders,
        offlinePlaylistService.offlinePlaylists,
        userLikedPlaylists,
        onlinePlaylists,
        userPlaylists,
        userOfflineSongs,
      ]),
      builder: (context, _) => _buildLibrary(context),
    );
  }

  Widget _buildLibrary(BuildContext context) {
    // Show offline mode message if there is no content
    if (offlineMode.value) {
      final hasUserContent =
          userPlaylistFolders.value.isNotEmpty ||
          userPlaylists.value.isNotEmpty ||
          userCustomPlaylists.value.isNotEmpty;
      final hasOfflinePlaylists = offlinePlaylistService.offlinePlaylists.value
          .any((p) => p is Map && !PlaylistUtils.isArtistPlaylist(p));
      final hasOfflineArtists = getLikedArtistItems(offlineOnly: true)
          .isNotEmpty;
      final hasOfflineSongs = userOfflineSongs.value.isNotEmpty;

      if (!hasUserContent &&
          !hasOfflinePlaylists &&
          !hasOfflineArtists &&
          !hasOfflineSongs &&
          !showLocalFiles.value) {
        final colorScheme = Theme.of(context).colorScheme;
        return Scaffold(
          appBar: AppBar(title: Text(context.l10n!.library)),
          body: Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: colorScheme.primaryContainer,
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      FluentIcons.cloud_off_24_regular,
                      size: 40,
                      color: colorScheme.onPrimaryContainer,
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    context.l10n!.offlineMode,
                    style: Theme.of(context).textTheme.titleLarge?.copyWith(
                      color: colorScheme.onSurface,
                      fontWeight: FontWeight.w600,
                    ),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    context.l10n!.noOfflineLibraryContent,
                    style: Theme.of(context).textTheme.bodyMedium
                        ?.copyWith(color: colorScheme.onSurfaceVariant),
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            ),
          ),
        );
      }
    }

    return Scaffold(
      appBar: AppBar(title: Text(context.l10n!.library)),
      body: Padding(
        padding: commonSingleChildScrollViewPadding,
        child: CustomScrollView(
          slivers: [
            ..._buildPinnedSlivers(),
            ..._buildUserPlaylistsSlivers(),
            if (!offlineMode.value) ..._buildLikedPlaylistsSlivers(),
            ..._buildLikedArtistsSlivers(),
            const SliverMiniPlayerBottomSpace(),
          ],
        ),
      ),
    );
  }

  List<Widget> _buildPinnedSlivers() {
    final ids = pinnedPlaylistIds.value;
    if (ids.isEmpty) return [];

    final isOff = offlineMode.value;
    final items = resolvePinnedPlaylists(ids).where((p) {
      return !isOff ||
          offlinePlaylistService.isPlaylistDownloaded(
            p['ytid']?.toString() ?? '',
          );
    }).toList();

    if (items.isEmpty) return [];

    return [
      SliverToBoxAdapter(
        child: SectionHeader(
          title: context.l10n!.pinnedPlaylists,
          icon: FluentIcons.pin_24_filled,
        ),
      ),
      _buildSliverPlaylistList(items),
    ];
  }

  List<Widget> _buildUserPlaylistsSlivers() {
    final colorScheme = Theme.of(context).colorScheme;
    final isOffline = offlineMode.value;

    final rawOfflinePlaylists = offlinePlaylistService.offlinePlaylists.value;
    final visibleOfflinePlaylists = rawOfflinePlaylists
        .where((p) => p is Map && !PlaylistUtils.isArtistPlaylist(p))
        .toList();
    final folders = isOffline
        ? userPlaylistFolders.value
              .where(PlaylistUtils.folderHasOfflinePlaylists)
              .toList()
        : userPlaylistFolders.value;

    final offlinePlaylistsNotInFolders =
        PlaylistUtils.filterOfflinePlaylistsNotInFolders(
          visibleOfflinePlaylists,
          folders,
        );

    final offlineIdsNotInFolders = PlaylistUtils.offlinePlaylistIdsNotInFolders(
      visibleOfflinePlaylists,
      folders,
    );

    final allPlaylistsNotInFolders = getPlaylistsNotInFolders();
    final playlistsNotInFolders = PlaylistUtils.excludePlaylistsWithIds(
      allPlaylistsNotInFolders,
      offlineIdsNotInFolders,
    );

    final hasFolders = folders.isNotEmpty;
    final hasCustomPlaylists = playlistsNotInFolders.isNotEmpty;
    final showLocal = showLocalFiles.value;
    final hasLibraryContent =
        !isOffline || showLocal || hasFolders || hasCustomPlaylists;

    final slivers = <Widget>[];

    if (hasLibraryContent) {
      final isMusicUniverse = interfaceStyleNotifier.value.isThemed;

      slivers.add(
        SliverToBoxAdapter(
          child: Column(
            children: [
              if (isMusicUniverse)
                MuSectionHeader(
                  title: context.l10n!.customPlaylists,
                  padding: const EdgeInsets.fromLTRB(4, 12, 4, 10),
                  trailing: isOffline
                      ? null
                      : Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 2,
                              ),
                              onPressed: _showCreateFolderDialog,
                              icon: Icon(
                                FluentIcons.folder_add_24_regular,
                                color: colorScheme.onSurfaceVariant,
                              ),
                              tooltip: context.l10n!.createFolder,
                            ),
                            IconButton(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 2,
                              ),
                              onPressed: () =>
                                  showCreatePlaylistDialog(context),
                              icon: Icon(
                                FluentIcons.add_24_regular,
                                color: colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                )
              else
                SectionHeader(
                  title: context.l10n!.customPlaylists,
                  icon: FluentIcons.library_24_filled,
                  actionButton: isOffline
                      ? null
                      : Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 2,
                              ),
                              onPressed: _showCreateFolderDialog,
                              icon: Icon(
                                FluentIcons.folder_add_24_regular,
                                color: colorScheme.onSurfaceVariant,
                              ),
                              tooltip: context.l10n!.createFolder,
                            ),
                            IconButton(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 2,
                              ),
                              onPressed: () =>
                                  showCreatePlaylistDialog(context),
                              icon: Icon(
                                FluentIcons.add_24_regular,
                                color: colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                ),
              if (isMusicUniverse)
                _buildMusicUniverseQuickGrid(
                  context,
                  isOffline: isOffline,
                  showLocal: showLocal,
                )
              else ...[
                if (!isOffline) ...[
                  PlaylistBar(
                    context.l10n!.recentlyPlayed,
                    onPressed: () => NavigationManager.router.go(
                      '/library/userSongs/recents',
                    ),
                    cubeIcon: FluentIcons.history_24_regular,
                    borderRadius: commonCustomBarRadiusFirst,
                    showBuildActions: false,
                  ),
                  PlaylistBar(
                    context.l10n!.likedSongs,
                    onPressed: () =>
                        NavigationManager.router.go('/library/userSongs/liked'),
                    cubeIcon: FluentIcons.heart_24_regular,
                    showBuildActions: false,
                  ),
                  PlaylistBar(
                    context.l10n!.offlineSongs,
                    onPressed: () => NavigationManager.router.go(
                      '/library/userSongs/offline',
                    ),
                    cubeIcon: FluentIcons.cloud_off_24_regular,
                    showBuildActions: false,
                  ),
                  PlaylistBar(
                    context.l10n!.radioStations,
                    onPressed: () =>
                        NavigationManager.router.go('/library/radioStations'),
                    cubeIcon: FluentIcons.sound_source_24_regular,
                    borderRadius: showLocal || hasCustomPlaylists || hasFolders
                        ? BorderRadius.zero
                        : commonCustomBarRadiusLast,
                    showBuildActions: false,
                  ),
                ],
                if (showLocal)
                  PlaylistBar(
                    context.l10n!.localFiles,
                    onPressed: () =>
                        NavigationManager.router.go('/library/localFiles'),
                    cubeIcon: FluentIcons.folder_24_regular,
                    borderRadius: isOffline
                        ? (hasCustomPlaylists || hasFolders
                              ? commonCustomBarRadiusFirst
                              : commonCustomBarRadius)
                        : (hasCustomPlaylists || hasFolders
                              ? BorderRadius.zero
                              : commonCustomBarRadiusLast),
                    showBuildActions: false,
                  ),
              ],
            ],
          ),
        ),
      );

      if (hasFolders) {
        slivers.add(_buildFolderSliverList(folders, hasCustomPlaylists));
      }
      if (hasCustomPlaylists) {
        slivers.add(
          _buildSliverPlaylistList(playlistsNotInFolders, hasItemsBefore: true),
        );
      }
    }

    final offlinePlaylists = offlinePlaylistsNotInFolders;

    if (offlinePlaylists.isNotEmpty) {
      slivers
        ..add(
          SliverToBoxAdapter(
            child: SectionHeader(
              title: context.l10n!.offlinePlaylists,
              icon: FluentIcons.cloud_off_24_filled,
            ),
          ),
        )
        ..add(
          _buildSliverPlaylistList(offlinePlaylists, isOfflinePlaylists: true),
        );
    }

    if (!offlineMode.value && userPlaylists.value.isNotEmpty) {
      slivers.add(
        SliverToBoxAdapter(
          child: Column(
            children: [
              SectionHeader(
                title: context.l10n!.addedPlaylists,
                icon: FluentIcons.add_circle_24_filled,
                actionButton: IconButton(
                  padding: const EdgeInsets.only(right: 5),
                  onPressed: () => showCreatePlaylistDialog(context),
                  icon: Icon(
                    FluentIcons.add_24_regular,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
              AsyncLoader<List<dynamic>>(
                future: _addedPlaylistsFuture,
                emptyWidget: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 20),
                  child: Text(
                    context.l10n!.noPlaylistsAdded,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                    textAlign: TextAlign.center,
                  ),
                ),
                builder: _buildPlaylistListView,
              ),
            ],
          ),
        ),
      );
    }

    return slivers;
  }

  List<Widget> _buildLikedPlaylistsSlivers() {
    final likedPlaylists = getLikedPlaylistItems();
    if (likedPlaylists.isEmpty) return [];
    return [
      SliverToBoxAdapter(
        child: SectionHeader(
          title: context.l10n!.likedPlaylists,
          icon: FluentIcons.heart_24_filled,
        ),
      ),
      _buildSliverPlaylistList(likedPlaylists),
    ];
  }

  List<Widget> _buildLikedArtistsSlivers() {
    final likedArtists = getLikedArtistItems(offlineOnly: offlineMode.value);
    if (likedArtists.isEmpty) return [];
    return [
      SliverToBoxAdapter(
        child: SectionHeader(
          title: context.l10n!.artist,
          icon: FluentIcons.person_24_filled,
        ),
      ),
      _buildSliverPlaylistList(likedArtists),
    ];
  }

  Widget _buildSliverPlaylistList(
    List playlists, {
    bool isOfflinePlaylists = false,
    bool hasItemsAfter = false,
    bool hasItemsBefore = false,
  }) {
    return SliverPadding(
      padding: hasItemsAfter ? EdgeInsets.zero : commonListViewBottomPadding,
      sliver: SliverList.builder(
        itemCount: playlists.length,
        itemBuilder: (BuildContext context, index) {
          final playlist = playlists[index];
          final isArtist = playlist['source']?.toString() == 'youtube-artist';
          final borderRadius = getItemBorderRadius(
            index,
            playlists.length,
            hasItemsBefore: hasItemsBefore,
            hasItemsAfter: hasItemsAfter,
          );
          return PlaylistBar(
            key: listItemKey('library_playlist', index, playlist),
            playlist['title'],
            playlistId: playlist['ytid'],
            playlistArtwork: playlist['image'],
            cubeIcon: isArtist
                ? FluentIcons.person_24_filled
                : FluentIcons.text_bullet_list_24_filled,
            isAlbum: isArtist ? false : playlist['isAlbum'],
            playlistData:
                isArtist ||
                    playlist['source'] == 'user-created' ||
                    playlist['source'] == 'user-youtube' ||
                    isOfflinePlaylists
                ? playlist
                : null,
            onDelete:
                playlist['source'] == 'user-created' ||
                    playlist['source'] == 'user-youtube' ||
                    isOfflinePlaylists
                ? () => isOfflinePlaylists
                      ? _showRemoveOfflinePlaylistDialog(playlist)
                      : _showRemovePlaylistDialog(playlist)
                : null,
            borderRadius: borderRadius,
          );
        },
      ),
    );
  }

  Widget _buildFolderSliverList(List folders, bool hasPlaylistsAfter) {
    return SliverList.builder(
      itemCount: folders.length,
      itemBuilder: (BuildContext context, index) {
        final folder = folders[index];
        final isLastFolder = index == folders.length - 1;
        final borderRadius = isLastFolder && !hasPlaylistsAfter
            ? commonCustomBarRadiusLast
            : BorderRadius.zero;
        return PlaylistBar(
          folder['name'],
          playlistData: folder,
          borderRadius: borderRadius,
          onDelete: () => _showDeleteFolderDialog(folder),
        );
      },
    );
  }

  Widget _buildPlaylistListView(
    BuildContext context,
    List playlists, {
    bool isOfflinePlaylists = false,
    bool hasItemsAfter = false,
    bool hasItemsBefore = false,
  }) {
    return ListView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      itemCount: playlists.length,
      padding: hasItemsAfter ? EdgeInsets.zero : commonListViewBottomPadding,
      itemBuilder: (BuildContext context, index) {
        final playlist = playlists[index];
        final borderRadius = getItemBorderRadius(
          index,
          playlists.length,
          hasItemsBefore: hasItemsBefore,
          hasItemsAfter: hasItemsAfter,
        );
        return PlaylistBar(
          key: listItemKey('library_playlist', index, playlist),
          playlist['title'],
          playlistId: playlist['ytid'],
          playlistArtwork: playlist['image'],
          isAlbum: playlist['isAlbum'],
          playlistData:
              playlist['source'] == 'user-created' ||
                  playlist['source'] == 'user-youtube' ||
                  isOfflinePlaylists
              ? playlist
              : null,
          onDelete:
              playlist['source'] == 'user-created' ||
                  playlist['source'] == 'user-youtube' ||
                  isOfflinePlaylists
              ? () => isOfflinePlaylists
                    ? _showRemoveOfflinePlaylistDialog(playlist)
                    : _showRemovePlaylistDialog(playlist)
              : null,
          borderRadius: borderRadius,
        );
      },
    );
  }

  void _showRemoveOfflinePlaylistDialog(Map playlist) {
    final playlistId = playlist['ytid']?.toString() ?? '';
    if (playlistId.isEmpty) return;
    showRemoveOfflinePlaylistDialog(context, playlistId);
  }

  void _showRemovePlaylistDialog(Map playlist) => showDialog(
    context: context,
    builder: (BuildContext context) {
      return ConfirmationDialog(
        confirmationMessage: context.l10n!.removePlaylistQuestion,
        submitMessage: context.l10n!.remove,
        onCancel: () {
          Navigator.of(context).pop();
        },
        onSubmit: () {
          Navigator.of(context).pop();

          final playlistId = playlist['ytid']?.toString() ?? '';

          if (playlistId.isEmpty) {
            logger.log('Playlist ID is missing, cannot remove playlist.');
            showToast(context, context.l10n!.error);
            return;
          }

          removeUserPlaylistEntry(playlist);
          if (offlinePlaylistService.isPlaylistDownloaded(playlistId)) {
            unawaited(offlinePlaylistService.removeOfflinePlaylist(playlistId));
          }
        },
      );
    },
  );

  void _showCreateFolderDialog() => showDialog(
    context: context,
    builder: (BuildContext context) {
      var folderName = '';
      final colorScheme = Theme.of(context).colorScheme;

      return AlertDialog(
        icon: Container(
          width: 56,
          height: 56,
          decoration: BoxDecoration(
            color: colorScheme.primaryContainer,
            shape: BoxShape.circle,
          ),
          child: Icon(
            FluentIcons.folder_add_24_regular,
            color: colorScheme.primary,
            size: 32,
          ),
        ),
        title: Text(
          context.l10n!.createFolder,
          style: TextStyle(
            color: colorScheme.onSurface,
            fontWeight: FontWeight.w600,
          ),
        ),
        content: TextField(
          decoration: InputDecoration(
            labelText: context.l10n!.folderName,
            hintText: context.l10n!.newFolder,
            prefixIcon: Icon(
              FluentIcons.folder_20_regular,
              color: colorScheme.onSurfaceVariant,
            ),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
            filled: true,
            fillColor: colorScheme.surfaceContainerLow,
          ),
          onChanged: (value) {
            folderName = value;
          },
        ),
        actionsAlignment: MainAxisAlignment.center,
        actions: <Widget>[
          OutlinedButton(
            onPressed: () => Navigator.pop(context),
            style: OutlinedButton.styleFrom(
              side: BorderSide(color: colorScheme.outline),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
            child: Text(context.l10n!.cancel),
          ),
          FilledButton.icon(
            onPressed: () {
              if (folderName.trim().isNotEmpty) {
                final result = createPlaylistFolder(folderName.trim(), context);
                showToast(context, result);
              } else {
                showToast(context, context.l10n!.enterFolderName);
              }
              Navigator.pop(context);
            },
            icon: const Icon(FluentIcons.add_20_regular),
            label: Text(context.l10n!.create),
          ),
        ],
      );
    },
  );

  void _showDeleteFolderDialog(Map folder) => showDialog(
    context: context,
    builder: (BuildContext context) {
      return ConfirmationDialog(
        confirmationMessage: context.l10n!.deleteFolderQuestion,
        submitMessage: context.l10n!.delete,
        onCancel: () {
          Navigator.of(context).pop();
        },
        onSubmit: () {
          final result = deletePlaylistFolder(folder['id'], context);
          Navigator.of(context).pop();
          showToast(context, result);
        },
      );
    },
  );

  Widget _buildMusicUniverseQuickGrid(
    BuildContext context, {
    required bool isOffline,
    required bool showLocal,
  }) {
    final tokens = MusicUniverseTokens.of(context);
    final tiles = <({
      String title,
      IconData icon,
      Color accent,
      String route,
      int? count,
    })>[
      if (!isOffline) ...[
        (
          title: context.l10n!.recentlyPlayed,
          icon: FluentIcons.history_24_filled,
          accent: tokens.primaryAccent,
          route: '/library/userSongs/recents',
          count: userRecentlyPlayed.value.length,
        ),
        (
          title: context.l10n!.likedSongs,
          icon: FluentIcons.heart_24_filled,
          accent: tokens.secondaryAccent,
          route: '/library/userSongs/liked',
          count: userLikedSongsList.value.length,
        ),
        (
          title: context.l10n!.offlineSongs,
          icon: FluentIcons.cloud_off_24_filled,
          accent: tokens.primaryAccent,
          route: '/library/userSongs/offline',
          count: userOfflineSongs.value.length,
        ),
        (
          title: context.l10n!.radioStations,
          icon: FluentIcons.sound_source_24_filled,
          accent: tokens.secondaryAccent,
          route: '/library/radioStations',
          count: null,
        ),
      ],
      if (showLocal)
        (
          title: context.l10n!.localFiles,
          icon: FluentIcons.folder_24_filled,
          accent: tokens.primaryAccent,
          route: '/library/localFiles',
          count: null,
        ),
    ];

    if (tiles.isEmpty) return const SizedBox.shrink();

    return LayoutBuilder(
      builder: (context, constraints) {
        final crossAxisCount = constraints.maxWidth >= 760
            ? 4
            : (constraints.maxWidth >= 500 ? 3 : 2);
        return GridView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          padding: const EdgeInsets.only(bottom: 12),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: crossAxisCount,
            crossAxisSpacing: 12,
            mainAxisSpacing: 12,
            childAspectRatio: 1.55,
          ),
          itemCount: tiles.length,
          itemBuilder: (context, index) {
            final item = tiles[index];
            final isLight =
                interfaceStyleNotifier.value != InterfaceStyle.goldenHour &&
                Theme.of(context).brightness == Brightness.light;
            final isGoldenHour =
                interfaceStyleNotifier.value == InterfaceStyle.goldenHour;
            final tintColors = isGoldenHour
                ? const [
                    Color(0xFF162C31),
                    Color(0xFF13262B),
                    Color(0xFF1B2B2E),
                    Color(0xFF212422),
                  ]
                : (isLight
                      ? const [
                          Color(0xFFFDE8F3),
                          Color(0xFFE7F0FE),
                          Color(0xFFF1E8FD),
                          Color(0xFFFEF0E7),
                        ]
                      : const [
                          Color(0xFF28193B),
                          Color(0xFF19223E),
                          Color(0xFF211A3D),
                          Color(0xFF2B1D36),
                        ]);
            final cardTint = tintColors[index % tintColors.length];
            final radius = BorderRadius.circular(tokens.cardRadius);

            return Material(
              color: Colors.transparent,
              borderRadius: radius,
              child: InkWell(
                onTap: () => NavigationManager.router.go(item.route),
                borderRadius: radius,
                child: Ink(
                  decoration: BoxDecoration(
                    color: cardTint,
                    borderRadius: radius,
                    border: Border.all(color: tokens.cardBorder),
                  ),
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Icon(item.icon, color: item.accent, size: 26),
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            item.title,
                            style: TextStyle(
                              color: tokens.textPrimary,
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          if (item.count != null) ...[
                            const SizedBox(height: 2),
                            Text(
                              '${item.count}',
                              style: TextStyle(
                                color: tokens.textSecondary,
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }
}
