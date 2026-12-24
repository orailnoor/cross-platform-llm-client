/// Per-device live metrics for the "Ressourcen" dashboard.
///
/// Pure data (no Flutter / no I/O) so it can be unit-tested and serialised
/// over the mesh control plane. Numbers are best-effort: a field is `null`
/// when this platform cannot report it (e.g. GPU temp on a VM, CPU usage on
/// a phone without /proc). Nothing here is invented.
library;

/// What kind of node this is.
enum NodeKind { pc, phone, nas, unknown }

NodeKind nodeKindFromString(String? s) => switch (s) {
      'pc' => NodeKind.pc,
      'phone' => NodeKind.phone,
      'nas' => NodeKind.nas,
      _ => NodeKind.unknown,
    };

String nodeKindToString(NodeKind k) => k.name;

class CpuMetrics {
  final String? model;
  final int cores; // logical cores; 0 if unknown

  /// 0..100, null if it cannot be sampled (needs two samples or unsupported).
  final double? usagePct;
  final double? tempC;
  final double? loadAvg1;

  /// How many cores inference may use (0 = all). Mirrors ClusterService.
  final int allocatedCores;

  const CpuMetrics({
    this.model,
    this.cores = 0,
    this.usagePct,
    this.tempC,
    this.loadAvg1,
    this.allocatedCores = 0,
  });

  int get effectiveCores =>
      allocatedCores > 0 && cores > 0 ? allocatedCores.clamp(1, cores) : cores;

  Map<String, dynamic> toMap() => {
        if (model != null) 'model': model,
        'cores': cores,
        if (usagePct != null) 'usagePct': usagePct,
        if (tempC != null) 'tempC': tempC,
        if (loadAvg1 != null) 'loadAvg1': loadAvg1,
        'allocatedCores': allocatedCores,
      };

  factory CpuMetrics.fromMap(Map<dynamic, dynamic> m) => CpuMetrics(
        model: m['model'] as String?,
        cores: (m['cores'] as num?)?.toInt() ?? 0,
        usagePct: (m['usagePct'] as num?)?.toDouble(),
        tempC: (m['tempC'] as num?)?.toDouble(),
        loadAvg1: (m['loadAvg1'] as num?)?.toDouble(),
        allocatedCores: (m['allocatedCores'] as num?)?.toInt() ?? 0,
      );
}

class RamMetrics {
  final int totalMb;
  final int freeMb;

  /// RAM an integrated GPU shares out of the same pool (subtracted from CPU).
  final int integratedGpuMb;

  const RamMetrics({
    this.totalMb = 0,
    this.freeMb = 0,
    this.integratedGpuMb = 0,
  });

  int get usedMb => (totalMb - freeMb).clamp(0, totalMb);
  int get usableFreeMb => (freeMb - integratedGpuMb).clamp(0, freeMb);

  Map<String, dynamic> toMap() => {
        'totalMb': totalMb,
        'freeMb': freeMb,
        'usedMb': usedMb,
        'integratedGpuMb': integratedGpuMb,
      };

  factory RamMetrics.fromMap(Map<dynamic, dynamic> m) => RamMetrics(
        totalMb: (m['totalMb'] as num?)?.toInt() ?? 0,
        freeMb: (m['freeMb'] as num?)?.toInt() ?? 0,
        integratedGpuMb: (m['integratedGpuMb'] as num?)?.toInt() ?? 0,
      );
}

class GpuMetrics {
  final int index;
  final String name;
  final bool integrated;
  final int vramTotalMb;
  final int vramFreeMb;

  /// 0..100, null if unknown.
  final double? usagePct;
  final double? tempC;

  /// Memory read speed in GB/s (measured), null if unknown.
  final double? memorySpeedGbps;

  /// Whether this GPU is selected for inference. Mirrors LocalGpuDevice.
  final bool selected;

  const GpuMetrics({
    required this.index,
    required this.name,
    this.integrated = false,
    this.vramTotalMb = 0,
    this.vramFreeMb = 0,
    this.usagePct,
    this.tempC,
    this.memorySpeedGbps,
    this.selected = true,
  });

