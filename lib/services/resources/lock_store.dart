/// Advisory resource-lock lease store. Pure logic, injectable clock; optional
/// **JSON file persistence** (not OS-enforced; well-behaved nodes cooperate).
library;

import 'dart:convert';
import 'dart:io';

import '../../models/resource_lock.dart';

class LockConflict implements Exception {
  final String message;
  const LockConflict(this.message);
  @override
  String toString() => 'LockConflict: $message';
}

class LockStore {
  final int Function() _nowMs;
  int _seq = 0;

  /// resource -> locks (exclusive => length 1; shared => N).
  final Map<String, List<ResourceLock>> _byResource = {};
  final Map<String, ResourceLock> _byId = {};

  LockStore({int Function()? nowMs}) : _nowMs = nowMs ?? _wall;

  static int _wall() => DateTime.now().millisecondsSinceEpoch;

  /// Drop expired leases; returns how many were swept.
  int sweep() {
    final now = _nowMs();
    final expired = [
      for (final l in _byId.values)
        if (l.isExpired(now)) l.lockId,
    ];
    for (final id in expired) {
      release(id);
    }
    return expired.length;
  }

  List<ResourceLock> list({String? resource, String? nodeId}) {
    sweep();
    return [
      for (final l in _byId.values)
        if ((resource == null || l.resource == resource) &&
            (nodeId == null || l.holder.nodeId == nodeId))
          l,
    ];
  }

  ResourceLock? get(String lockId) {
    sweep();
    return _byId[lockId];
  }

  /// Acquire a lease. [ttlMs] auto-expires (default 30s; renew to keep).
  /// Throws [LockConflict] if an incompatible lock is held.
  ResourceLock acquire({
    required String resource,
    required ResourceKind kind,
    required String holderNodeId,
    String? holderTaskId,
    LockMode mode = LockMode.exclusive,
    int? amount,
    String? purpose,
    int ttlMs = 30000,
  }) {
    sweep();
    final existing = (_byResource[resource] ?? const <ResourceLock>[]).toList();
    final conflicts = existing.where((l) {
      if (l.holder.nodeId == holderNodeId &&
          l.holder.taskId == holderTaskId) {
        return false; // re-entrant: same holder
      }
      if (mode == LockMode.exclusive || l.mode == LockMode.exclusive) {
        return true;
      }
      return false; // shared + shared ok
    }).toList();
    if (conflicts.isNotEmpty) {
      final c = conflicts.first;
      throw LockConflict(
          '$resource already held by ${c.holder.nodeId} (${c.mode.name})');
    }
    final now = _nowMs();
    final lock = ResourceLock(
      lockId: 'lock-${_seq++}-${now.toRadixString(36)}',
      resource: resource,
      kind: kind,
      holder: LockHolder(nodeId: holderNodeId, taskId: holderTaskId),
      mode: mode,
      acquiredAtMs: now,
      expiresAtMs: now + ttlMs,
      amount: amount,
      purpose: purpose,
    );
    // Re-entrant acquire by same holder replaces its own existing lease.
    existing.removeWhere((l) {
      final same =
          l.holder.nodeId == holderNodeId && l.holder.taskId == holderTaskId;
      if (same) _byId.remove(l.lockId);
      return same;
    });
    existing.add(lock);
    _byResource[resource] = existing;
    _byId[lock.lockId] = lock;
    onChange?.call();
    return lock;
  }

  /// Extend a held lease; returns updated lock or null if unknown/expired.
  ResourceLock? renew(String lockId, {int ttlMs = 30000}) {
    sweep();
    final l = _byId[lockId];
    if (l == null) return null;
    final updated = ResourceLock(
      lockId: l.lockId,
      resource: l.resource,
      kind: l.kind,
      holder: l.holder,
      mode: l.mode,
      acquiredAtMs: l.acquiredAtMs,
      expiresAtMs: _nowMs() + ttlMs,
      amount: l.amount,
      purpose: l.purpose,
    );
    _byId[lockId] = updated;
    final list = _byResource[l.resource];
    if (list != null) {
      final i = list.indexWhere((x) => x.lockId == lockId);
      if (i >= 0) list[i] = updated;
    }
    onChange?.call();
    return updated;
  }

  bool release(String lockId) {
    final l = _byId.remove(lockId);
    if (l == null) return false;
    final list = _byResource[l.resource];
    list?.removeWhere((x) => x.lockId == lockId);
    if (list != null && list.isEmpty) _byResource.remove(l.resource);
    onChange?.call();
    return true;
  }

  /// Release everything a holder owns (e.g. node going offline / task ends).
  int releaseAllFor(String nodeId, {String? taskId}) {
    final ids = [
      for (final l in _byId.values)
        if (l.holder.nodeId == nodeId &&
            (taskId == null || l.holder.taskId == taskId))
          l.lockId,
    ];
    for (final id in ids) {
      release(id);
    }
    return ids.length;
  }

  /// Is `resource` currently locked (any mode)? 
  bool isLocked(String resource) => list(resource: resource).isNotEmpty;

  // ── Persistence (JSON; atomic-ish; TTL-filtered on load) ──────────────

  /// Snapshot all live (non-expired) locks.
  List<ResourceLock> snapshot() => list();

  /// Persist snapshot to `file`. Writes `<file>.tmp` then renames.
  Future<void> saveToFile(File file) async {
    sweep();
    final json = const JsonEncoder.withIndent('  ')
        .convert([for (final l in _byId.values) l.toMap()]);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(json);
    if (await file.exists()) await file.delete();
    await tmp.rename(file.path);
  }

  /// Load locks from a JSON file; **expired entries are dropped**.
  /// Replaces current contents. Returns `this`.
  Future<LockStore> loadFromFile(File file) async {
    clear();
    if (await file.exists()) {
      try {
        final raw = jsonDecode(await file.readAsString());
        if (raw is List) {
          final now = _nowMs();
          for (final e in raw) {
            if (e is! Map) continue;
            final l = ResourceLock.fromMap(e);
            if (l.lockId.isEmpty) continue;
            if (l.isExpired(now)) continue; // drop expired
            _byId[l.lockId] = l;
            (_byResource[l.resource] ??= []).add(l);
          }
        }
      } catch (_) {/* corrupt file → empty */}
    }
    return this;
  }

  /// Insert a lock as-is (used to restore from persistence). Skips expired.
  void restore(ResourceLock l, {int? nowMs}) {
    final now = nowMs ?? _nowMs();
    if (l.isExpired(now)) return;
    _byId[l.lockId] = l;
    final list = _byResource[l.resource] ??= [];
    list.removeWhere((x) => x.lockId == l.lockId);
    list.add(l);
  }

  /// Remove all locks.
  void clear() {
    _byId.clear();
    _byResource.clear();
  }

  /// Change notifier for persistence hooks.
  void Function()? onChange;
}
