import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:llama_flutter_android/llama_flutter_android.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../core/constants.dart';
import '../core/haptics.dart';
import '../core/platform_caps.dart';
import '../core/ui.dart';
import '../controllers/model_controller.dart';
import '../services/cluster_service.dart';
import '../services/device_info_native.dart';
import '../services/download_service.dart';
import '../services/inference_service.dart';
import '../services/lan_model_share_service.dart';
import '../services/mesh/mesh_logic.dart';
import '../services/mesh_service.dart';

/// Device mesh: all paired devices are equal nodes. One node is the master
/// (it hosts the model and stitches the model connections together) — chosen
/// automatically, changeable, and handed over on its own when it is lost.
/// Every node can send prompts; chats always reach whichever device hosts
/// the model.
class ClusterView extends StatefulWidget {
  const ClusterView({super.key});

  @override
  State<ClusterView> createState() => _ClusterViewState();
}

class _ClusterViewState extends State<ClusterView> {
  final ClusterService cluster = Get.find<ClusterService>();
  final TextEditingController _passcodeController = TextEditingController();
  late final MeshClusterService mesh;
  Timer? _wifiTimer;

  @override
  void initState() {
    super.initState();
    mesh = Get.find<MeshClusterService>();
    cluster.refreshWorkerStatus();
    cluster.refreshWifiAddress();
    cluster.refreshLocalCpuDevice();
    cluster.refreshLocalMetrics();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(cluster.refreshLocalGpuDevices());
    });
    // Pick up Wi-Fi being turned on while this screen is open.
    _wifiTimer = Timer.periodic(
        const Duration(seconds: 3), (_) => cluster.refreshWifiAddress());
  }

  @override
  void dispose() {
    _wifiTimer?.cancel();
    _passcodeController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    return Scaffold(
      backgroundColor: t.bg,
      appBar: appScreenBar(context, title: 'Device mesh', showBack: true),
      body: Obx(() {
        final on = mesh.clusterEnabled.value;
        return ListView(
          padding: kPagePadding,
          children: [
            const SizedBox(height: 8),
            AppSegmented<bool>(
              items: const [(false, 'Off'), (true, 'Connected')],
              selected: on,
              onChanged: (value) => value
                  ? mesh.enableCluster()
                  : mesh.disableCluster(),
            ),
            const SizedBox(height: 12),
            AppGroup(dividerIndent: 56, children: [
              AppRow(
                icon: Icons.sync_rounded,
                title: 'Autoconnect',
                subtitle: mesh.autoconnect.value
                    ? 'Nearby devices join the mesh automatically'
                    : 'Devices must be added manually',
                trailing: Switch.adaptive(
                  value: mesh.autoconnect.value,
                  onChanged: (value) => mesh.setAutoconnect(value),
                ),
              ),
              AppRow(
                icon: Icons.lock_rounded,
                title: 'Mesh passcode',
                subtitle: mesh.hasPasscode
                    ? 'Protected · only devices with the same passcode connect'
                    : 'Open · any device on the LAN can reach this mesh',
                trailing: TextButton(
                  onPressed: _editPasscode,
                  child: Text(mesh.hasPasscode ? 'Change' : 'Set'),
                ),
              ),
            ]),
            const SizedBox(height: 16),
            if (on && cluster.wifiAddress.value == null) ...[
              AppNotice(
                'Turn on Wi-Fi. All devices in the mesh must be reachable over '
                'the network (same Wi-Fi, or Tailscale).',
                icon: Icons.wifi_off_rounded,
                color: t.orange,
              ),
              const SizedBox(height: 16),
            ],
            const SizedBox(height: 16),
            // This PC's own hardware: always visible, independent of the
            // mesh being on or off.
            if (cluster.localGpuDevices.isNotEmpty ||
                cluster.localCpuDevice.value != null) ...[
              SectionHeader('Dieser PC · Geräte (eigene Worker)'),
              _thisPcDevicesCard(context),
              const SizedBox(height: 16),
            ],
            if (on) ...[
              _selfCard(context),
              const SizedBox(height: 16),
              if (cluster.split.length > 1) ...[
                _SplitCard(shares: cluster.split),
                const SizedBox(height: 16),
              ],
              _MeshSplitCard(mesh: mesh),
              _nodesSection(context),
              const SizedBox(height: 16),
              _hostedModelsSection(context),
              const SizedBox(height: 16),
              _networkCard(context),
              const SizedBox(height: 16),
              _pairingSection(context),
            ] else ...[
              AppNotice(
                'Pair devices once and they stay paired. The first device you '
                'pair from becomes the master and hosts the model; every '
                'device can send prompts, and if a device — even the master — '
                'is lost, the mesh reloads the model on the rest by itself.',
                icon: Icons.hub_outlined,
              ),
            ],
            if (on && Get.isRegistered<LanModelShareService>()) ...[
              const SizedBox(height: 16),
              _lanModelsSection(context, Get.find<LanModelShareService>()),
            ],
            const SizedBox(height: 24),
            SectionFootnote(
              'Devices communicate over the llama.cpp RPC link plus a small '
              'mesh control channel. Changes apply on the next model load; '
              'the mesh reloads models on its own when devices come or go.',
            ),
          ],
        );
      }),
    );
  }

  // ── This device ──────────────────────────────────────────────────────

  Widget _selfCard(BuildContext context) {
    final t = AppTokens.of(context);
    final policy = mesh.localPolicy.value;
    final role = mesh.selfIsMaster ? 'Master' : 'Node';
    final inference = Get.find<InferenceService>();
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(children: [
            Icon(
              mesh.selfIsMaster
                  ? Icons.dns_rounded
                  : Icons.smartphone_rounded,
              color: t.accent,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('${mesh.nodeName} (this device)',
                        style: t.bodyStrong),
                    Text(
                      '$role · ${_linkLabel(mesh.localLink.value)}'
                      '${cluster.worker.value.running ? ' · contributing' : ''}'
                      '${inference.isModelLoaded.value ? ' · hosting the model' : ''}',
                      style: t.caption,
                    ),
                  ]),
            ),
            StatusDot(t.green, size: 10),
          ]),
          if (policy.contribution == Contribution.none &&
              mesh.clusterEnabled.value) ...[
            const SizedBox(height: 10),
            Text(policy.reason, style: t.caption.copyWith(color: t.orange)),
          ],
          const SizedBox(height: 10),
          Text(
            'Auto mode: the mesh picks the master, moves it when a device is '
            'lost, and reloads the model over the remaining devices. You can '
            'pin a master below.',
            style: t.small,
          ),
        ],
      ),
    );
  }

  /// Sets or removes the shared mesh passcode. Devices that entered the
  /// same passcode find and authenticate each other automatically.
  Future<void> _editPasscode() async {
    _passcodeController.clear();
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Mesh passcode'),
        content: TextField(
          controller: _passcodeController,
          autofocus: true,
          obscureText: true,
          decoration: const InputDecoration(
            hintText: 'Shared passcode',
            helperText: 'Same passcode on every device. Protects the mesh '
                'API; it is not transport encryption.',
            helperMaxLines: 3,
          ),
          onSubmitted: (value) => Navigator.pop(ctx, value),
        ),
        actions: [
          if (mesh.hasPasscode)
            TextButton(
              onPressed: () => Navigator.pop(ctx, ''),
              child: const Text('Remove'),
            ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, _passcodeController.text),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (result == null) return;
    if (result.trim().isEmpty) {
      await mesh.clearPasscode();
      showToast('Passcode removed',
          'The mesh API is open to every device on the LAN.',
          tone: ToastTone.warning);
    } else {
      await mesh.setPasscode(result);
      showToast('Passcode saved',
          'Devices with the same passcode connect automatically.');
    }
  }

  // ── Nodes ────────────────────────────────────────────────────────────

  Widget _nodesSection(BuildContext context) {
    final t = AppTokens.of(context);
    final nodes = mesh.nodes.toList();
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SectionHeader('Devices (${nodes.length})'),
      AppGroup(dividerIndent: 56, children: [
        for (final node in nodes)
          AppRow(
            icon: node.id == mesh.nodeId
                ? Icons.computer_rounded
                : Icons.smartphone_rounded,
            title: node.isMaster ? '${node.name} · Master' : node.name,
            subtitle: [
              if (node.id != mesh.nodeId) _stateLabel(node.state),
              if (node.latencyMs != null) '${node.latencyMs} ms',
              _linkLabel(node.linkType),
              if (node.modelLoaded) 'hosts model',
              if (node.splitSummary != null) 'split: ${node.splitSummary}',
              if (node.systemModels.isNotEmpty)
                'offers ${node.systemModels.join(' + ')}',
              if (node.id != mesh.nodeId && node.rpcEndpoint != null)
                node.rpcEndpoint!,
            ].join(' · '),
            trailing: node.id == mesh.nodeId
                ? null
                : Icon(Icons.more_vert_rounded, color: t.muted),
            onTap: node.id == mesh.nodeId ? null : () => _nodeSheet(node),
          ),
      ]),
    ]);
  }

  /// Every model currently served anywhere in the mesh, including the
  /// platform system models phones and tablets offer. Visible from every
  /// device, not just the master.
  Widget _hostedModelsSection(BuildContext context) {
    final t = AppTokens.of(context);
    return Obx(() {
      final models = mesh.hostedModels;
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        SectionHeader('Hosted models (${models.length})'),
        AppGroup(dividerIndent: 56, children: [
          if (models.isEmpty)
            AppRow(
              icon: Icons.memory_rounded,
              title: 'No models hosted right now',
              subtitle: 'Load a model on any device in the mesh',
            )
          else
            for (final m in models)
              AppRow(
                icon: m.isSystem
                    ? Icons.auto_awesome_rounded
                    : Icons.memory_rounded,
                title: m.modelName,
                subtitle: [
                  m.nodeName,
                  if (m.isLocal) 'this device',
                  m.isSystem ? 'system model' : 'GGUF',
                  if (m.controlEndpoint != null) m.controlEndpoint!,
                ].join(' · '),
                trailing: m.isLocal
                    ? StatusDot(t.green, size: 10)
                    : Row(mainAxisSize: MainAxisSize.min, children: [
                        if (!m.isSystem) ...[
                          PillButton(
                            label: 'Join pool',
                            primary: true,
                            onPressed: () => _joinPool(m),
                          ),
                          const SizedBox(width: 6),
                        ],
                        PillButton(
                          label: 'Manage',
                          onPressed: () => _managePool(m),
                        ),
                      ]),
              ),
        ]),
      ]);
    });
  }

  /// Joins the pool that serves an already hosted model. When the weights
  /// fit into this device's free RAM next to the running app, a second copy
  /// is loaded (a replica that can take over); otherwise this device joins
  /// as an RPC worker and shares compute.
  Future<void> _joinPool(MeshHostedModel m) async {
    if (m.isImage) {
      showToast('Image models',
          'Image models join the pool through the image host automatically.',
          tone: ToastTone.warning);
      return;
    }
    double? sizeMb;
    try {
      final dir = await Get.find<DownloadService>().modelsDir;
      final file = File('$dir/${m.modelName}');
      if (await file.exists()) sizeMb = await file.length() / (1024 * 1024);
    } catch (_) {}
    double freeMb = 0;
    try {
      final info = await getDeviceInfo();
      freeMb = ((info['availableRamGB'] as num?) ?? 0) * 1024;
    } catch (_) {}

    // Weights + context/KV cache + headroom for the app itself.
    final fits = sizeMb != null && freeMb > 0 && sizeMb * 1.2 + 512 < freeMb;
    if (fits) {
      Haptics.selectionClick();
      try {
        await Get.find<ModelController>().loadModel(m.modelName);
        showToast('Pool joined: replica',
            '${m.modelName} is loaded here too and can take over.',
            tone: ToastTone.success);
      } catch (e) {
        showToast('Could not replicate', '$e', tone: ToastTone.error);
      }
      return;
    }
    if (cluster.worker.value.running) {
      showToast('Already in the pool',
          'This device already contributes as a worker.',
          tone: ToastTone.success);
      return;
    }
    Haptics.selectionClick();
    try {
      await cluster.startWorker();
      showToast('Pool joined: worker',
          sizeMb == null || freeMb == 0
              ? 'The model is not on this device; contributing compute instead.'
              : 'The model does not fit into RAM here; contributing compute instead.',
          tone: ToastTone.success);
    } catch (e) {
      showToast('Could not join the pool', '$e', tone: ToastTone.error);
    }
  }

  /// Overview of the devices serving one model, with the actions that apply
  /// to this device (leave the pool, unload a replica).
  Future<void> _managePool(MeshHostedModel m) async {
    final inference = Get.find<InferenceService>();
    final action = await showAppSheet<String>(
      context,
      title: 'Model pool',
      subtitle: m.modelName,
      builder: (ctx) => Obx(() {
        final t = AppTokens.of(ctx);
        final hosts = mesh.nodes
            .where((n) =>
                n.online && n.modelLoaded && (n.modelName ?? '') == m.modelName)
            .toList();
        final workerRunning = cluster.worker.value.running;
        final localReplica = inference.isModelLoaded.value &&
            inference.loadedModelName.value == m.modelName;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AppGroup(dividerIndent: 56, children: [
              if (hosts.isEmpty)
                AppRow(
                  icon: Icons.memory_rounded,
                  title: 'Nobody hosts it right now',
                  subtitle: 'The pool disbands when the last host leaves.',
                )
              else
                for (final h in hosts)
                  AppRow(
                    icon: h.id == mesh.nodeId
                        ? Icons.computer_rounded
                        : Icons.smartphone_rounded,
                    title: h.id == mesh.nodeId ? '${h.name} · this device' : h.name,
                    subtitle: [
                      'host',
                      if (h.splitSummary != null) 'split: ${h.splitSummary}',
                      if (h.rpcEndpoint != null) h.rpcEndpoint!,
                    ].join(' · '),
                    trailing: h.isMaster
                        ? Text('Master', style: t.caption)
                        : null,
                  ),
              AppRow(
                icon: Icons.settings_ethernet_rounded,
                title: 'This device',
                subtitle: workerRunning
                    ? 'contributing as worker'
                    : localReplica
                        ? 'hosting a replica'
                        : 'not in the pool',
                trailing: StatusDot(
                    workerRunning || localReplica ? t.green : t.muted,
                    size: 10),
              ),
            ]),
            const SizedBox(height: 16),
            if (workerRunning)
              TonalButton.destructive(ctx,
                  label: 'Leave pool (stop worker)',
                  onTap: () => Navigator.pop(ctx, 'leave'))
            else
              PrimaryButton(
                label: 'Join as worker',
                icon: Icons.hub_rounded,
                onPressed: () => Navigator.pop(ctx, 'join'),
              ),
            if (localReplica) ...[
              const SizedBox(height: 10),
              TonalButton.destructive(ctx,
                  label: 'Unload replica',
                  onTap: () => Navigator.pop(ctx, 'unload')),
            ],
          ],
        );
      }),
    );
    switch (action) {
      case 'join':
        await cluster.startWorker();
      case 'leave':
        await cluster.stopWorker();
      case 'unload':
        await Get.find<ModelController>().unloadModel();
    }
  }

  Future<void> _nodeSheet(MeshNodeInfo node) async {
    final action = await showAppSheet<String>(
      context,
      title: node.name,
      subtitle: [
        _stateLabel(node.state),
        if (node.latencyMs != null) '${node.latencyMs} ms',
        _linkLabel(node.linkType),
      ].join(' · '),
      builder: (ctx) => Obx(() {
        // Follow the live node view so a split that changes while the sheet
        // is open shows up here too.
        final live =
            mesh.nodes.firstWhereOrNull((n) => n.id == node.id) ?? node;
        final split = live.splitSummary;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (split != null) ...[
              AppNotice('Model split: $split', icon: Icons.memory_rounded),
              const SizedBox(height: 12),
            ],
            if (!live.isMaster)
              PrimaryButton(
                label: 'Make master',
                icon: Icons.dns_rounded,
                onPressed: () => Navigator.pop(ctx, 'master'),
              ),
            if (!live.isMaster) const SizedBox(height: 10),
            if (live.controlEndpoint != null) ...[
              TonalButton.neutral(
                ctx,
                label: 'Settings',
                onTap: () => Navigator.pop(ctx, 'settings'),
              ),
              const SizedBox(height: 10),
            ],
            if (live.modelLoaded && live.id != mesh.nodeId) ...[
              TonalButton.destructive(
                ctx,
                label: 'Unload model',
                onTap: () => Navigator.pop(ctx, 'unload'),
              ),
              const SizedBox(height: 10),
            ],
            TonalButton.neutral(
              ctx,
              label: 'Remove device',
              onTap: () => Navigator.pop(ctx, 'remove'),
            ),
          ],
        );
      }),
    );
    if (action == 'master') {
      await mesh.setPreferredMaster(node.id);
      if (mounted) {
        showToast('Master set',
            '${node.name} hosts the model for the whole mesh.',
            tone: ToastTone.success);
      }
    } else if (action == 'settings') {
      await _openRemoteSettings(node);
    } else if (action == 'unload') {
      if (!mounted) return;
      final host =
          mesh.nodes.firstWhereOrNull((n) => n.id == node.id) ?? node;
      final ok = await confirmSheet(
        context,
        title: 'Unload model?',
        message: '${host.name} stops hosting ${host.modelName ?? 'its model'}. '
            'Chats fall back to another device if one can serve them.',
        confirmLabel: 'Unload',
        destructive: true,
      );
      if (!ok) return;
      try {
        await mesh.unloadRemote(nodeId: host.id, modelName: host.modelName);
        showToast('Model unloaded', '${host.name} no longer hosts a model.',
            tone: ToastTone.success);
      } catch (e) {
        showToast('Could not unload on ${host.name}', '$e',
            tone: ToastTone.error, duration: const Duration(seconds: 6));
      }
    } else if (action == 'remove') {
      final w = cluster.workers
          .firstWhereOrNull((w) => '${w.host}:${w.port}' == node.rpcEndpoint);
      if (w != null) await cluster.remove(w);
      await mesh.forgetPeer(node);
    }
  }

  /// Reads and changes the settings of another mesh device over its control
  /// plane. The peer exposes only the whitelist from MeshLogic.remoteSettings.
  Future<void> _openRemoteSettings(MeshNodeInfo node) async {
    final endpoint = node.controlEndpoint;
    if (endpoint == null) return;
    await showAppSheet<void>(
      context,
      title: '${node.name} settings',
      subtitle: 'Changes apply on that device immediately · $endpoint',
      builder: (_) =>
          _RemoteSettingsSheet(mesh: mesh, node: node, endpoint: endpoint),
    );
  }

  // ── Network analysis ─────────────────────────────────────────────────

  Widget _networkCard(BuildContext context) {
    final t = AppTokens.of(context);
    final events = mesh.recentEvents(limit: 12);
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(children: [
            Icon(Icons.monitor_heart_outlined, color: t.accent),
            const SizedBox(width: 10),
            Expanded(
                child: Text('Network analysis', style: t.bodyStrong)),
            Text(_linkLabel(mesh.localLink.value), style: t.caption),
          ]),
          const SizedBox(height: 10),
          if (events.isEmpty)
            Text('No network events yet.', style: t.caption)
          else
            for (final e in events)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Row(children: [
                  StatusDot(_eventColor(t, e.kind), size: 8),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(e.message, style: t.caption, maxLines: 2),
                  ),
                  Text(_timeOf(e.tsMs), style: t.small),
                ]),
              ),
        ],
      ),
    );
  }

  Color _eventColor(AppTokens t, String kind) => switch (kind) {
        'online' || 'paired' || 'master' || 'rebalance' => t.green,
        'offline' || 'error' => t.red,
        _ => t.muted,
      };

  String _timeOf(int tsMs) {
    final dt = DateTime.fromMillisecondsSinceEpoch(tsMs);
    return '${dt.hour.toString().padLeft(2, '0')}:'
        '${dt.minute.toString().padLeft(2, '0')}:'
        '${dt.second.toString().padLeft(2, '0')}';
  }

  // ── Pairing ──────────────────────────────────────────────────────────

  Widget _pairingSection(BuildContext context) {
    final t = AppTokens.of(context);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SectionHeader('Pair a device'),
      // mobile_scanner has no camera implementation on Linux/Windows: the
      // code is entered as text or IP there instead.
      if (PlatformCaps.canScanQr(PlatformCaps.current))
        PrimaryButton(
          label: 'Scan a device\'s QR code',
          icon: Icons.qr_code_scanner_rounded,
          onPressed: _scanQr,
        )
      else
        Text(
          'QR scanning needs a camera app (Android, iOS, macOS, web). '
          'Enter the device\'s IP address instead.',
          style: t.caption,
        ),
      const SizedBox(height: 10),
      Row(children: [
        PillButton(
          label: cluster.isScanning.value ? 'Searching…' : 'Find nearby',
          icon: Icons.wifi_find_rounded,
          onPressed: cluster.isScanning.value ? null : cluster.scanNearby,
        ),
        const SizedBox(width: 10),
        PillButton(
          label: 'Enter IP',
          icon: Icons.keyboard_rounded,
          onPressed: () => _enterIp(context),
        ),
      ]),
      const SizedBox(height: 12),
      AppGroup(dividerIndent: 60, children: [
        AppRow(
          icon: Icons.wifi_tethering_rounded,
          title: 'Auto-Connect',
          subtitle: 'Reconnect and pair devices without a QR code',
          trailing: Switch(
            value: cluster.autoConnect.value,
            onChanged: (v) => cluster.setAutoConnect(v),
          ),
        ),
        AppRow(
          icon: Icons.dns_rounded,
          title: 'Fixed addresses',
          subtitle: cluster.autoEndpoints.isEmpty
              ? 'None – tap to add e.g. 192.168.1.93:50052'
              : cluster.autoEndpoints.join(', '),
          onTap: () => _editAutoEndpoints(context),
        ),
      ]),
      if (cluster.found.isNotEmpty) ...[
        const SizedBox(height: 12),
        AppGroup(dividerIndent: 60, children: [
          for (final w in cluster.found)
            AppRow(
              icon: Icons.smartphone_rounded,
              title: w.model ?? w.name,
              subtitle: w.endpoint,
              trailing: PillButton(
                label: 'Add',
                primary: true,
                onPressed: () => _report(cluster.addFound(w)),
              ),
            ),
        ]),
      ],
      const SizedBox(height: 12),
      // The old worker view: this device's own QR code, so another device
      // (usually the first-paired master) can pair it.
      _ownQrCard(context),
    ]);
  }

  /// This PC's hardware, shown as separate worker devices: every GPU, the
  /// integrated GPU (its memory is system RAM) and the CPU with a
  /// configurable core count.
  Widget _thisPcDevicesCard(BuildContext context) {
    final t = AppTokens.of(context);
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Jedes Gerät zählt als eigener Worker: dedizierte GPU, zweite '
            'GPU, integrierte Grafik und CPU werden getrennt geführt. '
            'Aktiviere mehrere Geräte, um ein Modell auf alle zu verteilen.',
            style: t.caption,
          ),
          const SizedBox(height: 8),
          Row(children: [
            PillButton(
              label: 'Nur schnellste',
              icon: Icons.speed_rounded,
              onPressed: cluster.autoSelectLocalGpus,
            ),
            const SizedBox(width: 8),
            PillButton(
              label: 'Alle',
              icon: Icons.select_all_rounded,
              onPressed: cluster.selectAllLocalGpus,
            ),
          ]),
          const SizedBox(height: 4),
          for (final gpu in cluster.localGpuDevices)
            CheckboxListTile(
              value: gpu.selected,
              onChanged: (value) =>
                  cluster.setLocalGpuSelected(gpu.index, value ?? false),
              contentPadding: EdgeInsets.zero,
              secondary: Icon(gpu.isIntegrated
                  ? Icons.developer_board_rounded
                  : Icons.videogame_asset_rounded),
              title: Text(gpu.isIntegrated
                  ? '${gpu.name} · integrierte Grafik'
                  : gpu.name),
              subtitle: Text(
                [
                  '${_gb(gpu.freeMemoryBytes / (1024 * 1024))} frei von '
                  '${_gb(gpu.totalMemoryBytes / (1024 * 1024))}'
                  ' · ${gpu.totalMemoryBytes > 0 ? ((1 - gpu.freeMemoryBytes / gpu.totalMemoryBytes) * 100).round() : 0}% belegt',
                  if (gpu.memorySpeedGbps > 0)
                    '${gpu.memorySpeedGbps.toStringAsFixed(1)} GB/s',
                  if (gpu.memoryCheckSpeedGbps > 0)
                    'Check ${gpu.memoryCheckSpeedGbps.toStringAsFixed(1)} GB/s',
                  if (gpu.memoryError) 'Speicherfehler',
                  if (gpu.isIntegrated) 'nutzt System-RAM',
                ].join(' · '),
              ),
            ),
          if (cluster.localCpuDevice.value != null) ...[
            const Divider(height: 24),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.memory_rounded),
              title: Text('CPU · ${cluster.localCpuDevice.value!.name}'),
              subtitle: Text(
                [
                  'System-RAM gesamt: '
                      '${_gb(cluster.localCpuDevice.value!.totalMemoryBytes / (1024 * 1024))}',
                  if (cluster.localCpuDevice.value!.integratedGpuMemoryBytes >
                      0)
                    'davon integrierte Grafik: '
                        '${_gb(cluster.localCpuDevice.value!.integratedGpuMemoryBytes / (1024 * 1024))} (abgezogen)',
                  '${_gb(cluster.localCpuDevice.value!.usableMemoryBytes / (1024 * 1024))} für die CPU frei'
                      ' · '
                      '${cluster.localCpuDevice.value!.effectiveCores} von '
                      '${cluster.localCpuDevice.value!.logicalCores} Kernen'
                      ' · '
                      '${cluster.localCpuDevice.value!.computeTops.toStringAsFixed(3)} TOPS',
                ].join('\n'),
              ),
            ),
            Row(children: [
              SizedBox(
                width: 110,
                child: Text(
                  'CPU-Kerne: '
                      '${cluster.localCpuDevice.value!.effectiveCores} / '
                      '${cluster.localCpuDevice.value!.logicalCores}',
                  style: t.caption,
                ),
              ),
              Expanded(
                child: Slider(
                  value: cluster.localCpuDevice.value!.effectiveCores
                      .clamp(1, cluster.localCpuDevice.value!.logicalCores)
                      .toDouble(),
                  min: 1,
                  max: cluster.localCpuDevice.value!.logicalCores.toDouble(),
                  divisions: cluster.localCpuDevice.value!.logicalCores > 1
                      ? cluster.localCpuDevice.value!.logicalCores - 1
                      : null,
                  label:
                      '${cluster.localCpuDevice.value!.effectiveCores} Kerne',
                  onChanged: (value) =>
                      cluster.setCpuThreads(value.round(), manual: true),
                ),
              ),
            ]),
          ],
        ],
      ),
    );
  }

  Widget _ownQrCard(BuildContext context) {
    final t = AppTokens.of(context);
    final qr = cluster.workerQrData;
    final running = cluster.worker.value.running;
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('This device\'s code', style: t.bodyStrong),
          const SizedBox(height: 4),
          Text(
            running && qr != null
                ? 'Scan this from another device to pair it here.'
                : 'Start contributing (pair with any mesh) to show a code. '
                    'Open the mesh on this device, then pair from the other '
                    'device.',
            style: t.caption,
          ),
          if (running && qr != null) ...[
            const SizedBox(height: 12),
            Center(
              child: Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(16),
                ),
                child: QrImageView(
                    data: qr, size: 180, padding: EdgeInsets.zero),
              ),
            ),
            const SizedBox(height: 8),
            Center(
                child: Text('Ready · ${cluster.wifiAddress.value}',
                    style: t.caption)),
          ],
        ],
      ),
    );
  }

  Future<void> _scanQr() async {
    if (!PlatformCaps.canScanQr(PlatformCaps.current)) return;
    final code = await Get.to<String>(() => const _QrScanPage());
    if (code != null) await _report(cluster.addFromQr(code));
  }

  Future<void> _enterIp(BuildContext context) async {
    final input = await showAppSheet<String>(
      context,
      title: 'Enter device IP',
      subtitle: 'Shown under the other device\'s QR code',
      builder: (_) => const _WorkerIpEntrySheet(),
    );
    if (input != null) await _report(cluster.addManual(input));
  }

  Future<void> _editAutoEndpoints(BuildContext context) async {
    final input = await showAppSheet<String>(
      context,
      title: 'Fixed addresses',
      subtitle: 'Comma-separated, tried automatically on start',
      builder: (_) =>
          _AutoEndpointsSheet(initial: cluster.autoEndpoints.join(', ')),
    );
    if (input == null) return;
    await cluster.setAutoEndpoints(input
        .split(',')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList());
  }

  Future<void> _report(Future<String?> adding) async {
    final error = await adding;
    if (error != null) {
      showToast('Couldn\'t add device', error, tone: ToastTone.error);
    } else {
      showToast('Device paired',
          'It stays paired and joins the model on the next load.',
          tone: ToastTone.success);
    }
  }

  String _stateLabel(NodeState state) => switch (state) {
        NodeState.online => 'online',
        NodeState.offline => 'offline',
        NodeState.unknown => 'looking…',
      };

  String _linkLabel(LinkType t) => switch (t) {
        LinkType.ethernet => 'Ethernet',
        LinkType.wifi => 'Wi-Fi',
        LinkType.tailscale => 'Tailscale',
        LinkType.tailscaleMobile => 'Tailscale · mobile data',
        LinkType.cellular => 'Mobile data',
        LinkType.unknown => 'unknown link',
      };

  Widget _lanModelsSection(BuildContext context, LanModelShareService sharing) {
    final t = AppTokens.of(context);
    return Obx(() {
      // One row per model, however many devices share it: they are sources
      // for the same file, not separate downloads.
      final byModel = <String, List<LanModelPeer>>{};
      for (final peer in sharing.peers) {
        for (final model in peer.models) {
          (byModel[model] ??= []).add(peer);
        }
      }
      final remoteModels = byModel.keys.toList()..sort();
      return AppCard(
        child:
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            Icon(Icons.lan_outlined, color: t.accent),
            const SizedBox(width: 10),
            Expanded(child: Text('Models on LAN', style: t.bodyStrong)),
            PillButton(
              label: sharing.isScanning.value ? 'Searching…' : 'Find',
              icon: Icons.search_rounded,
              onPressed: sharing.isScanning.value ? null : sharing.scan,
            ),
          ]),
          const SizedBox(height: 6),
          Text(
            remoteModels.isEmpty
                ? 'Find model files shared by another PrivateLM device on this Wi-Fi.'
                : '${remoteModels.length} model(s) available nearby.',
            style: t.caption,
          ),
          if (remoteModels.isNotEmpty) ...[
            const SizedBox(height: 10),
            for (final model in remoteModels)
              ListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: Text(model),
                subtitle: Text(
                    byModel[model]!.map((p) => p.name).join(' · ')),
                trailing: sharing.activeTransfers[model] == null
                    ? PillButton(
                        label: 'Copy',
                        primary: true,
                        onPressed: () async {
                          final error = await sharing.downloadMulti(
                              model, byModel[model]!);
                          if (error != null) {
                            showToast('Model share failed', error,
                                tone: ToastTone.error);
                          } else {
                            showToast('Model copied', model,
                                tone: ToastTone.success);
                          }
                        },
                      )
                    : SizedBox(
                        width: 110,
                        child: Obx(() {
                          final transfer = sharing.activeTransfers[model];
                          if (transfer == null) return const SizedBox.shrink();
                          return Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              LinearProgressIndicator(
                                  value: transfer.totalBytes.value > 0
                                      ? transfer.progress
                                      : null),
                              const SizedBox(height: 2),
                              Text(
                                '${transfer.totalBytes.value > 0 ? '${(transfer.progress * 100).round()}% · ' : ''}'
                                '${transfer.status.value} · '
                                '${(transfer.bytesPerSecond.value / 1024 / 1024).toStringAsFixed(1)} MB/s',
                                style: t.caption,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ],
                          );
                        }),
                      ),
              ),
          ],
        ]),
      );
    });
  }
}

