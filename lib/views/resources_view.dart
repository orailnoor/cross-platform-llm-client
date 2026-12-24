/// "Ressourcen" dashboard: task-manager across all mesh devices + NAS,
/// live CPU/RAM/GPU/disk, what's running, and resource locks.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../core/ui.dart';
import '../models/node_metrics.dart';
import '../models/cluster_task.dart';
import '../models/resource_lock.dart';
import '../services/cluster_service.dart';
import '../services/inference_service.dart';
import '../services/mesh_service.dart';
import '../services/resources/metrics_collector.dart';
import '../services/shared_storage_service.dart';

class ResourcesView extends StatefulWidget {
  const ResourcesView({super.key});

  @override
  State<ResourcesView> createState() => _ResourcesViewState();
}

class _ResourcesViewState extends State<ResourcesView> {
  late final MeshClusterService mesh;
  late final ClusterService cluster;
  late final MetricsCollector _local;

  final _nodes = <NodeMetrics>[].obs;
  final _loading = false.obs;
  final _error = ''.obs;

  @override
  void initState() {
    super.initState();
    mesh = Get.find<MeshClusterService>();
    cluster = Get.find<ClusterService>();
    _local = MetricsCollector(
      nodeId: mesh.nodeId,
      name: mesh.nodeName,
      kind: Platform.isAndroid || Platform.isIOS ? NodeKind.phone : NodeKind.pc,
      role: mesh.selfIsMaster ? 'master' : 'worker',
    );
    _reload();
  }

