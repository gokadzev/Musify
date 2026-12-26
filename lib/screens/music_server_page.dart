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
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/constants/app_constants.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/main.dart';
import 'package:musify/services/subsonic_service.dart';
import 'package:musify/utilities/app_utils.dart';
import 'package:musify/utilities/flutter_toast.dart';
import 'package:musify/utilities/mediaitem.dart';
import 'package:musify/widgets/custom_bar.dart';
import 'package:musify/widgets/playlist_artwork.dart';
import 'package:musify/widgets/song_artwork.dart';
import 'package:musify/widgets/spinner.dart';

/// Settings page: connect to, or disconnect from, a Subsonic-compatible server.
class MusicServerSettingsPage extends StatefulWidget {
  const MusicServerSettingsPage({super.key});

  @override
  State<MusicServerSettingsPage> createState() =>
      _MusicServerSettingsPageState();
}

class _MusicServerSettingsPageState extends State<MusicServerSettingsPage> {
  final _url = TextEditingController();
  final _username = TextEditingController();
  final _password = TextEditingController();
  bool _connecting = false;

  @override
  void dispose() {
    _url.dispose();
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _connect() async {
    final l10n = context.l10n!;
    if (_url.text.trim().isEmpty || _username.text.trim().isEmpty) return;
    setState(() => _connecting = true);
    try {
      await connectSubsonicServer(
        SubsonicServer.withPassword(
          url: _url.text,
          username: _username.text,
          password: _password.text,
        ),
      );
      _password.clear();
      if (mounted) showToast(context, l10n.musicServerConnected);
    } on SubsonicException catch (e) {
      if (mounted) {
        showToast(
          context,
          e.isAuthError ? l10n.musicServerWrongLogin : e.message,
        );
      }
    } catch (e, stackTrace) {
      logger.log('Music server error', error: e, stackTrace: stackTrace);
      if (mounted) showToast(context, l10n.musicServerUnreachable);
    } finally {
      if (mounted) setState(() => _connecting = false);
    }
  }

  InputDecoration _decoration(String label, {String? hint}) {
    final colorScheme = Theme.of(context).colorScheme;
    return InputDecoration(
      labelText: label,
      hintText: hint,
      filled: true,
      fillColor: colorScheme.surfaceContainerHigh,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide.none,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n!;
    return Scaffold(
      appBar: AppBar(title: Text(l10n.musicServer)),
      body: ValueListenableBuilder<SubsonicServer?>(
        valueListenable: subsonicServer,
        builder: (context, server, _) => ListView(
          padding: commonSingleChildScrollViewPadding,
          children: server != null
              ? [
                  CustomBar(
                    server.url,
                    FluentIcons.server_24_regular,
                    description: server.username,
                    borderRadius: commonCustomBarRadius,
                  ),
                  const SizedBox(height: 16),
                  OutlinedButton.icon(
                    onPressed: () => unawaited(disconnectSubsonicServer()),
                    icon: const Icon(FluentIcons.plug_disconnected_24_regular),
                    label: Text(l10n.musicServerDisconnect),
                  ),
                ]
              : [
                  Text(
                    l10n.musicServerDescription,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 16),
                  TextField(
                    controller: _url,
                    enabled: !_connecting,
                    keyboardType: TextInputType.url,
                    autocorrect: false,
                    decoration: _decoration(
                      l10n.musicServerAddress,
                      hint: 'https://music.example.com',
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _username,
                    enabled: !_connecting,
                    autocorrect: false,
                    decoration: _decoration(l10n.musicServerUsername),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _password,
                    enabled: !_connecting,
                    obscureText: true,
                    autocorrect: false,
                    decoration: _decoration(l10n.musicServerPassword),
                    onSubmitted: (_) => _connect(),
                  ),
                  const SizedBox(height: 16),
                  FilledButton.icon(
                    onPressed: _connecting ? null : _connect,
                    icon: _connecting
                        ? const SizedBox.square(
                            dimension: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(FluentIcons.plug_connected_24_regular),
                    label: Text(l10n.musicServerConnect),
                  ),
                ],
        ),
      ),
    );
  }
}

/// Library page: the albums of the connected server.
class MusicServerLibraryPage extends StatefulWidget {
  const MusicServerLibraryPage({super.key});

  @override
  State<MusicServerLibraryPage> createState() => _MusicServerLibraryPageState();
}

class _MusicServerLibraryPageState extends State<MusicServerLibraryPage> {
  final _albums = <Map<String, dynamic>>[];
  bool _loading = false;
  bool _hasMore = true;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_loadMore());
  }

  Future<void> _loadMore() async {
    final client = subsonicClient;
    if (_loading || !_hasMore || client == null) return;
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final page = await client.getAlbums(offset: _albums.length);
      if (!mounted) return;
      setState(() {
        _albums.addAll(page);
        _hasMore = page.length == subsonicAlbumPageSize;
      });
    } catch (e, stackTrace) {
      logger.log('Music server albums', error: e, stackTrace: stackTrace);
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n!;
    final Widget body;
    if (_albums.isEmpty && _loading) {
      body = const Spinner();
    } else if (_albums.isEmpty) {
      body = _Message(
        _failed ? l10n.musicServerUnreachable : l10n.musicServerEmpty,
        onRetry: _failed ? _loadMore : null,
      );
    } else {
      body = NotificationListener<ScrollNotification>(
        onNotification: (n) {
          if (n.metrics.extentAfter < 600) unawaited(_loadMore());
          return false;
        },
        child: ListView.builder(
          padding: commonSingleChildScrollViewPadding.copyWith(bottom: 96),
          itemCount: _albums.length + (_loading ? 1 : 0),
          itemBuilder: (context, i) {
            if (i == _albums.length) {
              return const Padding(
                padding: EdgeInsets.all(16),
                child: Spinner(),
              );
            }
            final album = _albums[i];
            final artist = album['artist'].toString();
            return CustomBar(
              key: ValueKey(album['id']),
              album['title'].toString(),
              FluentIcons.album_24_regular,
              description: artist.isEmpty ? null : artist,
              leading: PlaylistArtwork(
                playlistArtwork: album['image'],
                size: 52,
                cubeIcon: FluentIcons.album_24_regular,
              ),
              borderRadius: getItemBorderRadius(i, _albums.length),
              onTap: () => context.push('/library/server/album', extra: album),
            );
          },
        ),
      );
    }
    return Scaffold(
      appBar: AppBar(title: Text(l10n.musicServer)),
      body: body,
    );
  }
}

/// The tracks of one server album; tapping one plays the album from there.
class MusicServerAlbumPage extends StatefulWidget {
  const MusicServerAlbumPage({super.key, required this.album});

  final Map<String, dynamic> album;

  @override
  State<MusicServerAlbumPage> createState() => _MusicServerAlbumPageState();
}

class _MusicServerAlbumPageState extends State<MusicServerAlbumPage> {
  late Future<List<Map<String, dynamic>>> _songs = _fetch();

  Future<List<Map<String, dynamic>>> _fetch() async {
    final client = subsonicClient;
    if (client == null) return const [];
    return client.getAlbumSongs(widget.album['id'].toString());
  }

  void _play(List<Map<String, dynamic>> songs, int index) {
    unawaited(
      audioHandler.playPlaylistSong(
        playlist: {'title': widget.album['title'], 'list': List<Map>.of(songs)},
        songIndex: index,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n!;
    return Scaffold(
      appBar: AppBar(title: Text(widget.album['title'].toString())),
      body: FutureBuilder<List<Map<String, dynamic>>>(
        future: _songs,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Spinner();
          }
          final songs = snapshot.data ?? const [];
          if (songs.isEmpty) {
            return _Message(
              snapshot.hasError
                  ? l10n.musicServerUnreachable
                  : l10n.musicServerEmpty,
              onRetry: snapshot.hasError
                  ? () => setState(() => _songs = _fetch())
                  : null,
            );
          }
          return ListView.builder(
            padding: commonSingleChildScrollViewPadding.copyWith(bottom: 96),
            itemCount: songs.length + 1,
            itemBuilder: (context, i) {
              if (i == 0) {
                return Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: FilledButton.icon(
                    onPressed: () => _play(songs, 0),
                    icon: const Icon(FluentIcons.play_24_filled),
                    label: Text(l10n.play),
                  ),
                );
              }
              final song = songs[i - 1];
              final artist = song['artist'].toString();
              return CustomBar(
                key: ValueKey(song['ytid']),
                song['title'].toString(),
                FluentIcons.music_note_2_24_regular,
                description: artist.isEmpty ? null : artist,
                leading: SongArtworkWidget(
                  size: 52,
                  metadata: mapToMediaItem(song),
                ),
                borderRadius: getItemBorderRadius(i - 1, songs.length),
                onTap: () => _play(songs, i - 1),
              );
            },
          );
        },
      ),
    );
  }
}

class _Message extends StatelessWidget {
  const _Message(this.text, {this.onRetry});

  final String text;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              text,
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            if (onRetry != null) ...[
              const SizedBox(height: 16),
              OutlinedButton(
                onPressed: onRetry,
                child: Text(context.l10n!.musicServerRetry),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
