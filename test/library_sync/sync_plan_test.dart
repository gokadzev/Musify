import 'package:flutter_test/flutter_test.dart';
import 'package:musify/services/library_sync/sync_models.dart';
import 'package:musify/services/library_sync/sync_plan.dart';

void main() {
  group('planSync', () {
    test('first sync merges both sides and deletes nothing', () {
      final plan = planSync(
        base: const [],
        remoteIds: ['r1', 'r2'],
        localIds: ['y1'],
      );
      expect(plan.addLocal, ['r1', 'r2']);
      expect(plan.addRemote, ['y1']);
      expect(plan.removeLocal, isEmpty);
      expect(plan.removeRemote, isEmpty);
    });

    test('unchanged linked songs are kept', () {
      const link = SyncLink('r1', 'y1');
      final plan = planSync(
        base: const [link],
        remoteIds: ['r1'],
        localIds: ['y1'],
      );
      expect(plan.isEmpty, isTrue);
      expect(plan.keptLinks, [link]);
    });

    test('a removal on one side is applied to the other', () {
      final plan = planSync(
        base: const [SyncLink('r1', 'y1'), SyncLink('r2', 'y2')],
        remoteIds: ['r2'],
        localIds: ['y1'],
      );
      expect(plan.removeLocal, ['y1']);
      expect(plan.removeRemote, ['r2']);
      expect(plan.keptLinks, isEmpty);
      expect(plan.addLocal, isEmpty);
      expect(plan.addRemote, isEmpty);
    });

    test('a song removed on both sides is forgotten', () {
      final plan = planSync(
        base: const [SyncLink('r1', 'y1')],
        remoteIds: const [],
        localIds: const [],
      );
      expect(plan.isEmpty, isTrue);
      expect(plan.keptLinks, isEmpty);
    });

    test('without propagation a removal is neither applied nor undone', () {
      const link = SyncLink('r1', 'y1');
      final plan = planSync(
        base: const [link],
        remoteIds: ['r1'],
        localIds: const [],
        propagateDeletions: false,
      );
      expect(plan.isEmpty, isTrue);
      expect(plan.keptLinks, [link]);
    });

    test('remote to local follows the service, keeps local removals', () {
      final plan = planSync(
        base: const [SyncLink('r1', 'y1'), SyncLink('r4', 'y4')],
        remoteIds: ['r1', 'r2'],
        localIds: ['y3', 'y4'],
        direction: SyncDirection.remoteToLocal,
      );
      // r2 is new on the service; r4 was removed there, so y4 goes.
      expect(plan.addLocal, ['r2']);
      expect(plan.removeLocal, ['y4']);
      // y1 was removed in Musify: not brought back. y3 is never sent.
      expect(plan.keptLinks, [const SyncLink('r1', 'y1')]);
      expect(plan.addRemote, isEmpty);
      expect(plan.removeRemote, isEmpty);
    });

    test('local to remote follows Musify, keeps remote removals', () {
      final plan = planSync(
        base: const [SyncLink('r1', 'y1')],
        remoteIds: ['r2'],
        localIds: ['y1', 'y5'],
        direction: SyncDirection.localToRemote,
      );
      expect(plan.addRemote, ['y5']);
      expect(plan.addLocal, isEmpty);
      expect(plan.removeLocal, isEmpty);
      expect(plan.keptLinks, [const SyncLink('r1', 'y1')]);
    });

    test('duplicate links do not cause duplicate work', () {
      final plan = planSync(
        base: const [SyncLink('r1', 'y1'), SyncLink('r2', 'y1')],
        remoteIds: ['r1', 'r2'],
        localIds: ['y1'],
      );
      expect(plan.isEmpty, isTrue);
    });
  });
}