  int get vramUsedMb => (vramTotalMb - vramFreeMb).clamp(0, vramTotalMb);

  Map<String, dynamic> toMap() => {
        'index': index,
        'name': name,
        'integrated': integrated,
        'vramTotalMb': vramTotalMb,
        'vramFreeMb': vramFreeMb,
        'vramUsedMb': vramUsedMb,
        if (usagePct != null) 'usagePct': usagePct,
        if (tempC != null) 'tempC': tempC,
        if (memorySpeedGbps != null) 'memorySpeedGbps': memorySpeedGbps,
        'selected': selected,
      };

  factory GpuMetrics.fromMap(Map<dynamic, dynamic> m) => GpuMetrics(
        index: (m['index'] as num?)?.toInt() ?? 0,
        name: (m['name'] as String?) ?? 'GPU',
        integrated: m['integrated'] == true,
        vramTotalMb: (m['vramTotalMb'] as num?)?.toInt() ?? 0,
        vramFreeMb: (m['vramFreeMb'] as num?)?.toInt() ?? 0,
        usagePct: (m['usagePct'] as num?)?.toDouble(),
        tempC: (m['tempC'] as num?)?.toDouble(),
        memorySpeedGbps: (m['memorySpeedGbps'] as num?)?.toDouble(),
        selected: m['selected'] != false,
      );
}

class DiskMetrics {
  final String mount;
  final String? device;
  final int totalMb;
  final int freeMb;
  final double? readBps;
  final double? writeBps;

  /// 'local' | 'nas-smb' | 'nas-nfs' | 'nas' | 'unknown'
  final String kind;

  const DiskMetrics({
    required this.mount,
    this.device,
    this.totalMb = 0,
    this.freeMb = 0,
    this.readBps,
    this.writeBps,
    this.kind = 'local',
  });

  int get usedMb => (totalMb - freeMb).clamp(0, totalMb);

  Map<String, dynamic> toMap() => {
        'mount': mount,
        if (device != null) 'device': device,
        'totalMb': totalMb,
        'freeMb': freeMb,
        'usedMb': usedMb,
        if (readBps != null) 'readBps': readBps,
        if (writeBps != null) 'writeBps': writeBps,
        'kind': kind,
      };

  factory DiskMetrics.fromMap(Map<dynamic, dynamic> m) => DiskMetrics(
        mount: (m['mount'] as String?) ?? '/',
        device: m['device'] as String?,
        totalMb: (m['totalMb'] as num?)?.toInt() ?? 0,
        freeMb: (m['freeMb'] as num?)?.toInt() ?? 0,
        readBps: (m['readBps'] as num?)?.toDouble(),
        writeBps: (m['writeBps'] as num?)?.toDouble(),
        kind: (m['kind'] as String?) ?? 'local',
      );
}

class NetMetrics {
  final double? rxBps;
  final double? txBps;

  /// Negotiated link speed in Mbps, null if unknown.
  final int? linkSpeedMbps;

  const NetMetrics({this.rxBps, this.txBps, this.linkSpeedMbps});

  Map<String, dynamic> toMap() => {
        if (rxBps != null) 'rxBps': rxBps,
        if (txBps != null) 'txBps': txBps,
        if (linkSpeedMbps != null) 'linkSpeedMbps': linkSpeedMbps,
      };

  factory NetMetrics.fromMap(Map<dynamic, dynamic> m) => NetMetrics(
        rxBps: (m['rxBps'] as num?)?.toDouble(),
        txBps: (m['txBps'] as num?)?.toDouble(),
        linkSpeedMbps: (m['linkSpeedMbps'] as num?)?.toInt(),
      );
}

/// A full snapshot of one node. [capturedAtMs] is wall-clock at capture.
class NodeMetrics {
  final String nodeId;
  final String name;
  final NodeKind kind;
  final String? role; // master | worker | nas | client
  final int capturedAtMs;
  final int? uptimeMs;
  final String platform; // linux | windows | darwin | android | ios | ...

