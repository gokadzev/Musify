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

import 'package:musify/services/library_sync/sync_models.dart';
import 'package:musify/services/library_sync/sync_plan.dart';
import 'package:musify/services/library_sync/track_matcher.dart';

/// The Musify side of a sync. The app implements it on top of the liked
/// songs and custom playlists; tests use an in-memory fake.
abstract class LocalSyncLibrary {
  List<Map> likedSongs();
  Future<void> addLikedSongs(List<Map> songs);
  Future<void> removeLikedSongs(List<String> ytids);

  /// The songs of a custom playlist, or `null` if it no longer exists.
  List<Map>? playlistSongs(String playlistId);
  Future<String> createPlaylist(String name);
  Future<void> addPlaylistSongs(String playlistId, List<Map> songs);
  Future<void> removePlaylistSongs(String playlistId, List<String> ytids);
}

/// A pair of lists kept in sync: the liked songs, or one playlist on each
/// side. A missing [remoteId] or [localId] is created on the first sync.
class SyncCollection {
  const SyncCollection.liked()
    : isLiked = true,
      remoteId = null,
      localId = null,
      name = '';

  const SyncCollection.playlist({
    required this.name,
    this.remoteId,
    this.localId,
  }) : isLiked = false;

  factory SyncCollection.fromJson(Map json) => SyncCollection.playlist(
    name: json['name']?.toString() ?? '',
    remoteId: json['remoteId']?.toString(),
    localId: json['localId']?.toString(),
  );

  final bool isLiked;
  final String? remoteId;
  final String? localId;
  final String name;

  /// Where the state of the previous sync is stored. Playlists created on
  /// the other side keep the key of the side they came from.
  String get stateKey =>
      isLiked ? 'liked' : 'playlist:${remoteId ?? 'local:$localId'}';

  SyncCollection withIds({String? remoteId, String? localId}) =>
      SyncCollection.playlist(
        name: name,
        remoteId: remoteId ?? this.remoteId,
        localId: localId ?? this.localId,
      );

  Map<String, String?> toJson() => {
    'name': name,
    'remoteId': remoteId,
    'localId': localId,
  };
}

/// Totals of one sync run, shown to the user.
class SyncReport {
  int addedLocal = 0;
  int addedRemote = 0;
  int removedLocal = 0;
  int removedRemote = 0;

  /// Songs that could not be found on the other side.
  final List<String> unmatched = [];

  /// Playlists that were skipped (for example deleted in Musify).
  final List<String> skippedCollections = [];

  /// Playlists that failed with an unexpected error.
  final List<String> failedCollections = [];

  /// Set when the run was stopped early because the service throttled it.
  bool rateLimited = false;

  int get changes => addedLocal + addedRemote + removedLocal + removedRemote;
}

/// Progress of a run: [done] of [total] collections.
typedef SyncProgress = void Function(
  String collectionName,
  int done,
  int total,
);

/// Brings both libraries to the same content, collection by collection.
class LibrarySyncEngine {
  LibrarySyncEngine({
    required this.provider,
    required this.library,
    required this.store,
    required this.searchLocal,
    this.direction = SyncDirection.bidirectional,
    this.propagateDeletions = true,
    this.onError,
    TrackMatcher? matcher,
  }) : matcher = matcher ?? TrackMatcher(store: store, providerId: provider.id);

  final LibrarySyncProvider provider;
  final LocalSyncLibrary library;
  final SyncStore store;
  final LocalTrackSearch searchLocal;
  final SyncDirection direction;
  final bool propagateDeletions;
  final TrackMatcher matcher;
  final void Function(Object error, StackTrace stackTrace)? onError;

  String _baseKey(SyncCollection c) => 'base:${provider.id}:${c.stateKey}';

  List<SyncLink> loadBase(SyncCollection collection) {
    final raw = store.get(_baseKey(collection));
    if (raw is! List) return [];
    return raw.whereType<Map>().map(SyncLink.fromJson).toList();
  }

  Future<void> _saveBase(SyncCollection collection, List<SyncLink> links) =>
      store.put(_baseKey(collection), [for (final l in links) l.toJson()]);

  /// Forgets the state of a collection, so the next sync merges it again
  /// without deleting anything.
  Future<void> forget(SyncCollection collection) =>
      store.delete(_baseKey(collection));

  /// Syncs [collections] in order and returns them with any id created on
  /// the way, so the caller can save the links of new playlists.
  ///
  /// A [SyncRateLimitedException] stops the run: what was done is kept and
  /// [SyncReport.rateLimited] is set. A [SyncAuthException] is rethrown.
  Future<(SyncReport, List<SyncCollection>)> run(
    List<SyncCollection> collections, {
    SyncProgress? onProgress,
  }) async {
    final report = SyncReport();
    final updated = <SyncCollection>[];

    for (var i = 0; i < collections.length; i++) {
      var collection = collections[i];
      onProgress?.call(collection.name, i, collections.length);
      if (report.rateLimited) {
        updated.add(collection);
        continue;
      }
      try {
        final ready = await _prepare(collection, report);
        if (ready != null) {
          collection = ready;
          await _syncCollection(collection, report);
        }
      } on SyncRateLimitedException {
        report.rateLimited = true;
      } on SyncAuthException {
        rethrow;
      } catch (error, stackTrace) {
        // One broken playlist must not stop the others.
        report.failedCollections.add(collection.name);
        onError?.call(error, stackTrace);
      }
      updated.add(collection);
    }
    onProgress?.call('', collections.length, collections.length);
    return (report, updated);
  }