  Future<void> _reload() async {
    _loading.value = true;
    _error.value = '';
    try {
      cluster.refreshLocalCpuDevice();
      await cluster.refreshLocalMetrics();
      await cluster.refreshLocalGpuDevices(benchmark: false);

      final results = <NodeMetrics>[];

      // ── local node ──────────────────────────────────────────────────
      final base = await _local.collect();
      final inference = Get.isRegistered<InferenceService>()
          ? Get.find<InferenceService>()
          : null;
      final cpu = cluster.localCpuDevice.value;
      final gpuList = [
        for (final g in cluster.localGpuDevices)
          GpuMetrics(
            index: g.index,
            name: g.name,
            integrated: g.isIntegrated,
            vramTotalMb: g.totalMemoryBytes ~/ (1024 * 1024),
            vramFreeMb: g.freeMemoryBytes ~/ (1024 * 1024),
            memorySpeedGbps: g.memorySpeedGbps,
            selected: g.selected,
          ),
      ];
      final local = NodeMetrics(
        nodeId: base.nodeId,
        name: base.name,
        kind: base.kind,
        role: base.role,
        capturedAtMs: base.capturedAtMs,
        uptimeMs: base.uptimeMs,
        platform: base.platform,
        cpu: base.cpu,
        ram: cpu == null || cpu.totalMemoryBytes <= 0
            ? base.ram
            : RamMetrics(
                totalMb: cpu.totalMemoryBytes ~/ (1024 * 1024),
                freeMb: cpu.usableMemoryBytes ~/ (1024 * 1024),
                integratedGpuMb: cpu.integratedGpuMemoryBytes ~/ (1024 * 1024),
              ),
        gpus: gpuList.isEmpty ? base.gpus : gpuList,
        disks: base.disks,
        net: base.net,
        modelLoaded: inference?.isModelLoaded.value ?? false,
        modelName: inference?.loadedModelName.value,
        generating: inference?.isGenerating.value ?? false,
        splitSummary: cluster.splitSummary,
        taskCount: mesh.tasksLocal().length,
        lockCount: mesh.lockStore.list().length,
      );
      results.add(local);

      // ── peers ───────────────────────────────────────────────────────
      for (final peer in mesh.nodes.where((n) => n.id != mesh.nodeId)) {
        final ep = peer.controlEndpoint;
        if (ep == null) continue;
        try {
          final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
          final req = await client.getUrl(Uri.http(ep, '/mesh/metrics'));
          final resp = await req.close();
          if (resp.statusCode == 200) {
            final body = await utf8.decoder.bind(resp).join();
            final map = jsonDecode(body) as Map;
            results.add(NodeMetrics.fromMap(map));
          } else {
            await resp.drain<void>();
          }
          client.close(force: true);
        } catch (_) {/* peer unreachable */}
      }

      _nodes.assignAll(results);
    } catch (e) {
      _error.value = '$e';
    } finally {
      _loading.value = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    return Scaffold(
      backgroundColor: t.bg,
      appBar: appScreenBar(context, title: 'Ressourcen', showBack: true, actions: [
        IconButton(icon: const Icon(Icons.refresh_rounded), onPressed: _reload),
      ]),
      body: Obx(() {
        final shared = Get.isRegistered<SharedStorageService>()
            ? Get.find<SharedStorageService>()
            : null;
        return ListView(
          padding: kPagePadding,
          children: [
            if (_loading.value) const LinearProgressIndicator(),
            if (_error.value.isNotEmpty)
              AppNotice(_error.value, icon: Icons.error_outline_rounded, color: t.orange),
            // ── global pool ───────────────────────────────────────────
            SectionHeader('Gesamt (${_nodes.length} Geräte)'),
            _summaryCard(t),
            const SizedBox(height: 16),
            // ── tasks ─────────────────────────────────────────────────
            SectionHeader('Läuft gerade'),
            _tasksCard(t),
            const SizedBox(height: 16),
            // ── locks ─────────────────────────────────────────────────
            SectionHeader('Ressourcen-Locks'),
            _locksCard(t),
            const SizedBox(height: 16),
            // ── shared storage ────────────────────────────────────────
            if (shared != null) ...[
              SectionHeader('Shared Storage'),
              _storageCard(t, shared),
              const SizedBox(height: 16),
            ],
            // ── per device ────────────────────────────────────────────
            SectionHeader('Pro Gerät'),
            for (final n in _nodes) ...[
              _nodeCard(t, n),
              const SizedBox(height: 12),
            ],
          ],
        );
      }),
    );
  }

  Widget _summaryCard(AppTokens t) {
    var ramTotal = 0, ramFree = 0, vramFree = 0, vramTotal = 0, diskTotal = 0, diskFree = 0, cores = 0;
    for (final n in _nodes) {
      ramTotal += n.ram.totalMb;
      ramFree += n.ram.usableFreeMb;
      cores += n.cpu.effectiveCores;
      for (final g in n.gpus.where((g) => !g.integrated)) {
        vramTotal += g.vramTotalMb;
        vramFree += g.vramFreeMb;
      }
      for (final d in n.disks) {
        diskTotal += d.totalMb;
        diskFree += d.freeMb;
      }
    }
    return _card(t, child: Wrap(spacing: 16, runSpacing: 8, children: [
      _stat('CPU-Kerne', '$cores'),
      _stat('RAM frei', '${_gb(ramFree)} / ${_gb(ramTotal)}'),
      _stat('VRAM frei', '${_gb(vramFree)} / ${_gb(vramTotal)}'),
      _stat('Disk frei', '${_gb(diskFree)} / ${_gb(diskTotal)}'),
    ]));
  }

  Widget _tasksCard(AppTokens t) {
    final tasks = <({String node, ClusterTask task})>[
      for (final t in mesh.tasksLocal()) (node: mesh.nodeName, task: t),
      for (final n in _nodes.where((n) => n.nodeId != mesh.nodeId && n.generating))
        (node: n.name, task: ClusterTask(taskId: 'inference', nodeId: n.nodeId, kind: TaskKind.inference, title: n.modelName ?? 'inference', startedAtMs: 0)),
    ];
    if (tasks.isEmpty) {
      return _card(t, child: Text('nichts aktiv', style: TextStyle(color: t.muted)));
    }
    return _card(t, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      for (final x in tasks)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: Row(children: [
            Icon(Icons.play_circle_outline_rounded, size: 16, color: t.orange),
            const SizedBox(width: 8),
            Expanded(child: Text('${x.node}: ${x.task.title}', style: TextStyle(color: t.text))),
            Text(x.task.kind.name, style: TextStyle(color: t.muted, fontSize: 12)),
          ]),
        ),
    ]));
  }

  Widget _locksCard(AppTokens t) {
    final locks = mesh.lockStore.list();
    if (locks.isEmpty) {
      return _card(t, child: Text('keine Locks', style: TextStyle(color: t.muted)));
    }
    return _card(t, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      for (final l in locks)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: Row(children: [
            Icon(l.mode == LockMode.exclusive ? Icons.lock_rounded : Icons.lock_open_rounded, size: 16, color: t.orange),
            const SizedBox(width: 8),
            Expanded(child: Text('${l.resource} ← ${l.holder.nodeId}', style: TextStyle(color: t.text))),
            Text(l.kind.name, style: TextStyle(color: t.muted, fontSize: 12)),
          ]),
        ),
    ]));
  }

  Widget _storageCard(AppTokens t, SharedStorageService shared) {
    return _card(t, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (shared.shares.isEmpty)
        Text('keine Shares eingebunden', style: TextStyle(color: t.muted))
      else
        for (final e in shared.shares.entries)
          Text('📁 ${e.key} → ${e.value}', style: TextStyle(color: t.text)),
      const SizedBox(height: 4),
      Text(
        'Port ${SharedStorageService.storagePort} · Range + Content-Hash + Multi-Source · NAS via SMB/NFS-Mount',
        style: TextStyle(color: t.muted, fontSize: 12),
      ),
    ]));
  }

  Widget _nodeCard(AppTokens t, NodeMetrics n) {
    return _card(t, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        Icon(n.kind == NodeKind.nas ? Icons.storage_rounded : Icons.devices_rounded, size: 18, color: t.orange),
        const SizedBox(width: 8),
        Expanded(child: Text(n.name.isEmpty ? n.nodeId : n.name,
            style: TextStyle(color: t.text, fontWeight: FontWeight.w600))),
        if (n.role != null) Text(n.role!, style: TextStyle(color: t.muted, fontSize: 12)),
        const SizedBox(width: 8),
        Text(n.kind.name, style: TextStyle(color: t.muted, fontSize: 12)),
      ]),
      const SizedBox(height: 8),
      Wrap(spacing: 16, runSpacing: 6, children: [
        _stat('CPU', n.cpu.usagePct == null ? '${n.cpu.effectiveCores} Kerne' : '${n.cpu.usagePct!.toStringAsFixed(0)}% · ${n.cpu.effectiveCores}'),
        _stat('RAM', '${_gb(n.ram.usableFreeMb)} frei / ${_gb(n.ram.totalMb)}'),
        _stat('Plattform', n.platform),
        if (n.modelLoaded) _stat('Modell', n.modelName ?? 'geladen'),
      ]),
      if (n.gpus.isNotEmpty) ...[
        const SizedBox(height: 6),
        for (final g in n.gpus)
          Text(
            'GPU ${g.index}: ${g.name}${g.integrated ? ' (iGPU)' : ''} · VRAM ${_gb(g.vramFreeMb)} frei / ${_gb(g.vramTotalMb)}'
            '${g.usagePct != null ? ' · ${g.usagePct!.toStringAsFixed(0)}%' : ''}${g.selected ? '' : ' · aus'}',
            style: TextStyle(color: t.muted, fontSize: 12),
          ),
      ],
      if (n.disks.isNotEmpty) ...[
        const SizedBox(height: 6),
        for (final d in (n.disks.toList()
              ..sort((a, b) => b.totalMb.compareTo(a.totalMb)))
            .take(6))
          Text('${d.kind} ${d.mount}: ${_gb(d.freeMb)} frei / ${_gb(d.totalMb)}',
              style: TextStyle(color: t.muted, fontSize: 12)),
      ],
    ]));
  }

  Widget _card(AppTokens t, {required Widget child}) => Container(
        width: double.infinity,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: t.surface,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: t.hairline),
        ),
        child: child,
      );

  Widget _stat(String label, String value) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: const TextStyle(fontSize: 11)),
          Text(value, style: const TextStyle(fontWeight: FontWeight.w600)),
        ],
      );

  static String _gb(int mb) {
    if (mb >= 1024) return '${(mb / 1024).toStringAsFixed(1)} GB';
    return '$mb MB';
  }
}
