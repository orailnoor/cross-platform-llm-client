import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/models/resource_lock.dart';
import 'package:privatelm/services/resources/lock_store.dart';

void main() {
  test('LockStore saveToFile/loadFromFile round-trip; expired dropped', () async {
    final tmp = await Directory.systemTemp.createTemp('locks');
    final file = File('${tmp.path}/locks.json');

    var now = 1000;
    final s = LockStore(nowMs: () => now);
    s.acquire(resource: 'gpu:pve:0', kind: ResourceKind.gpu, holderNodeId: 'pve', amount: 4096, purpose: 'cluster_shard', ttlMs: 100000);
    s.acquire(resource: 'file:/share/steam', kind: ResourceKind.file, holderNodeId: 'omarchy', mode: LockMode.shared, ttlMs: 100000);
    s.acquire(resource: 'ram:x', kind: ResourceKind.ram, holderNodeId: 'x', ttlMs: 50); // will expire

    await s.saveToFile(file);
    expect(await file.exists(), isTrue);
    final raw = await file.readAsString();
    expect(raw.contains('gpu:pve:0'), isTrue);
    expect(raw.contains('file:/share/steam'), isTrue);

    // load into a fresh store at a later time; expired 'ram:x' (ttl 50) dropped
    now = 10000;
    final s2 = LockStore(nowMs: () => now);
    await s2.loadFromFile(file);
    final locks = s2.list();
    expect(locks.any((l) => l.resource == 'gpu:pve:0' && l.amount == 4096), isTrue);
    expect(locks.any((l) => l.resource == 'file:/share/steam' && l.mode == LockMode.shared), isTrue);
    expect(locks.any((l) => l.resource == 'ram:x'), isFalse); // expired dropped

    // still functional after load
    expect(s2.isLocked('gpu:pve:0'), isTrue);

    await tmp.delete(recursive: true);
  });

  test('corrupt file loads as empty', () async {
    final tmp = await Directory.systemTemp.createTemp('locks2');
    final file = File('${tmp.path}/bad.json')..writeAsStringSync('not json {');
    final s = LockStore();
    await s.loadFromFile(file);
    expect(s.list(), isEmpty);
    await tmp.delete(recursive: true);
  });

  test('onChange fires on acquire/release', () {
    final s = LockStore(nowMs: () => 0);
    var count = 0;
    s.onChange = () => count++;
    final l = s.acquire(resource: 'r', kind: ResourceKind.other, holderNodeId: 'n');
    s.release(l.lockId);
    expect(count, 2);
  });
}