  /// Creates the missing side of a playlist. Returns `null` when the
  /// collection must be skipped.
  Future<SyncCollection?> _prepare(
    SyncCollection collection,
    SyncReport report,
  ) async {
    var current = collection;
    if (!current.isLiked) {
      if (current.localId != null &&
          library.playlistSongs(current.localId!) == null) {
        // Deleted in Musify: stop syncing it rather than recreating it.
        report.skippedCollections.add(current.name);
        return null;
      }
      if (current.remoteId == null) {
        final created = await provider.createPlaylist(current.name);
        current = current.withIds(remoteId: created.id);
        // Keep the previous state under the new key.
        final previous = loadBase(collection);
        await _saveBase(current, previous);
        await forget(collection);
      }
      if (current.localId == null) {
        current = current.withIds(
          localId: await library.createPlaylist(current.name),
        );
      }
    }
    return current;
  }

  Future<void> _syncCollection(
    SyncCollection current,
    SyncReport report,
  ) async {
    final remoteTracks = current.isLiked
        ? await provider.fetchLikedTracks()
        : await provider.fetchPlaylistTracks(current.remoteId!);
    final localSongs = current.isLiked
        ? library.likedSongs()
        : library.playlistSongs(current.localId!)!;

    final remoteById = {for (final t in remoteTracks) t.id: t};
    final localById = <String, Map>{
      for (final s in localSongs)
        if (s['ytid'] != null) s['ytid'].toString(): s,
    };

    final base = loadBase(current);
    final plan = planSync(
      base: base,
      remoteIds: [for (final t in remoteTracks) t.id],
      localIds: localById.keys.toList(),
      direction: direction,
      propagateDeletions: propagateDeletions,
    );

    final links = [...plan.keptLinks];
    final linkedRemote = {for (final l in links) l.remoteId};
    final linkedLocal = {for (final l in links) l.localId};

    // Removals first. If one fails, the previous state stays untouched and
    // the removal is tried again next time.
    if (plan.removeRemote.isNotEmpty) {
      await (current.isLiked
          ? provider.removeLikedTracks(plan.removeRemote)
          : provider.removePlaylistTracks(
              current.remoteId!,
              plan.removeRemote,
            ));
      report.removedRemote += plan.removeRemote.length;
    }
    if (plan.removeLocal.isNotEmpty) {
      await (current.isLiked
          ? library.removeLikedSongs(plan.removeLocal)
          : library.removePlaylistSongs(current.localId!, plan.removeLocal));
      report.removedLocal += plan.removeLocal.length;
    }

    try {
      // Service -> Musify.
      // Songs are linked only once they are really in Musify: a link to a
      // song missing locally would read as a removal next time.
      final songsToAdd = <Map>[];
      final pendingLocalLinks = <SyncLink>[];
      try {
        for (final remoteId in plan.addLocal) {
          final track = remoteById[remoteId];
          if (track == null) continue;
          final song = await matcher.toLocal(track, searchLocal);
          if (song == null) {
            report.unmatched.add(track.displayName);
            continue;
          }
          final ytid = song['ytid'].toString();
          final link = SyncLink(remoteId, ytid);
          if (localById.containsKey(ytid) || linkedLocal.contains(ytid)) {
            links.add(link);
          } else {
            songsToAdd.add(song);
            pendingLocalLinks.add(link);
            localById[ytid] = song;
          }
          linkedRemote.add(remoteId);
          linkedLocal.add(ytid);
        }
      } finally {
        // Also when a search stopped the loop early.
        if (songsToAdd.isNotEmpty) {
          await (current.isLiked
              ? library.addLikedSongs(songsToAdd)
              : library.addPlaylistSongs(current.localId!, songsToAdd));
          report.addedLocal += songsToAdd.length;
          links.addAll(pendingLocalLinks);
        }
      }

      // Musify -> service.
      final idsToAdd = <String>[];
      final pendingLinks = <SyncLink>[];
      for (final ytid in plan.addRemote) {
        if (linkedLocal.contains(ytid)) continue;
        final song = localById[ytid];
        if (song == null) continue;
        final remoteId = await matcher.toRemote(song, provider.findTrack);
        if (remoteId == null) {
          report.unmatched.add(LocalTrack.fromSong(song).displayName);
          continue;
        }
        final link = SyncLink(remoteId, ytid);
        if (remoteById.containsKey(remoteId) ||
            linkedRemote.contains(remoteId)) {
          links.add(link);
        } else {
          idsToAdd.add(remoteId);
          pendingLinks.add(link);
        }
        linkedRemote.add(remoteId);
        linkedLocal.add(ytid);
      }
      if (idsToAdd.isNotEmpty) {
        await (current.isLiked
            ? provider.addLikedTracks(idsToAdd)
            : provider.addPlaylistTracks(current.remoteId!, idsToAdd));
        report.addedRemote += idsToAdd.length;
        links.addAll(pendingLinks);
      }
    } finally {
      // Saved even when the run stops early, so finished work is not redone.
      await _saveBase(current, links);
    }
  }
}