class _WorkerIpEntrySheet extends StatefulWidget {
  const _WorkerIpEntrySheet();

  @override
  State<_WorkerIpEntrySheet> createState() => _WorkerIpEntrySheetState();
}

class _WorkerIpEntrySheetState extends State<_WorkerIpEntrySheet> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() => Navigator.of(context).pop(_controller.text);

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          controller: _controller,
          autofocus: true,
          keyboardType: TextInputType.url,
          decoration: appInputDecoration(context,
              hint: '192.168.1.20:${LlamaCluster.defaultPort}'),
          onSubmitted: (_) => _submit(),
        ),
        const SizedBox(height: 16),
        PrimaryButton(label: 'Add', onPressed: _submit),
      ],
    );
  }
}

class _AutoEndpointsSheet extends StatefulWidget {
  final String initial;
  const _AutoEndpointsSheet({required this.initial});

  @override
  State<_AutoEndpointsSheet> createState() => _AutoEndpointsSheetState();
}

class _AutoEndpointsSheetState extends State<_AutoEndpointsSheet> {
  late final _controller = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() => Navigator.of(context).pop(_controller.text);

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          controller: _controller,
          autofocus: true,
          keyboardType: TextInputType.url,
          decoration: appInputDecoration(context,
              hint: '192.168.1.93:50052, 192.168.1.20:50052'),
          onSubmitted: (_) => _submit(),
        ),
        const SizedBox(height: 16),
        PrimaryButton(label: 'Save', onPressed: _submit),
      ],
    );
  }
}

