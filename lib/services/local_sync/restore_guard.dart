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

import 'package:hive_ce/hive_ce.dart';

/// Marks a backup restore whose files may already have been swapped while
/// the sync baseline still describes the previous library.
///
/// The marker is written and flushed before the first file is replaced, and
/// consumed only after the baseline has been forgotten (or the restore has
/// rolled back unchanged). A crash anywhere in between leaves it behind, so
/// startup can reconcile instead of syncing the restored library as a set
/// of deletions. It lives in `userNoBackup`, next to the baseline: that box
/// is neither part of a backup nor replaced by a restore.
const storageRestorePendingKey = 'localSyncPendingRestoreV2';

/// Whether an interrupted restore still has to be reconciled. Any stored
/// value counts, so a marker left by another build is honoured too.
bool get storageRestorePending =>
    Hive.isBoxOpen('userNoBackup') &&
    Hive.box('userNoBackup').containsKey(storageRestorePendingKey);

Future<Box> _store() async => Hive.isBoxOpen('userNoBackup')
    ? Hive.box('userNoBackup')
    : Hive.openBox('userNoBackup');

/// Persists the marker before a restore swaps any file. Returns whether a
/// marker was already pending, which only its own reconciliation may clear.
Future<bool> markStorageRestorePending() async {
  final store = await _store();
  final wasPending = store.containsKey(storageRestorePendingKey);
  await store.put(storageRestorePendingKey, true);
  await store.flush();
  return wasPending;
}

/// Consumes the marker. Callers must have forgotten the baseline first, or
/// proven the library is unchanged, or the crash window reopens.
Future<void> clearStorageRestorePending() async {
  final store = await _store();
  await store.delete(storageRestorePendingKey);
  await store.flush();
}
