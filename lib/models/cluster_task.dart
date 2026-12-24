/// Something running on a node, for the "Ressourcen" dashboard.
/// Pure data; serialised over the mesh control plane.
library;

enum TaskKind {
  inference, // a chat/completion generation
  modelLoad, // loading a model into memory
  clusterShard, // this node holds part of a split model (llama.cpp RPC worker)
  download, // pulling a file (incl. multi-source)
  sync, // shared-storage sync
  lock, // holds a resource lock
  nasTask, // scrub/snapshot/replication/… reported by a NAS
  other,
}

TaskKind taskKindFromString(String? s) => switch (s) {
      'inference' => TaskKind.inference,
      'modelLoad' => TaskKind.modelLoad,
      'clusterShard' => TaskKind.clusterShard,
      'download' => TaskKind.download,
      'sync' => TaskKind.sync,
      'lock' => TaskKind.lock,
      'nasTask' => TaskKind.nasTask,
      _ => TaskKind.other,
    };

enum TaskStatus { running, queued, done, failed, cancelled }

TaskStatus taskStatusFromString(String? s) => switch (s) {
      'queued' => TaskStatus.queued,
      'done' => TaskStatus.done,
      'failed' => TaskStatus.failed,
      'cancelled' => TaskStatus.cancelled,
      _ => TaskStatus.running,
    };

/// Per-task resource usage (best-effort; null when unknown).
class TaskResources {
  final double? cpuPct;
  final int? ramMb;
  final int? vramMb;
  final int? gpuIndex;
  final double? netBps;
  final double? diskBps;

  const TaskResources({
    this.cpuPct,
    this.ramMb,
    this.vramMb,
    this.gpuIndex,
    this.netBps,
    this.diskBps,
  });

  Map<String, dynamic> toMap() => {
        if (cpuPct != null) 'cpuPct': cpuPct,
        if (ramMb != null) 'ramMb': ramMb,
        if (vramMb != null) 'vramMb': vramMb,
        if (gpuIndex != null) 'gpuIndex': gpuIndex,
        if (netBps != null) 'netBps': netBps,
        if (diskBps != null) 'diskBps': diskBps,
      };

  factory TaskResources.fromMap(Map<dynamic, dynamic> m) => TaskResources(
        cpuPct: (m['cpuPct'] as num?)?.toDouble(),
        ramMb: (m['ramMb'] as num?)?.toInt(),
        vramMb: (m['vramMb'] as num?)?.toInt(),
        gpuIndex: (m['gpuIndex'] as num?)?.toInt(),
        netBps: (m['netBps'] as num?)?.toDouble(),
        diskBps: (m['diskBps'] as num?)?.toDouble(),
      );
}

class ClusterTask {
  final String taskId;
  final String nodeId;
  final TaskKind kind;
  final String title;
  final TaskStatus status;
  final int startedAtMs;
  final int? finishedAtMs;
  final double? progress; // 0..1, null if unknown
  final TaskResources resources;
  final List<String> lockIds;

  /// For clusterShard: bytes of the model this node holds.
  final int? heldMb;

  const ClusterTask({
    required this.taskId,
    required this.nodeId,
    required this.kind,
    required this.title,
    this.status = TaskStatus.running,
    required this.startedAtMs,
    this.finishedAtMs,
    this.progress,
    this.resources = const TaskResources(),
    this.lockIds = const [],
    this.heldMb,
  });

  Map<String, dynamic> toMap() => {
        'taskId': taskId,
        'nodeId': nodeId,
        'kind': kind.name,
        'title': title,
        'status': status.name,
        'startedAtMs': startedAtMs,
        if (finishedAtMs != null) 'finishedAtMs': finishedAtMs,
        if (progress != null) 'progress': progress,
        'resources': resources.toMap(),
        'lockIds': lockIds,
        if (heldMb != null) 'heldMb': heldMb,
      };

  factory ClusterTask.fromMap(Map<dynamic, dynamic> m) => ClusterTask(
        taskId: (m['taskId'] as String?) ?? '',
        nodeId: (m['nodeId'] as String?) ?? '',
        kind: taskKindFromString(m['kind'] as String?),
        title: (m['title'] as String?) ?? '',
        status: taskStatusFromString(m['status'] as String?),
        startedAtMs: (m['startedAtMs'] as num?)?.toInt() ?? 0,
        finishedAtMs: (m['finishedAtMs'] as num?)?.toInt(),
        progress: (m['progress'] as num?)?.toDouble(),
        resources: m['resources'] is Map
            ? TaskResources.fromMap(m['resources'] as Map)
            : const TaskResources(),
        lockIds: [
          for (final l in (m['lockIds'] as List? ?? const [])) '$l',
        ],
        heldMb: (m['heldMb'] as num?)?.toInt(),
      );
}