String _gb(num mb) => '${(mb / 1024).toStringAsFixed(1)} GB';

/// How the loaded model is spread across devices: a stacked bar and legend.
class _SplitCard extends StatelessWidget {
  final List<ClusterShare> shares;
  const _SplitCard({required this.shares});

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    final colors = [
      t.accent,
      t.green,
      t.orange,
      const Color(0xFFAF52DE),
      t.red
    ];
    final total = shares.fold<double>(0, (a, s) => a + s.mb);
    return AppCard(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('Loaded model', style: t.bodyStrong),
        const SizedBox(height: 2),
        Text('Running on ${shares.length} devices · ${_gb(total)}',
            style: t.caption),
        const SizedBox(height: 14),
        ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: SizedBox(
            height: 12,
            child: Row(children: [
              for (var i = 0; i < shares.length; i++)
                Expanded(
                  flex: (shares[i].mb / total * 1000).round().clamp(1, 1000),
                  child: Container(
                    margin:
                        EdgeInsets.only(right: i == shares.length - 1 ? 0 : 2),
                    color: colors[i % colors.length],
                  ),
                ),
            ]),
          ),
        ),
        const SizedBox(height: 14),
        for (var i = 0; i < shares.length; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(children: [
              StatusDot(colors[i % colors.length], size: 10),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  shares[i].isThisPhone
                      ? '${shares[i].name} (this device)'
                      : shares[i].name,
                  style: t.body,
                ),
              ),
              Text('${(shares[i].mb / total * 100).round()}%',
                  style: t.bodyStrong),
              const SizedBox(width: 10),
              SizedBox(
                width: 58,
                child: Text(_gb(shares[i].mb),
                    textAlign: TextAlign.right, style: t.caption),
              ),
            ]),
          ),
      ]),
    );
  }
}

