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

/// Shared types for syncing the Musify library with an external music
/// service. Nothing here knows about a specific service: Spotify implements
/// [LibrarySyncProvider] today, and other services (YouTube Music) can plug
/// into the same engine later.
library;

/// A track as the external service describes it.
class RemoteTrack {
  const RemoteTrack({
    required this.id,
    required this.title,
    required this.artists,
    this.durationMs,
    this.isrc,
  });

  /// The service's own identifier, used to add or remove the track there.
  final String id;
  final String title;
  final List<String> artists;
  final int? durationMs;
  final String? isrc;

  String get mainArtist => artists.isEmpty ? '' : artists.first;

  String get displayName =>
      artists.isEmpty ? title : '$title - ${artists.join(', ')}';
}

/// A playlist on the external service.
class RemotePlaylist {
  const RemotePlaylist({
    required this.id,
    required this.name,
    required this.isOwnedByUser,
    this.trackCount,
    this.imageUrl,
  });

  final String id;
  final String name;

  /// Some services (Spotify in its Personal tier) only return the contents
  /// of playlists the user owns, so others cannot be synced.
  final bool isOwnedByUser;
  final int? trackCount;
  final String? imageUrl;
}

/// A song of the Musify library, reduced to what matching needs.
class LocalTrack {
  const LocalTrack({
    required this.ytid,
    required this.title,
    required this.artist,
    this.durationSeconds,
  });

  factory LocalTrack.fromSong(Map song) => LocalTrack(
    ytid: song['ytid'].toString(),
    title: song['title']?.toString() ?? '',
    artist: song['artist']?.toString() ?? '',
    durationSeconds: song['duration'] is int ? song['duration'] as int : null,
  );

  final String ytid;
  final String title;
  final String artist;
  final int? durationSeconds;

  String get displayName => artist.isEmpty ? title : '$title - $artist';
}

/// Which way changes flow between the two libraries.
enum SyncDirection {
  /// Changes on either side are applied to the other one.
  bidirectional,

  /// The external service is the source; Musify follows it.
  remoteToLocal,

  /// Musify is the source; the external service follows it.
  localToRemote,
}

/// The operations a service must offer to be synced.
abstract class LibrarySyncProvider {
  /// Stable key used to store this service's state, for example `spotify`.
  String get id;

  Future<List<RemoteTrack>> fetchLikedTracks();
  Future<void> addLikedTracks(List<String> remoteIds);
  Future<void> removeLikedTracks(List<String> remoteIds);

  Future<List<RemotePlaylist>> fetchPlaylists();
  Future<List<RemoteTrack>> fetchPlaylistTracks(String playlistId);
  Future<void> addPlaylistTracks(String playlistId, List<String> remoteIds);
  Future<void> removePlaylistTracks(String playlistId, List<String> remoteIds);
  Future<RemotePlaylist> createPlaylist(String name);

  /// Finds the service's version of a Musify song, or `null`.
  Future<RemoteTrack?> findTrack(LocalTrack track);
}

/// Thrown when the service refuses to answer for a while (rate limit or
/// quota). The sync stops and is retried later instead of hammering it.
class SyncRateLimitedException implements Exception {
  const SyncRateLimitedException([this.retryAfter]);

  final Duration? retryAfter;

  @override
  String toString() => 'SyncRateLimitedException(retryAfter: $retryAfter)';
}

/// Thrown when the account must be connected again (revoked or expired
/// sign-in, wrong client ID, user not allowed in the developer app).
class SyncAuthException implements Exception {
  const SyncAuthException(this.message);

  final String message;

  @override
  String toString() => 'SyncAuthException: $message';
}
