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

/// A song known to be the same on both sides after a previous sync.
class SyncLink {
  const SyncLink(this.remoteId, this.localId);

  factory SyncLink.fromJson(Map json) =>
      SyncLink(json['r'].toString(), json['l'].toString());

  final String remoteId;
  final String localId;

  Map<String, String> toJson() => {'r': remoteId, 'l': localId};

  @override
  bool operator ==(Object other) =>
      other is SyncLink &&
      other.remoteId == remoteId &&
      other.localId == localId;

  @override
  int get hashCode => Object.hash(remoteId, localId);

  @override
  String toString() => 'SyncLink($remoteId <-> $localId)';
}

/// What has to change on each side, before any matching is done.
class SyncPlan {
  const SyncPlan({
    required this.addLocal,
    required this.addRemote,
    required this.removeLocal,
    required this.removeRemote,
    required this.keptLinks,
  });

  /// Remote ids that are new on the service and must reach Musify.
  final List<String> addLocal;

  /// Musify ids that are new locally and must reach the service.
  final List<String> addRemote;

  /// Musify ids to remove because they were removed on the service.
  final List<String> removeLocal;

  /// Remote ids to remove because they were removed in Musify.
  final List<String> removeRemote;

  /// Links of the previous sync that stay valid.
  final List<SyncLink> keptLinks;

  bool get isEmpty =>
      addLocal.isEmpty &&
      addRemote.isEmpty &&
      removeLocal.isEmpty &&
      removeRemote.isEmpty;
}

/// Compares both sides with the state of the previous sync ([base]) to tell
/// an addition from a removal.
///
/// * A song present on one side and absent from [base] was added there.
/// * A linked song missing on one side was removed there. With
///   [propagateDeletions] the removal is applied to the other side, if that
///   side receives changes in [direction]; otherwise the link is kept, so
///   the song is not copied back either.
/// * A song removed on both sides is forgotten.
///
/// The first sync has an empty [base], so nothing is ever deleted by it:
/// both libraries are merged.
SyncPlan planSync({
  required List<SyncLink> base,
  required List<String> remoteIds,
  required List<String> localIds,
  SyncDirection direction = SyncDirection.bidirectional,
  bool propagateDeletions = true,
}) {
  final remote = remoteIds.toSet();
  final local = localIds.toSet();
  final linkedRemote = <String>{};
  final linkedLocal = <String>{};

  final addLocal = <String>[];
  final addRemote = <String>[];
  final removeLocal = <String>[];
  final removeRemote = <String>[];
  final kept = <SyncLink>[];

  final pullsFromRemote = direction != SyncDirection.localToRemote;
  final pushesToRemote = direction != SyncDirection.remoteToLocal;

  for (final link in base) {
    // A link whose ids were already seen is a stale duplicate.
    if (!linkedRemote.add(link.remoteId) | !linkedLocal.add(link.localId)) {
      continue;
    }
    final inRemote = remote.contains(link.remoteId);
    final inLocal = local.contains(link.localId);

    if (inRemote && inLocal) {
      kept.add(link);
    } else if (inRemote) {
      // Removed in Musify. When Musify only receives, the removal is the
      // user's choice: it is kept, the song is not brought back.
      if (pushesToRemote && propagateDeletions) {
        removeRemote.add(link.remoteId);
      } else {
        kept.add(link);
      }
    } else if (inLocal) {
      // Removed on the service.
      if (pullsFromRemote && propagateDeletions) {
        removeLocal.add(link.localId);
      } else {
        kept.add(link);
      }
    }
    // Removed on both sides: the link is dropped.
  }

  if (pullsFromRemote) {
    for (final id in remote) {
      if (!linkedRemote.contains(id)) addLocal.add(id);
    }
  }
  if (pushesToRemote) {
    for (final id in local) {
      if (!linkedLocal.contains(id)) addRemote.add(id);
    }
  }

  return SyncPlan(
    addLocal: addLocal,
    addRemote: addRemote,
    removeLocal: removeLocal,
    removeRemote: removeRemote,
    keptLinks: kept,
  );
}
