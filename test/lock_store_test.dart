import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/models/resource_lock.dart';
import 'package:privatelm/services/resources/lock_store.dart';

void main() {
  group('LockStore', () {
    test('exclusive blocks a second holder', () {
      final s = LockStore(nowMs: () => 1000);
      s.acquire(resource: 'gpu:pve:0', kind: ResourceKind.gpu, holderNodeId: 'a');
      expect(() => s.acquire(resource: 'gpu:pve:0', kind: ResourceKind.gpu, holderNodeId: 'b'),
          throwsA(isA<LockConflict>()));
    });

    test('shared allows multiple holders, exclusive after shared blocked', () {
      final s = LockStore(nowMs: () => 1000);
      s.acquire(resource: 'file:x', kind: ResourceKind.file, holderNodeId: 'a', mode: LockMode.shared);
      s.acquire(resource: 'file:x', kind: ResourceKind.file, holderNodeId: 'b', mode: LockMode.shared);
      expect(s.list(resource: 'file:x').length, 2);
      expect(() => s.acquire(resource: 'file:x', kind: ResourceKind.file, holderNodeId: 'c', mode: LockMode.exclusive),
          throwsA(isA<LockConflict>()));
    });

    test('same holder is re-entrant', () {
      final s = LockStore(nowMs: () => 1000);
      s.acquire(resource: 'r', kind: ResourceKind.other, holderNodeId: 'a', holderTaskId: 't');
      final l2 = s.acquire(resource: 'r', kind: ResourceKind.other, holderNodeId: 'a', holderTaskId: 't');
      expect(s.list(resource: 'r').length, 1);
      expect(l2.holder.taskId, 't');
    });

    test('TTL expiry sweeps', () {
      var now = 1000;
      final s = LockStore(nowMs: () => now);
      final l = s.acquire(resource: 'r', kind: ResourceKind.ram, holderNodeId: 'a', ttlMs: 100);
      expect(s.list().length, 1);
      now = 1101;
      expect(s.list().length, 0); // swept
      expect(s.get(l.lockId), isNull);
    });

    test('renew extends TTL', () {
      var now = 1000;
      final s = LockStore(nowMs: () => now);
      final l = s.acquire(resource: 'r', kind: ResourceKind.ram, holderNodeId: 'a', ttlMs: 100);
      now = 1050;
      final r = s.renew(l.lockId, ttlMs: 1000);
      expect(r, isNotNull);
      now = 1100; // original would have expired
      expect(s.list().length, 1);
    });

    test('release and releaseAllFor', () {
      final s = LockStore(nowMs: () => 0);
      final a = s.acquire(resource: 'r1', kind: ResourceKind.other, holderNodeId: 'n', holderTaskId: 't');
      s.acquire(resource: 'r2', kind: ResourceKind.other, holderNodeId: 'n', holderTaskId: 't');
      s.acquire(resource: 'r3', kind: ResourceKind.other, holderNodeId: 'other');
      expect(s.release(a.lockId), isTrue);
      expect(s.releaseAllFor('n', taskId: 't'), 1);
      expect(s.list().length, 1);
      expect(s.releaseAllFor('n'), 0);
    });

    test('toMap/fromMap round-trip', () {
      final s = LockStore(nowMs: () => 5);
      final l = s.acquire(resource: 'gpu:x', kind: ResourceKind.gpu, holderNodeId: 'n', amount: 4096, purpose: 'cluster_shard', ttlMs: 100);
      final rt = ResourceLock.fromMap(l.toMap());
      expect(rt.resource, 'gpu:x');
      expect(rt.kind, ResourceKind.gpu);
      expect(rt.amount, 4096);
      expect(rt.mode, LockMode.exclusive);
      expect(rt.holder.nodeId, 'n');
    });
  });
}
