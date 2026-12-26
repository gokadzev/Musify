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

/// Minimal persistent storage used by the sync engine. A Hive box fits it,
/// and tests use [MemorySyncStore].
abstract class SyncStore {
  dynamic get(String key);
  Future<void> put(String key, dynamic value);
  Future<void> delete(String key);
  Iterable<dynamic> get keys;
}

class MemorySyncStore implements SyncStore {
  final _values = <String, dynamic>{};

  @override
  dynamic get(String key) => _values[key];

  @override
  Future<void> put(String key, dynamic value) async => _values[key] = value;

  @override
  Future<void> delete(String key) async => _values.remove(key);

  @override
  Iterable<dynamic> get keys => _values.keys;
}

/// Finds the YouTube song of a remote track, or `null` when none fits.
typedef LocalTrackSearch = Future<Map?> Function(RemoteTrack track);

/// Finds the remote track of a Musify song, or `null` when none fits.
typedef RemoteTrackSearch = Future<RemoteTrack?> Function(LocalTrack track);

/// Remembers which remote track is which YouTube song, so each song is
/// searched for once. A failed search is remembered too and retried after
/// [missRetryAfter], so a song that cannot be found does not cost a search
/// on every sync.
class TrackMatcher {
  TrackMatcher({
    required this.store,
    required this.providerId,
    this.missRetryAfter = const Duration(days: 7),
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final SyncStore store;
  final String providerId;
  final Duration missRetryAfter;
  final DateTime Function() _now;

  String _remoteKey(String remoteId) => 'match:$providerId:r:$remoteId';
  String _localKey(String ytid) => 'match:$providerId:l:$ytid';

  /// The cached song for [remoteId], without searching.
  Map? cachedLocal(String remoteId) {
    final entry = store.get(_remoteKey(remoteId));
    return entry is Map && entry['song'] is Map ? entry['song'] as Map : null;
  }

  /// The cached remote id for [ytid], without searching.
  String? cachedRemoteId(String ytid) {
    final entry = store.get(_localKey(ytid));
    return entry is Map ? entry['id']?.toString() : null;
  }

  bool _isFreshMiss(dynamic entry) {
    if (entry is! Map || entry['miss'] is! int) return false;
    final missedAt = DateTime.fromMillisecondsSinceEpoch(entry['miss'] as int);
    return _now().difference(missedAt) < missRetryAfter;
  }

  Future<void> link(String remoteId, Map song) async {
    final ytid = song['ytid']?.toString();
    if (ytid == null || ytid.isEmpty) return;
    await store.put(_remoteKey(remoteId), {
      'song': Map<String, dynamic>.from(song),
    });
    await store.put(_localKey(ytid), {'id': remoteId});
  }

  /// The Musify song for [track], searching with [search] when unknown.
  Future<Map?> toLocal(RemoteTrack track, LocalTrackSearch search) async {
    final entry = store.get(_remoteKey(track.id));
    if (entry is Map && entry['song'] is Map) return entry['song'] as Map;
    if (_isFreshMiss(entry)) return null;

    final song = await search(track);
    if (song == null || song['ytid'] == null) {
      await store.put(_remoteKey(track.id), {
        'miss': _now().millisecondsSinceEpoch,
      });
      return null;
    }
    await link(track.id, song);
    return song;
  }

  /// The remote id for [song], searching with [search] when unknown.
  Future<String?> toRemote(Map song, RemoteTrackSearch search) async {
    final ytid = song['ytid']?.toString();
    if (ytid == null || ytid.isEmpty) return null;

    final entry = store.get(_localKey(ytid));
    if (entry is Map && entry['id'] != null) return entry['id'].toString();
    if (_isFreshMiss(entry)) return null;

    final remote = await search(LocalTrack.fromSong(song));
    if (remote == null) {
      await store.put(_localKey(ytid), {'miss': _now().millisecondsSinceEpoch});
      return null;
    }
    await link(remote.id, song);
    return remote.id;
  }

  /// Forgets every cached match of this service.
  Future<void> clear() async {
    final prefix = 'match:$providerId:';
    final keys = store.keys
        .whereType<String>()
        .where((k) => k.startsWith(prefix))
        .toList();
    for (final key in keys) {
      await store.delete(key);
    }
  }
}