/// The split as reported by the other devices. Without it a worker only sees
/// the model as "hosted" somewhere and has no idea which devices carry how
/// much of it.
class _MeshSplitCard extends StatelessWidget {
  final MeshClusterService mesh;
  const _MeshSplitCard({required this.mesh});

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    final nodes = [
      for (final n in mesh.nodes)
        if (n.id != mesh.nodeId && (n.splitSummary ?? '').isNotEmpty) n,
    ];
    if (nodes.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: AppCard(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('Model split in the mesh', style: t.bodyStrong),
          const SizedBox(height: 8),
          for (final n in nodes)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(children: [
                StatusDot(t.accent, size: 8),
                const SizedBox(width: 8),
                Expanded(child: Text(n.splitSummary!, style: t.caption)),
                const SizedBox(width: 8),
                Text(n.name, style: t.small),
              ]),
            ),
        ]),
      ),
    );
  }
}

/// Full-screen camera that returns the first QR code it reads.
class _QrScanPage extends StatefulWidget {
  const _QrScanPage();

  @override
  State<_QrScanPage> createState() => _QrScanPageState();
}

class _QrScanPageState extends State<_QrScanPage> {
  final MobileScannerController _controller =
      MobileScannerController(formats: const [BarcodeFormat.qrCode]);
  bool _done = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _onDetect(BarcodeCapture capture) {
    if (_done) return;
    final value = capture.barcodes
        .map((b) => b.rawValue ?? '')
        .firstWhere((v) => v.isNotEmpty, orElse: () => '');
    if (value.isEmpty) return;
    _done = true;
    Get.back(result: value);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text('Scan device QR code'),
      ),
      body: Stack(children: [
        MobileScanner(controller: _controller, onDetect: _onDetect),
        Center(
          child: Container(
            width: 240,
            height: 240,
            decoration: BoxDecoration(
              border: Border.all(color: Colors.white, width: 2),
              borderRadius: BorderRadius.circular(20),
            ),
          ),
        ),
        const Positioned(
          left: 24,
          right: 24,
          bottom: 48,
          child: Text(
            'Point at the QR code on the other device',
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.white, fontSize: 15),
          ),
        ),
      ]),
    );
  }
}