  final CpuMetrics cpu;
  final RamMetrics ram;
  final List<GpuMetrics> gpus;
  final List<DiskMetrics> disks;
  final NetMetrics net;

  /// Inference fields, filled from ClusterService/InferenceService.
  final bool modelLoaded;
  final String? modelName;
  final bool generating;
  final String? modelHost;
  final String? splitSummary;

  /// Convenience ids; the live lists live under /v1/tasks and /v1/locks.
  final int taskCount;
  final int lockCount;

  const NodeMetrics({
    required this.nodeId,
    required this.name,
    this.kind = NodeKind.unknown,
    this.role,
    required this.capturedAtMs,
    this.uptimeMs,
    this.platform = 'unknown',
    this.cpu = const CpuMetrics(),
    this.ram = const RamMetrics(),
    this.gpus = const [],
    this.disks = const [],
    this.net = const NetMetrics(),
    this.modelLoaded = false,
    this.modelName,
    this.generating = false,
    this.modelHost,
    this.splitSummary,
    this.taskCount = 0,
    this.lockCount = 0,
  });

  /// Total VRAM across GPUs + CPU RAM, in MB — what inference can draw on.
  int get totalMemoryMb =>
      ram.usableFreeMb +
      gpus.fold<int>(0, (a, g) => a + (g.integrated ? 0 : g.vramFreeMb));

  Map<String, dynamic> toMap() => {
        'nodeId': nodeId,
        'name': name,
        'kind': nodeKindToString(kind),
        if (role != null) 'role': role,
        'capturedAtMs': capturedAtMs,
        if (uptimeMs != null) 'uptimeMs': uptimeMs,
        'platform': platform,
        'cpu': cpu.toMap(),
        'ram': ram.toMap(),
        'gpus': [for (final g in gpus) g.toMap()],
        'disks': [for (final d in disks) d.toMap()],
        'net': net.toMap(),
        'modelLoaded': modelLoaded,
        if (modelName != null) 'modelName': modelName,
        'generating': generating,
        if (modelHost != null) 'modelHost': modelHost,
        if (splitSummary != null) 'splitSummary': splitSummary,
        'taskCount': taskCount,
        'lockCount': lockCount,
        'totalMemoryMb': totalMemoryMb,
      };

  factory NodeMetrics.fromMap(Map<dynamic, dynamic> m) => NodeMetrics(
        nodeId: (m['nodeId'] as String?) ?? '',
        name: (m['name'] as String?) ?? '',
        kind: nodeKindFromString(m['kind'] as String?),
        role: m['role'] as String?,
        capturedAtMs: (m['capturedAtMs'] as num?)?.toInt() ?? 0,
        uptimeMs: (m['uptimeMs'] as num?)?.toInt(),
        platform: (m['platform'] as String?) ?? 'unknown',
        cpu: m['cpu'] is Map
            ? CpuMetrics.fromMap(m['cpu'] as Map)
            : const CpuMetrics(),
        ram: m['ram'] is Map
            ? RamMetrics.fromMap(m['ram'] as Map)
            : const RamMetrics(),
        gpus: [
          for (final g in (m['gpus'] as List? ?? const []))
            if (g is Map) GpuMetrics.fromMap(g),
        ],
        disks: [
          for (final d in (m['disks'] as List? ?? const []))
            if (d is Map) DiskMetrics.fromMap(d),
        ],
        net: m['net'] is Map
            ? NetMetrics.fromMap(m['net'] as Map)
            : const NetMetrics(),
        modelLoaded: m['modelLoaded'] == true,
        modelName: m['modelName'] as String?,
        generating: m['generating'] == true,
        modelHost: m['modelHost'] as String?,
        splitSummary: m['splitSummary'] as String?,
        taskCount: (m['taskCount'] as num?)?.toInt() ?? 0,
        lockCount: (m['lockCount'] as num?)?.toInt() ?? 0,
      );
}
