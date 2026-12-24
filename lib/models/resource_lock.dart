/// A cooperative "resource lock" (lease) shown in the "Ressourcen-Lock"
/// dashboard. Pure data; serialised over the mesh control plane.
///
/// These are **advisory** locks: PrivateLM tracks and displays them and lets
/// well-behaved callers acquire/release them, but they are NOT enforced by
/// the OS. They complement implicit reservations (e.g. a model shard holding
/// `assignedMb` of RAM) and are the basis for later scheduling.
library;

/// shared: many holders allowed. exclusive: exactly one holder.
enum LockMode { shared, exclusive }

LockMode lockModeFromString(String? s) =>
    s == 'shared' ? LockMode.shared : LockMode.exclusive;

/// What is being locked. `resource` uses a URI-like scheme, e.g.
/// `gpu:pve:0`, `ram:omarchy`, `vram:…`, `disk:synology:/volume1`,
/// `model:flint`, `file:/share/steam/appmanifest_440.acf`, `inference:master`.
enum ResourceKind { cpu, ram, gpu, vram, disk, file, model, inferenceSlot, nas, other }

ResourceKind resourceKindFromString(String? s) => switch (s) {
      'cpu' => ResourceKind.cpu,
      'ram' => ResourceKind.ram,
      'gpu' => ResourceKind.gpu,
      'vram' => ResourceKind.vram,
      'disk' => ResourceKind.disk,
      'file' => ResourceKind.file,
      'model' => ResourceKind.model,
      'inferenceSlot' => ResourceKind.inferenceSlot,
      'nas' => ResourceKind.nas,
      _ => ResourceKind.other,
    };

class LockHolder {
  final String nodeId;
  final String? taskId;

  const LockHolder({required this.nodeId, this.taskId});

  Map<String, dynamic> toMap() =>
      {'nodeId': nodeId, if (taskId != null) 'taskId': taskId};

  factory LockHolder.fromMap(Map<dynamic, dynamic> m) => LockHolder(
        nodeId: (m['nodeId'] as String?) ?? '',
        taskId: m['taskId'] as String?,
      );
}

class ResourceLock {
  final String lockId;
  final String resource; // e.g. gpu:pve:0
  final ResourceKind kind;
  final LockHolder holder;
  final LockMode mode;
  final int acquiredAtMs;
  final int expiresAtMs; // acquiredAt + ttl; renewed via /mesh/lock renew

  /// Reserved amount in the resource's unit (MB for ram/vram/disk; 1 for slots).
  final int? amount;
  final String? purpose; // cluster_shard | inference | write | pin | …

  const ResourceLock({
    required this.lockId,
    required this.resource,
    required this.kind,
    required this.holder,
    required this.mode,
    required this.acquiredAtMs,
    required this.expiresAtMs,
    this.amount,
    this.purpose,
  });

  bool isExpired(int nowMs) => nowMs >= expiresAtMs;

  Map<String, dynamic> toMap() => {
        'lockId': lockId,
        'resource': resource,
        'kind': kind.name,
        'holder': holder.toMap(),
        'mode': mode.name,
        'acquiredAtMs': acquiredAtMs,
        'expiresAtMs': expiresAtMs,
        if (amount != null) 'amount': amount,
        if (purpose != null) 'purpose': purpose,
      };

  factory ResourceLock.fromMap(Map<dynamic, dynamic> m) => ResourceLock(
        lockId: (m['lockId'] as String?) ?? '',
        resource: (m['resource'] as String?) ?? '',
        kind: resourceKindFromString(m['kind'] as String?),
        holder: m['holder'] is Map
            ? LockHolder.fromMap(m['holder'] as Map)
            : const LockHolder(nodeId: ''),
        mode: lockModeFromString(m['mode'] as String?),
        acquiredAtMs: (m['acquiredAtMs'] as num?)?.toInt() ?? 0,
        expiresAtMs: (m['expiresAtMs'] as num?)?.toInt() ?? 0,
        amount: (m['amount'] as num?)?.toInt(),
        purpose: m['purpose'] as String?,
      );
}