/// Bottom sheet that reads and edits the whitelisted settings of another mesh
/// device. Changes are shown optimistically, sent in order, and reverted with
/// a toast when the peer rejects them (the peer also answers 409 while it is
/// generating or busy applying another patch).
class _RemoteSettingsSheet extends StatefulWidget {
  final MeshClusterService mesh;
  final MeshNodeInfo node;
  final String endpoint;

  const _RemoteSettingsSheet(
      {required this.mesh, required this.node, required this.endpoint});

  @override
  State<_RemoteSettingsSheet> createState() => _RemoteSettingsSheetState();
}

class _RemoteSettingsSheetState extends State<_RemoteSettingsSheet> {
  Map<String, dynamic>? _settings;
  Map<String, dynamic> _limits = const {};
  final Map<String, dynamic> _drafts = {};
  bool _loading = true;
  bool? _peerHasPasscode;
  String? _error;
  Future<void> _queue = Future.value();
  late final TextEditingController _promptController;
  late final TextEditingController _stopController;
  bool _seeded = false;

  MeshClusterService get _mesh => widget.mesh;
  String get _endpoint => widget.endpoint;

  @override
  void initState() {
    super.initState();
    _promptController = TextEditingController();
    _stopController = TextEditingController();
    unawaited(_load());
  }

  @override
  void dispose() {
    _promptController.dispose();
    _stopController.dispose();
    super.dispose();
  }

  static Map<String, dynamic> _asMap(Object? value) => value is Map
      ? Map<String, dynamic>.from(value)
      : <String, dynamic>{};

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    final answer = await _mesh.getRemoteSettings(_endpoint);
    if (!mounted) return;
    setState(() {
      _loading = false;
      if (answer == null) {
        _error = 'No answer from ${widget.node.name}. It may be offline, or '
            'it runs an older PrivateLM without remote settings.';
        return;
      }
      if (answer['unauthorized'] == true) {
        _error = 'Passcode mismatch: ${widget.node.name} and this device must '
            'use the same mesh passcode.';
        return;
      }
      _settings = _asMap(answer['settings']);
      _limits = _asMap(answer['limits']);
      _peerHasPasscode = answer.containsKey('hasPasscode')
          ? answer['hasPasscode'] == true
          : null;
      if (!_seeded) {
        _seeded = true;
        _promptController.text = '${_settings!['globalSystemPrompt'] ?? ''}';
        _stopController.text = _stopText();
      }
    });
  }

  String _stopText() {
    final raw = _settings?['stopSequences'];
    return raw is List ? raw.join('\n') : '';
  }

  List<int> _steps(String key, List<int> fallback) {
    final raw = _limits[key];
    if (raw is! List) return fallback;
    final out = [
      for (final v in raw)
        if (v is num) v.toInt()
    ];
    return out.isEmpty ? fallback : out;
  }

  int _stepIndex(List<int> steps, int value) {
    var best = 0;
    for (var i = 1; i < steps.length; i++) {
      if ((steps[i] - value).abs() < (steps[best] - value).abs()) best = i;
    }
    return best;
  }

  /// Shows [value] right away, then applies it on the peer. A failed change is
  /// replaced by the peer's fresh snapshot (or the old value) and a toast.
  void _apply(String setting, Object? value) {
    final settings = _settings;
    if (settings == null || settings[setting] == value) return;
    final previous = settings[setting];
    setState(() => settings[setting] = value);
    _queue = _queue.then((_) async {
      try {
        final answer =
            await _mesh.applyRemoteSettings(_endpoint, {setting: value});
        if (!mounted) return;
        final fresh = _asMap(answer['settings']);
        final ok = answer['ok'] == true;
        setState(() {
          if (fresh.isNotEmpty) {
            _settings = fresh;
          } else if (!ok && _settings != null) {
            _settings![setting] = previous;
          }
        });
        if (!ok) {
          final errors = _asMap(answer['errors']);
          final message = errors[setting]?.toString() ??
              answer['error']?.toString() ??
              'The other device rejected the change.';
          showToast('Not applied', message, tone: ToastTone.error);
        }
      } catch (_) {
        // Keep the queue alive: one failed round must not block later ones.
      }
    });
  }

  // ── Rows ──────────────────────────────────────────────────────────────

  Widget _switchRow(String setting, String title, String subtitle,
          IconData icon) =>
      AppRow(
        icon: icon,
        title: title,
        subtitle: subtitle,
        trailing: Switch.adaptive(
          value: _settings?[setting] == true,
          onChanged: (value) => _apply(setting, value),
        ),
      );

  Widget _sliderRow({
    required String setting,
    required String title,
    required double value,
    required double min,
    required double max,
    required int? divisions,
    required String Function(double) format,
    Object Function(double)? toValue,
    String? caption,
  }) {
    final t = AppTokens.of(context);
    final shown = value.clamp(min, max);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(child: Text(title, style: t.body)),
          Text(format(shown), style: t.body.copyWith(color: t.muted)),
        ]),
        Slider(
          value: shown,
          min: min,
          max: max,
          divisions: divisions,
          onChanged: (v) => setState(() => _drafts[setting] = v),
          onChangeEnd: (v) {
            setState(() => _drafts.remove(setting));
            _apply(setting, toValue == null ? v : toValue(v));
          },
        ),
        if (caption != null) Text(caption, style: t.small),
      ]),
    );
  }

  Widget _stepSlider({
    required String setting,
    required String title,
    required List<int> steps,
    String? caption,
  }) {
    final current = (_settings?[setting] as num?)?.toInt() ?? steps.first;
    final draft = (_drafts[setting] as num?)?.toDouble();
    return _sliderRow(
      setting: setting,
      title: title,
      value: draft ?? _stepIndex(steps, current).toDouble(),
      min: 0,
      max: (steps.length - 1).toDouble(),
      divisions: steps.length > 1 ? steps.length - 1 : null,
      format: (v) => AppConstants.formatContextTokens(
          steps[v.round().clamp(0, steps.length - 1)]),
      toValue: (v) => steps[v.round().clamp(0, steps.length - 1)],
      caption: caption,
    );
  }

  Widget _segmentedTile<T>({
    required String setting,
    required String title,
    required List<(T, String)> items,
    String? caption,
  }) {
    final t = AppTokens.of(context);
    final current = _settings?[setting];
    var selected = items.first.$1;
    for (final item in items) {
      if (item.$1 == current) selected = item.$1;
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(title, style: t.body),
        const SizedBox(height: 8),
        AppSegmented<T>(
          items: items,
          selected: selected,
          onChanged: (value) => _apply(setting, value),
        ),
        if (caption != null) ...[
          const SizedBox(height: 6),
          Text(caption, style: t.small),
        ],
      ]),
    );
  }

  Widget _textRow({
    required String setting,
    required String title,
    required TextEditingController controller,
    int maxLines = 3,
    String? hint,
    Object? Function(String text)? fromText,
  }) {
    final t = AppTokens.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(child: Text(title, style: t.body)),
          PillButton(
            label: 'Apply',
            onPressed: () => _apply(
                setting,
                fromText == null
                    ? controller.text.trim()
                    : fromText(controller.text)),
          ),
        ]),
        const SizedBox(height: 8),
        TextField(
          controller: controller,
          minLines: 1,
          maxLines: maxLines,
          decoration: appInputDecoration(context, hint: hint),
        ),
      ]),
    );
  }

  Widget _inferenceModeRow() {
    final current = '${_settings?['inferenceMode'] ?? 'local'}';
    const modes = ['local', 'mesh', 'system', 'cloud'];
    return _segmentedTile<String>(
      setting: 'inferenceMode',
      title: 'Inference mode',
      items: [
        for (final mode in modes)
          (mode, mode[0].toUpperCase() + mode.substring(1)),
        if (!modes.contains(current)) (current, current),
      ],
      caption: 'Changing this while the model is generating is refused.',
    );
  }

  Widget _liteRtModeTile() {
    final current = '${_settings?['litertPerformanceMode'] ?? 'auto_fast'}';
    const modes = ['auto_fast', 'gpu_fast', 'cpu_safe'];
    return _segmentedTile<String>(
      setting: 'litertPerformanceMode',
      title: 'LiteRT performance',
      items: [
        for (final mode in modes)
          (
            mode,
            mode == 'auto_fast'
                ? 'Auto'
                : mode == 'gpu_fast'
                    ? 'GPU'
                    : 'CPU'
          ),
        if (!modes.contains(current)) (current, current),
      ],
    );
  }

  Widget _imageSizeRow() {
    final t = AppTokens.of(context);
    final size = (_settings?['imageGenSize'] as num?)?.toInt() ?? 0;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('Image size', style: t.body),
        const SizedBox(height: 8),
        AppChips<int>(
          items: const [
            (0, 'Auto'),
            (256, '256'),
            (320, '320'),
            (384, '384'),
            (512, '512'),
          ],
          selected: size,
          onSelected: (value) => _apply('imageGenSize', value),
        ),
      ]),
    );
  }

  Widget _preferredMasterRow() {
    final id = '${_settings?['mesh.preferredMaster'] ?? ''}';
    return AppRow(
      icon: Icons.push_pin_outlined,
      title: 'Preferred master',
      subtitle: id.isEmpty ? 'Automatic (elected)' : id,
      trailing: id.isEmpty
          ? null
          : TextButton(
              onPressed: () => _apply('mesh.preferredMaster', ''),
              child: const Text('Clear'),
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    if (_loading) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 40),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (_settings == null) {
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        AppNotice(_error ?? 'Could not read the settings.',
            icon: Icons.cloud_off_rounded, color: t.orange),
        const SizedBox(height: 12),
        PrimaryButton(label: 'Retry', onPressed: _load),
      ]);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!(_peerHasPasscode ?? _mesh.hasPasscode)) ...[
          AppNotice(
              'This mesh has no passcode: any device on the network can read '
              'and change these settings. Set a mesh passcode in Device mesh '
              'to protect them.',
              icon: Icons.lock_open_rounded,
              color: t.orange),
          const SizedBox(height: 12),
        ],
        const SectionHeader('Inference'),
        AppGroup(children: [
          _inferenceModeRow(),
          _sliderRow(
            setting: 'temperature',
            title: 'Temperature',
            value: ((_drafts['temperature'] ??
                        _settings!['temperature']) as num?)
                    ?.toDouble() ??
                0.7,
            min: 0,
            max: 2,
            divisions: 20,
            format: (v) => v.toStringAsFixed(1),
            toValue: (v) => (v * 10).round() / 10,
          ),
          _stepSlider(
            setting: 'maxTokens',
            title: 'Max tokens',
            steps: _steps('maxTokensSteps', const [512, 1024, 2048, 4096]),
          ),
          _stepSlider(
            setting: 'contextSize',
            title: 'Context size',
            steps: _steps('contextSizeSteps', const [512, 1024, 2048, 4096]),
            caption: 'Refused while a model is loaded or generating.',
          ),
          _textRow(
            setting: 'globalSystemPrompt',
            title: 'System prompt',
            controller: _promptController,
            maxLines: 4,
          ),
          _textRow(
            setting: 'stopSequences',
            title: 'Stop sequences',
            hint: 'One per line',
            controller: _stopController,
            maxLines: 3,
            fromText: (text) => text
                .split('\n')
                .map((line) => line.trim())
                .where((line) => line.isNotEmpty)
                .toList(),
          ),
        ]),
        const SizedBox(height: 16),
        const SectionHeader('Performance & images'),
        AppGroup(children: [
          _liteRtModeTile(),
          _sliderRow(
            setting: 'imageSteps',
            title: 'Image steps',
            value: ((_drafts['imageSteps'] ?? _settings!['imageSteps']) as num?)
                    ?.toDouble() ??
                1,
            min: 1,
            max: 50,
            divisions: 49,
            format: (v) => '${v.round()}',
            toValue: (v) => v.round(),
          ),
          _imageSizeRow(),
          _switchRow('imageGenForceCpu', 'Force CPU for images',
              'Skip the GPU for Stable Diffusion', Icons.memory_rounded),
        ]),
        const SizedBox(height: 16),
        const SectionHeader('Mesh'),
        AppGroup(children: [
          _switchRow('mesh.autoconnect', 'Autoconnect',
              'Join nearby devices automatically', Icons.sync_rounded),
          _preferredMasterRow(),
        ]),
        const SizedBox(height: 8),
      ],
    );
  }
}
