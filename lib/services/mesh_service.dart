// MeshClusterService — the self-healing device mesh that replaces the old
// split master/worker modes.
//
// Every paired device is a node. One node is the master: it hosts the model
// and stitches the model connections (llama.cpp RPC endpoints) together.
// That is all the master is — every node can send prompts, and prompts from
// any node are routed to whichever device currently hosts the model.
//
// Self-healing:
//  • Pairing is persistent — a device that was paired once stays paired.
//  • The first device a user pairs from becomes master automatically.
//  • The master is user-overridable; otherwise it is elected deterministically
//    (earliest-joined node wins), so every node agrees without a vote.
//  • If the master is lost, the next best node claims mastership and reloads
//    the model. If a worker is lost while a model is split, the master
//    re-plans the split over the remaining nodes and reloads the model.
//  • A device connected over mobile data (e.g. Tailscale over WAN) only
//    streams from the models and contributes nothing while the model still
//    fits on the other devices.
//
// All network events are logged and shown in the UI (network analysis).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data' show BytesBuilder, Uint8List;
import 'dart:io'
    show
        ContentType,
        File,
        FileSystemEntity,
        FileSystemEntityType,
        HttpHeaders,
        HttpClient,
        HttpRequest,
        HttpServer,
        HttpClientRequest,
        HttpStatus,
        InternetAddress,
        InternetAddressType,
        NetworkInterface,
        Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/widgets.dart'
    show AppLifecycleState, WidgetsBinding, WidgetsBindingObserver;
import 'package:get/get.dart';
import 'package:uuid/uuid.dart';

import '../core/constants.dart';
import '../controllers/model_controller.dart';
import '../controllers/settings_controller.dart';
import 'app_log_service.dart';
import 'cluster_service.dart';
import 'download_service.dart';
import 'hive_service.dart';
import 'inference_service.dart';
import 'node_background_service.dart';
import 'local_image_service.dart';
import 'mesh/mesh_discovery.dart';
import 'mesh/mesh_logic.dart';
import 'mesh/mesh_security.dart';
import 'system_ai_service.dart';
import '../models/node_metrics.dart';
import '../models/cluster_task.dart';
import '../models/resource_lock.dart';
import 'resources/lock_store.dart';
import 'resources/metrics_collector.dart';
import 'shared_storage_service.dart';
/// One logged network event between mesh devices.
class MeshNetEvent {
  final int tsMs;
  final String kind;
  final String? deviceId;
  final String? deviceName;
  final String message;

  const MeshNetEvent({
    required this.tsMs,
    required this.kind,
    this.deviceId,
    this.deviceName,
    required this.message,
  });

  Map<String, dynamic> toMap() => {
        'ts': tsMs,
        'kind': kind,
        if (deviceId != null) 'id': deviceId,
        if (deviceName != null) 'name': deviceName,
        'msg': message,
      };

  static MeshNetEvent fromMap(Map<dynamic, dynamic> m) => MeshNetEvent(
        tsMs: (m['ts'] as num?)?.toInt() ?? 0,
        kind: (m['kind'] as String?) ?? 'info',
        deviceId: m['id'] as String?,
        deviceName: m['name'] as String?,
        message: (m['msg'] as String?) ?? '',
      );
}

/// Extra mesh state for one paired peer, kept beside ClusterService's
/// ClusterWorker (which holds only RPC fields).
class MeshPeerMeta {
  final String id;
  final String name;
  final String controlEndpoint; // host:port of the peer's control plane
  final int sinceMs;
  final int pairedAtMs;

  const MeshPeerMeta({
    required this.id,
    required this.name,
    required this.controlEndpoint,
    required this.sinceMs,
    required this.pairedAtMs,
  });

  Map<String, dynamic> toMap() => {
        'id': id,
        'name': name,
        'cport': controlEndpoint,
        'since': sinceMs,
        'pairedAt': pairedAtMs,
      };

  static MeshPeerMeta? fromMap(Map<dynamic, dynamic> m) {
    final id = m['id'] as String?;
    final cport = m['cport'] as String?;
    if (id == null || cport == null) return null;
    return MeshPeerMeta(
      id: id,
      name: (m['name'] as String?) ?? id,
      controlEndpoint: cport,
      sinceMs: (m['since'] as num?)?.toInt() ?? 0,
      pairedAtMs: (m['pairedAt'] as num?)?.toInt() ?? 0,
    );
  }

  MeshPeerMeta withControl(String endpoint) => MeshPeerMeta(
      id: id,
      name: name,
      controlEndpoint: endpoint,
      sinceMs: sinceMs,
      pairedAtMs: pairedAtMs);
}

/// Another PrivateLM device found on the local network.
class LanPeer {
  final String id;
  final String name;
  final String controlEndpoint;

  /// The peer's llama.cpp RPC endpoint, if it runs a worker.
  final String? rpcEndpoint;

  const LanPeer({
    required this.id,
    required this.name,
    required this.controlEndpoint,
    this.rpcEndpoint,
  });
}

class MeshClusterService extends GetxService with WidgetsBindingObserver {
  final HiveService _hive = Get.find<HiveService>();

  static bool get isSupported => !kIsWeb && ClusterService.isSupported;

  /// This device's stable mesh id.
  late final String nodeId;
  late final String nodeName;

  /// Cluster on/off. Replaces the old Master/Worker role pick: when on, this
  /// device contributes what it can and takes part in master election.
  final clusterEnabled = false.obs;

  /// Autoconnect: while the mesh is on, keep looking for devices advertising
  /// the PrivateLM worker service and join them without manual pairing.
  final autoconnect = false.obs;

  /// Every node this device knows about, including itself.
  final nodes = <MeshNodeInfo>[].obs;

  /// The currently elected/known master. Auto-chosen; user preference wins.
  final masterId = RxnString();

  /// What this device contributes right now, and why.
  final localPolicy = const LocalPolicy(
          contribution: Contribution.none, reason: 'Cluster is off')
      .obs;

  /// This device's own link type (Wi-Fi, Ethernet, Tailscale, mobile…).
  final localLink = LinkType.unknown.obs;

  /// Recent network events between devices (newest first).
  final netEvents = <MeshNetEvent>[].obs;

  /// The node that currently hosts the model, if any (null: nobody known).
  final modelHost = Rxn<MeshNodeInfo>();

  /// The node that currently hosts a Stable Diffusion image model, if any.
  /// Kept apart from [modelHost] so an image-only device never receives chat
  /// prompts and a text-only device never receives image jobs.
  final imageHost = Rxn<MeshNodeInfo>();

  /// A node that offers only a platform system model (Gemini Nano / Apple
  /// Intelligence) while no GGUF host is known. Automatic chats fall back to
  /// it with `mode: system`.
  final systemHost = Rxn<MeshNodeInfo>();

  /// Advisory resource-lock lease store ("Ressourcen-Lock"). Not OS-enforced.
  final lockStore = LockStore();

  MetricsCollector? _metrics;

  /// True while this device is hosting (being master and holding the model).
  bool get selfHostsModel {
    if (!Get.isRegistered<InferenceService>()) return false;
    final inference = Get.find<InferenceService>();
    return clusterEnabled.value && inference.isModelLoaded.value;
  }

  bool get selfIsMaster => masterId.value == nodeId;

  /// True while this device holds a Stable Diffusion model for the mesh.
  bool get selfHostsImage {
    if (!Get.isRegistered<LocalImageService>()) return false;
    return clusterEnabled.value &&
        Get.find<LocalImageService>().isModelLoaded.value;
  }

  /// Every model hosted anywhere in the mesh right now (loaded GGUFs and
  /// platform system models), including this device's own.
  List<MeshHostedModel> get hostedModels =>
      MeshLogic.hostedModels(nodes: nodes, selfId: nodeId);

  MeshNodeInfo? get selfNode =>
      nodes.firstWhereOrNull((n) => n.id == nodeId);

  static const defaultControlPort = 50061;
  static const _probeTimeout = Duration(seconds: 2);
  static const _heartbeat = Duration(seconds: 4);
  static const _failoverAfterMisses = 3;
  static const _rebalanceCooldown = Duration(seconds: 30);
  static const _maxNetEvents = 300;

  /// Free memory below which a remote image-model load is refused (when the
  /// figure is known). SD weights plus activations need a few hundred MB at
  /// least; this leaves headroom for the rest of the app.
  static const _minImageLoadRamMb = 1024;

  int get controlPort =>
      int.tryParse(Platform.environment['PRIVATELM_CONTROL_PORT'] ?? '') ??
      defaultControlPort;

  // ── Internals ──────────────────────────────────────────────────────────
  HttpServer? _controlServer;
  Timer? _heartbeatTimer;
  Timer? _rebalanceTimer;
  Timer? _autoconnectTimer;
  bool _ticking = false;
  final _loggedOnce = <String>{};
  int _autoconnectIdle = 0;
  bool _autoconnectActivity = false;
  final _offlineMisses = <String, int>{};
  final _busyServing = false.obs;
  DateTime? _lastRebalanceAt;
  DateTime? _lastFailoverAt;
  DateTime? _lastHandoverAt;
  Map<String, MeshPeerMeta> _peerMeta = {};
  bool _reloading = false;

  /// Serializes remote settings changes: two peers patching at the same time
  /// would interleave their setters, so the second request gets a 409 and
  /// retries instead.
  bool _applyingSettings = false;

  /// Result of the last LAN probe, reused briefly by autoconnect.
  List<LanPeer> _lanPeers = const [];
  DateTime? _lastLanScan;

  /// Nodes learned through announcements or heartbeats (they may not be RPC
  /// workers of ours — e.g. our master). Persisted so elections and
  /// heartbeats survive an app restart.
  Map<String, MeshPeerMeta> _announced = {};

  /// Passcode-derived HMAC key (never the passcode itself) and the public
  /// group id derived from it. Null when no mesh passcode is configured.
  List<int>? _passcodeKey;
  String? _groupId;

  /// LAN discovery used by autoconnect.
  MeshDiscovery? _discovery;
  bool _syncingDiscovery = false;
  bool _discoverySyncPending = false;

  /// Rejects replayed control-plane requests.
  final _replay = MeshReplayCache();

  /// Rate-limits network work triggered by repeated discovery announcements.
  final _lastDiscoveryAt = <String, int>{};

  /// Set when this device should (re)load the model as master: after a
  /// failover claim or a user master pick, so an idle master doesn't
  /// auto-load a model the user never asked for.
  bool _pendingMasterReload = false;

  /// Set when a device was paired during a rebalance cooldown: retry the
  /// rebalance on the next heartbeat so the new device is pulled in.
  bool _rebalancePending = false;

  @override
  void onInit() {
    super.onInit();
    if (!isSupported) return;
    WidgetsBinding.instance.addObserver(this);
    nodeId = Platform.environment['PRIVATELM_NODE_ID'] ??
        _hive.getSetting<String>('mesh_node_id') ??
        const Uuid().v4();
    _hive.setSetting('mesh_node_id', nodeId);
    final cluster = Get.find<ClusterService>();
    final envName = Platform.environment['PRIVATELM_NODE_NAME'];
    nodeName = envName ??
        (cluster.deviceName.isNotEmpty ? cluster.deviceName : 'This device');
    cluster.deviceName = nodeName;

    final log = _hive.getSetting<List>('mesh_netlog') ?? const [];
    netEvents.assignAll(log.whereType<Map>().map(MeshNetEvent.fromMap));

    final savedMeta =
        _hive.getSetting<Map>('mesh_peer_meta') ?? const {};
    _peerMeta = savedMeta.map(
        (k, v) => MapEntry(k.toString(),
            MeshPeerMeta.fromMap((v as Map).cast<String, dynamic>())
                as MeshPeerMeta));
    final savedAnnounced =
        _hive.getSetting<Map>('mesh_announced') ?? const {};
    _announced = {};
    for (final e in savedAnnounced.entries) {
      final meta =
          MeshPeerMeta.fromMap((e.value as Map).cast<String, dynamic>());
      if (meta != null) _announced[e.key.toString()] = meta;
    }
    _passcodeKey =
        MeshSecurity.tryHexDecode(_hive.getSetting<String>('mesh_passcode_key'));
    _groupId =
        _passcodeKey == null ? null : MeshSecurity.groupId(_passcodeKey!);
    // Which master we followed before the restart. Without this every device
    // would claim mastership again on start (see enableCluster).
    masterId.value = _hive.getSetting<String>('mesh_master_id');
    unawaited(_pruneAnnounced());
    // Migration from the old Master/Worker switch.
    final wasEnabled =
        _hive.getSetting<bool>('mesh_cluster_enabled') ??
            _hive.getSetting<bool>(AppConstants.keyClusterEnabled) ??
            false;
    // Autoconnect is the point of the mesh: on unless the user turned it off.
    autoconnect.value = _hive.getSetting<bool>('mesh_autoconnect') ?? true;
    if (wasEnabled) {
      unawaited(enableCluster());
    } else {
      _rebuildNodes();
    }
    _refreshLinks();
    _metrics = MetricsCollector(
      nodeId: nodeId,
      name: nodeName,
      kind: _selfKind(),
      role: selfIsMaster ? 'master' : 'worker',
    );
    // Dart lock persistence: restore + save on every change (Hive).
    final savedLocks = _hive.getSetting<List>('mesh_locks') ?? const [];
    for (final e in savedLocks.whereType<Map>()) {
      lockStore.restore(ResourceLock.fromMap(e));
    }
    lockStore.onChange = () {
      lockStore.sweep();
      unawaited(_hive.setSetting('mesh_locks',
          [for (final l in lockStore.list()) l.toMap()]));
    };
  }

  @override
  void onClose() {
    WidgetsBinding.instance.removeObserver(this);
    _heartbeatTimer?.cancel();
    _rebalanceTimer?.cancel();
    _autoconnectTimer?.cancel();
    _discovery?.stop();
    _controlServer?.close(force: true);
    super.onClose();
  }

  /// Phones and tablets suspend the app in the background; sockets and the
  /// discovery socket go stale. On resume, restart discovery, probe and
  /// re-announce right away instead of waiting for the next heartbeat.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || !clusterEnabled.value) return;
    unawaited(() async {
      // Let every peer be handled again, even one seen just before suspend.
      _lastDiscoveryAt.clear();
      _autoconnectIdle = 0;
      _autoconnectActivity = true;
      await _refreshLinks();
      await _restartDiscovery();
      await _probePeers();
      await _announceToMaster();
      if (autoconnect.value) await _rejoinKnownPeers();
      _rebuildNodes();
    }());
  }

  // ── Enable / disable ───────────────────────────────────────────────────

  /// Turns the mesh on: starts this device's contribution (RPC worker), the
  /// control plane, and the heartbeat. Pairing data is never touched.
  Future<void> enableCluster() async {
    if (clusterEnabled.value) return;
    clusterEnabled.value = true;
    await _hive.setSetting('mesh_cluster_enabled', true);
    final cluster = Get.find<ClusterService>();
    await _hive.setSetting(AppConstants.keyClusterEnabled, true);
    cluster.enabled.value = true;

    try {
      await _startControlServer();
    } catch (e) {
      _log('error',
          message:
              'Control plane could not start on port $controlPort: $e');
    }
    _refreshLinks();
    _startHeartbeat();
    _syncAutoconnect();
    // Android freezes background apps, which silently kills the mesh: keep
    // the process alive with the foreground node service while the mesh is on.
    if (Get.isRegistered<NodeBackgroundService>()) {
      unawaited(Get.find<NodeBackgroundService>()
          .start(requestPermissions: false));
    }

    // Let other devices find this node in pairing codes.
    cluster.meshQrExtras = {
      'nid': nodeId,
      'cport': '$controlPort',
      'mname': nodeName,
    };

    // First node that turns the mesh on is the master until election moves
    // it. This is "the device you pair from is the master". A restored
    // master from a previous run wins, so a restart doesn't steal it.
    masterId.value ??= _hive.getSetting<String>('mesh_master_id');
    if (masterId.value == null) {
      _followMaster(nodeId);
      _log('master', message:
          '${_name(nodeId)} became master (first device in the mesh)');
    }
    _rebuildNodes();

    // Contribute unless we're on a slow link.
    await _applyLocalPolicy();

    // Let the master know we exist (worker side after re-enabling).
    unawaited(_announceToMaster());
    unawaited(_rejoinKnownPeers());
    _log('cluster', message: 'Cluster enabled on ${_name(nodeId)}');
  }

  /// Turns the mesh off. Keeps all pairings so devices reconnect by
  /// themselves next time.
  Future<void> disableCluster() async {
    if (!clusterEnabled.value) return;
    clusterEnabled.value = false;
    await _hive.setSetting('mesh_cluster_enabled', false);
    await _hive.setSetting(AppConstants.keyClusterEnabled, false);
    final cluster = Get.find<ClusterService>();
    cluster.enabled.value = false;
    _heartbeatTimer?.cancel();
    _rebalanceTimer?.cancel();
    _autoconnectTimer?.cancel();
    _autoconnectTimer = null;
    _discovery?.stop();
    _discovery = null;
    _controlServer?.close(force: true);
    _controlServer = null;
    masterId.value = null;
    modelHost.value = null;
    imageHost.value = null;
    systemHost.value = null;
    nodes.removeWhere((n) => n.id != nodeId);
    await cluster.stopWorker();
    if (Get.isRegistered<NodeBackgroundService>()) {
      unawaited(Get.find<NodeBackgroundService>().stop());
    }
    _log('cluster', message: 'Cluster disabled on ${_name(nodeId)}');
    _applyLocalPolicy();
  }

  // ── Autoconnect ────────────────────────────────────────────────────────

  /// Whether a mesh passcode is configured. Only the HMAC key derived from
  /// it is stored, never the passcode itself.
  bool get hasPasscode => _passcodeKey != null;

  /// Public group id derived from the passcode (safe to show/share).
  String? get meshGroupId => _groupId;

  /// Sets the shared mesh passcode. Devices that entered the same passcode
  /// derive the same key and therefore find and trust each other.
  Future<void> setPasscode(String passcode) async {
    final trimmed = passcode.trim();
    if (trimmed.isEmpty) {
      await clearPasscode();
      return;
    }
    final key = MeshSecurity.deriveKey(trimmed);
    _passcodeKey = key;
    _groupId = MeshSecurity.groupId(key);
    await _hive.setSetting('mesh_passcode_key', MeshSecurity.hex(key));
    await _hive.setSetting('mesh_group_id', _groupId);
    await _discovery?.stop();
    _discovery = null;
    _log('security',
        message: 'Mesh passcode set: only devices with the same passcode '
            'can connect');
    _syncAutoconnect();
  }

  Future<void> clearPasscode() async {
    _passcodeKey = null;
    _groupId = null;
    await _hive.setSetting('mesh_passcode_key', null);
    await _hive.setSetting('mesh_group_id', null);
    await _discovery?.stop();
    _discovery = null;
    _log('security',
        message: 'Mesh passcode removed: the mesh API is open to the LAN');
    _syncAutoconnect();
  }

  /// Turns automatic joining of nearby devices on/off. Persisted.
  Future<void> setAutoconnect(bool value) async {
    autoconnect.value = value;
    await _hive.setSetting('mesh_autoconnect', value);
    _log('autoconnect',
        message: value
            ? 'Autoconnect enabled: nearby devices join the mesh on their own'
            : 'Autoconnect disabled');
    _syncAutoconnect();
  }

  void _syncAutoconnect() {
    _autoconnectTimer?.cancel();
    _autoconnectTimer = null;
    unawaited(_syncDiscovery());
    if (!clusterEnabled.value || !autoconnect.value) return;
    _scheduleAutoconnectTick();
  }

  /// One adaptive autoconnect round: fast retries after activity, backed off
  /// while the mesh is quiet (see [MeshLogic.autoconnectDelay]).
  void _scheduleAutoconnectTick() {
    _autoconnectTimer?.cancel();
    if (!clusterEnabled.value || !autoconnect.value) {
      _autoconnectTimer = null;
      return;
    }
    final delay = MeshLogic.autoconnectDelay(
        idleTicks: _autoconnectIdle, hadActivity: _autoconnectActivity);
    _autoconnectTimer = Timer(delay, () async {
      await _autoconnectTick();
      final hadActivity = _autoconnectActivity;
      _autoconnectActivity = false;
      _autoconnectIdle = hadActivity
          ? 0
          : (_autoconnectIdle >= 4 ? 4 : _autoconnectIdle + 1);
      _scheduleAutoconnectTick();
    });
  }

  /// Marks that a peer event happened; the next tick runs immediately-ish
  /// and the backoff restarts.
  void _noteAutoconnectActivity() {
    _autoconnectActivity = true;
    _autoconnectIdle = 0;
    if (clusterEnabled.value && autoconnect.value) _scheduleAutoconnectTick();
  }

  /// Starts/stops LAN discovery alongside autoconnect. With a passcode only
  /// devices of the same group answer; without one the open group (empty
  /// group id) is used, so devices still find each other automatically.
  Future<void> _syncDiscovery() async {
    // Overlapping callers (resume + network change) must not start two
    // discovery sockets; the pending flag replays the last request.
    if (_syncingDiscovery) {
      _discoverySyncPending = true;
      return;
    }
    _syncingDiscovery = true;
    try {
      do {
        _discoverySyncPending = false;
        await _syncDiscoveryOnce();
      } while (_discoverySyncPending);
    } finally {
      _syncingDiscovery = false;
    }
  }

  Future<void> _syncDiscoveryOnce() async {
    if (!clusterEnabled.value || !autoconnect.value) {
      await _discovery?.stop();
      _discovery = null;
      return;
    }
    if (_discovery?.running ?? false) return;
    final discovery = MeshDiscovery(
      nodeId: nodeId,
      nodeName: nodeName,
      controlPort: controlPort,
      key: _passcodeKey,
      onPeer: (peer) => unawaited(_onDiscoveredPeer(peer)),
      rpcEndpoint: () {
        final worker = Get.find<ClusterService>().worker.value;
        return worker.running
            ? '${_selfLanAddress() ?? ''}:${_workerPort()}'
            : null;
      },
      masterId: () => masterId.value,
    );
    _discovery = discovery;
    await discovery.start();
  }

  /// Restarts discovery after a suspend or network change: the old socket may
  /// be bound to a network that no longer exists.
  Future<void> _restartDiscovery() async {
    await _discovery?.stop();
    _discovery = null;
    await _syncDiscovery();
  }

  /// A device of the same group answered. It may be the master (which often
  /// runs no RPC worker), so it is folded in as a mesh node even when there
  /// is nothing to pair.
  Future<void> _onDiscoveredPeer(MeshDiscoveryPeer peer) async {
    if (!clusterEnabled.value || !autoconnect.value || peer.id == nodeId) {
      return;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final known = _announced[peer.id];
    // A device that moved to a new address must be handled immediately, not
    // after the rate limit.
    final moved = known != null &&
        known.controlEndpoint.isNotEmpty &&
        known.controlEndpoint != peer.controlEndpoint;
    if (known != null &&
        !moved &&
        now - (_lastDiscoveryAt[peer.id] ?? 0) < 15000) {
      return;
    }
    _lastDiscoveryAt[peer.id] = now;
    _noteAutoconnectActivity();

    _rememberAnnounced(peer.id, peer.name, peer.controlEndpoint);

    final theirMaster = peer.masterId;
    if (theirMaster != null && theirMaster.isNotEmpty) {
      final next = MeshLogic.resolveMaster(
        selfId: nodeId,
        selfSinceMs: _sinceMs(),
        currentMasterId: masterId.value,
        claimedMasterId: theirMaster,
        claimedById: peer.id,
        preferredId: preferredMaster,
        claimedSinceMs: theirMaster == peer.id
            ? _nodeById(peer.id).sinceMs
            : _nodeById(theirMaster).sinceMs,
        currentSinceMs: _nodeById(masterId.value).sinceMs,
      );
      if (next == theirMaster) {
        _adoptMasterNode(
            theirMaster,
            theirMaster == peer.id ? peer.name : _name(theirMaster),
            theirMaster == peer.id ? peer.controlEndpoint : 'unknown');
      }
      if (next != null && next != masterId.value) {
        _followMaster(next);
        _log('master',
            deviceId: next,
            deviceName: _name(next),
            message: '${_name(next)} is the master of this mesh');
      }
    }

    // Pair the worker half only when the peer advertises an RPC worker.
    final rpc = peer.rpcEndpoint;
    if (rpc != null && rpc.isNotEmpty) {
      final cluster = Get.find<ClusterService>();
      if (!cluster.workers.any((w) => w.endpoint == rpc)) {
        final host = rpc.substring(0, rpc.lastIndexOf(':'));
        final port = int.tryParse(rpc.substring(rpc.lastIndexOf(':') + 1));
        // The same device can come back at a new address (Wi-Fi change,
        // hotspot). Re-point its saved worker by node id instead of adding
        // a second, permanently-offline entry.
        final sameDevice = port == null
            ? null
            : cluster.workers.firstWhereOrNull((w) =>
                w.id != null &&
                (w.id == peer.id || _metaFor(w)?.id == peer.id));
        var relocated = false;
        if (sameDevice != null) {
          relocated = await cluster.moveWorker(sameDevice, host, port!);
          if (relocated) {
            final meta = _peerMeta.remove(sameDevice.endpoint);
            if (meta != null) {
              _peerMeta[rpc] = meta.withControl(peer.controlEndpoint);
              await _savePeerMeta();
            }
            _log('online',
                deviceId: peer.id,
                deviceName: peer.name,
                message: '${peer.name} moved to $rpc');
          }
        }
        if (!relocated) {
          final cport = int.tryParse(peer.controlEndpoint.split(':').last);
          final error = await cluster.addManual(rpc,
              peerNodeId: peer.id, peerControlPort: cport, peerName: peer.name);
          if (error == null) {
            _log('paired',
                deviceId: peer.id,
                deviceName: peer.name,
                message: '${peer.name} ($rpc) joined the mesh (autoconnect)');
          } else {
            _log('error',
                message: 'Autoconnect could not add ${peer.name}: $error');
          }
        }
      }
    }

    await _announceToEndpoint(peer.controlEndpoint);
    _rebuildNodes();
    _runElection(reason: 'discovered ${peer.name}');
  }

  /// Probes the local /24 subnets for other PrivateLM mesh control planes.
  /// Found devices are remembered as announced peers and returned. Results
  /// are reused for [cacheFor] unless [force] is set, so autoconnect doesn't
  /// walk the whole subnet on every tick.
  Future<List<LanPeer>> discoverLan({
    bool force = false,
    Duration cacheFor = const Duration(seconds: 30),
  }) async {
    final now = DateTime.now();
    if (!force &&
        _lastLanScan != null &&
        now.difference(_lastLanScan!) < cacheFor) {
      return _lanPeers;
    }
    final self = await _selfHostAddresses();
    final candidates = <String>{};
    for (final address in self) {
      final parts = address.split('.');
      if (parts.length != 4 || address.startsWith('127.')) continue;
      for (var i = 1; i <= 254; i++) {
        candidates.add('${parts[0]}.${parts[1]}.${parts[2]}.$i');
      }
    }
    candidates.removeAll(self);
    final peers = <String, LanPeer>{};
    final list = candidates.toList();
    const batchSize = 64;
    for (var i = 0; i < list.length; i += batchSize) {
      final batch = list.skip(i).take(batchSize);
      final replies = await Future.wait(batch.map((ip) async {
        final endpoint = '$ip:$controlPort';
        final info = await _fetchInfo(endpoint);
        return info == null ? null : (endpoint: endpoint, info: info);
      }));
      for (final reply in replies) {
        if (reply == null) continue;
        final info = reply.info;
        final id = info['id'] as String?;
        if (id == null || id == nodeId || peers.containsKey(id)) continue;
        final name = (info['name'] as String?)?.trim() ?? '';
        final rpc = info['rpcEndpoint'] as String?;
        peers[id] = LanPeer(
          id: id,
          name: name.isEmpty ? reply.endpoint : name,
          controlEndpoint:
              (info['controlEndpoint'] as String?) ?? reply.endpoint,
          rpcEndpoint: rpc == null || rpc.isEmpty ? null : rpc,
        );
      }
    }
    _lastLanScan = now;
    _lanPeers = peers.values.toList();
    if (_lanPeers.isNotEmpty) {
      for (final peer in _lanPeers) {
        _rememberAnnounced(peer.id, peer.name, peer.controlEndpoint);
      }
      _rebuildNodes();
    }
    return _lanPeers;
  }

  /// One autoconnect round: re-announce, rejoin every remembered peer and (in
  /// open mode) also scan for RPC workers. Discovery already covers masters
  /// without a worker and networks that filter broadcasts.
  Future<void> _autoconnectTick() async {
    if (!clusterEnabled.value || !autoconnect.value) return;
    if (!(_discovery?.running ?? false)) await _syncDiscovery();
    await _discovery?.announce();
    await _rejoinKnownPeers();
    if (_passcodeKey != null) return;
    final cluster = Get.find<ClusterService>();
    if (!ClusterService.isSupported || cluster.isScanning.value) return;
    // Walking the whole subnet every 15 s is too much on desktop; the LAN
    // probe already caches its result for a while.
    final throttled = ClusterService.isDesktopBridge &&
        _lastLanScan != null &&
        DateTime.now().difference(_lastLanScan!) <
            const Duration(seconds: 60);
    if (!throttled) {
      try {
        await cluster.scanNearby();
      } catch (e) {
        _log('error', message: 'Autoconnect: nearby search failed: $e');
        return;
      }
    }
    var joined = false;
    for (final worker in cluster.found.toList()) {
      if (cluster.isAdded(worker)) continue;
      final error = await cluster.addManual(worker.endpoint,
          peerNodeId: worker.id, peerName: worker.name);
      if (error == null) {
        joined = true;
        _log('paired',
            deviceName: worker.model ?? worker.name,
            message:
                '${worker.model ?? worker.name} (${worker.endpoint}) joined the mesh (autoconnect)');
      } else {
        _log('error',
            message:
                'Autoconnect could not add ${worker.model ?? worker.name}: $error');
      }
    }
    cluster.found.removeWhere(cluster.isAdded);
    if (joined) {
      _autoconnectActivity = true;
      _rebuildNodes();
    }
  }

  /// Sends a unicast hello to every endpoint we remember, master first.
  /// Broadcasts are often filtered (AP isolation, multicast filtering,
  /// firewalls), so this is what re-attaches a device after a restart, a
  /// network change or a missed announcement.
  Future<void> _rejoinKnownPeers() async {
    if (!clusterEnabled.value) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    _lastDiscoveryAt.removeWhere((_, at) => now - at > 300000);
    final peers = _announced.values.toList()
      ..sort((a, b) => b.sinceMs.compareTo(a.sinceMs));
    final endpoints = <String>[
      if (_masterEndpoint != null) _masterEndpoint!,
      for (final p in peers)
        if (p.controlEndpoint.isNotEmpty) p.controlEndpoint,
      for (final m in _peerMeta.values)
        if (m.controlEndpoint.isNotEmpty) m.controlEndpoint,
    ];
    final targets = MeshLogic.rejoinTargets(
      endpoints: endpoints,
      selfEndpoint: '${_selfLanAddress() ?? ''}:$controlPort',
    );
    if (targets.isEmpty) return;
    final results = await Future.wait(targets.map(_announceToEndpoint));
    if (results.any((ok) => ok)) _noteAutoconnectActivity();
  }

  // ── Master selection ───────────────────────────────────────────────────

  /// User picks a master. Persisted and honoured by election on all nodes
  /// that hear about it (pushed to peers right away).
  Future<void> setPreferredMaster(String id) async {
    final target = nodes.firstWhereOrNull((n) => n.id == id);
    if (id != nodeId && target != null && !target.canMaster) {
      _log('master',
          deviceId: id,
          deviceName: target.name,
          message:
              '${target.name} cannot host the model, so it cannot be master');
      return;
    }
    await _hive.setSetting('mesh_master_pref', id);
    _log('master', message: '${_name(id)} was chosen as master');
    await _pushMasterChoice(id);
    if (id == nodeId && !selfHostsModel) _pendingMasterReload = true;
    _runElection(reason: 'master chosen by user');
  }

  String? get preferredMaster =>
      _hive.getSetting<String>('mesh_master_pref');

  /// Called by ClusterService after a load planned without this device's
  /// memory (mobile-data policy applied).
  void logContributionDeferred() {
    _log('contribution',
        message:
            'This device only streams from the model — the other devices '
            'carry it');
  }

  // ── Node view ──────────────────────────────────────────────────────────

  void _rebuildNodes() {
    final now = DateTime.now().millisecondsSinceEpoch;
    final cluster = Get.find<ClusterService>();
    final hasInference = Get.isRegistered<InferenceService>();
    final inference = hasInference ? Get.find<InferenceService>() : null;
    final localImage =
        Get.isRegistered<LocalImageService>() ? Get.find<LocalImageService>() : null;
    final imageLoaded = localImage?.isModelLoaded.value ?? false;
    final imageName = imageLoaded
        ? MeshLogic.normalizeModelName(localImage?.loadedModelName.value)
        : null;
    final self = MeshNodeInfo(
      id: nodeId,
      name: nodeName,
      rpcEndpoint: cluster.worker.value.running
          ? '${_selfLanAddress() ?? ''}:${_workerPort()}'
          : null,
      controlEndpoint: '${_selfLanAddress() ?? '127.0.0.1'}:$controlPort',
      isMaster: masterId.value == nodeId,
      modelLoaded: inference?.isModelLoaded.value ?? false,
      modelName: inference == null ||
              inference.loadedModelName.value.isEmpty
          ? null
          : inference.loadedModelName.value,
      splitSummary: cluster.splitSummary,
      imageModelLoaded: imageLoaded && imageName != null,
      imageModelName: imageName,
      imageModelPath: imageLoaded ? localImage?.lastModelPath : null,
      imageTaesdAvailable: localImage?.taesdAvailable.value ?? false,
      imageGenerating: localImage?.isGenerating.value ?? false,
      imageBackend: _canHostImage
          ? (localImage?.currentBackend.value.name ?? 'cpu')
          : null,
      canMaster: ClusterService.canBeMaster,
      systemModels: _localSystemModels(),
      state: NodeState.online,
      linkType: localLink.value,
      sinceMs: _sinceMs(),
      pairedAtMs: 0,
      freeRamMb: _freeRamMb(),
    );
    final others = <MeshNodeInfo>[];
    for (final w in cluster.workers) {
      final meta = _metaFor(w);
      final rpc = '${w.host}:${w.port}';
      final known = nodes.firstWhereOrNull((n) => n.rpcEndpoint == rpc);
      others.add(MeshNodeInfo(
        id: meta?.id ?? 'peer-$rpc',
        name: meta?.name ?? w.model ?? w.name,
        rpcEndpoint: rpc,
        controlEndpoint: meta?.controlEndpoint,
        isMaster: false,
        modelLoaded: known?.modelLoaded ?? false,
        modelName: known?.modelName,
        splitSummary: known?.splitSummary,
        imageModelLoaded: known?.imageModelLoaded ?? false,
        imageModelName: known?.imageModelName,
        imageModelPath: known?.imageModelPath,
        imageTaesdAvailable: known?.imageTaesdAvailable ?? false,
        imageGenerating: known?.imageGenerating ?? false,
        imageBackend: known?.imageBackend,
        canMaster: known?.canMaster ?? true,
        systemModels: known?.systemModels ?? const [],
        state: known?.state ?? NodeState.unknown,
        linkType: _classifyPeerLink(w.host),
        latencyMs: known?.latencyMs,
        freeRamMb: w.ramMb,
        sinceMs: meta?.sinceMs ?? 0,
        pairedAtMs: meta?.pairedAtMs ?? now,
      ));
    }
    // Keep nodes we know only through announcements or heartbeats (e.g. our
    // master) so heartbeats and elections survive restarts.
    final covered = {nodeId, ...others.map((n) => n.id)};
    for (final meta in _announced.values) {
      if (covered.contains(meta.id)) continue;
      final known = nodes.firstWhereOrNull((n) => n.id == meta.id);
      others.add(MeshNodeInfo(
        id: meta.id,
        name: meta.name,
        controlEndpoint:
            meta.controlEndpoint.isEmpty ? null : meta.controlEndpoint,
        isMaster: meta.id == masterId.value,
        modelLoaded: known?.modelLoaded ?? false,
        modelName: known?.modelName,
        modelPath: known?.modelPath,
        splitSummary: known?.splitSummary,
        imageModelLoaded: known?.imageModelLoaded ?? false,
        imageModelName: known?.imageModelName,
        imageModelPath: known?.imageModelPath,
        imageTaesdAvailable: known?.imageTaesdAvailable ?? false,
        imageGenerating: known?.imageGenerating ?? false,
        imageBackend: known?.imageBackend,
        canMaster: known?.canMaster ?? true,
        systemModels: known?.systemModels ?? const [],
        state: known?.state ?? NodeState.unknown,
        linkType: known?.linkType ?? LinkType.unknown,
        latencyMs: known?.latencyMs,
        sinceMs: meta.sinceMs,
        pairedAtMs: meta.pairedAtMs,
      ));
    }
    // The same device can be known twice: once from the paired RPC worker and
    // once from its heartbeat/announcement (different ids, same control
    // endpoint). Collapse those into one node instead of showing it twice.
    final merged = <MeshNodeInfo>[];
    final byEndpoint = <String, int>{};
    for (final n in [self, ...others]) {
      final endpoint = n.controlEndpoint;
      if (endpoint != null && endpoint.isNotEmpty) {
        final i = byEndpoint[endpoint];
        if (i != null) {
          merged[i] = _mergeDuplicateNode(merged[i], n);
          continue;
        }
        byEndpoint[endpoint] = merged.length;
      }
      merged.add(n);
    }
    nodes.assignAll(merged);
    _updateModelHost();
  }

  /// Merges two views of the same device. The id the mesh currently follows
  /// (master) wins; model information is combined.
  MeshNodeInfo _mergeDuplicateNode(MeshNodeInfo a, MeshNodeInfo b) {
    final aFollowed = a.id == masterId.value;
    final bFollowed = b.id == masterId.value;
    final keep = bFollowed && !aFollowed ? b : a;
    final other = identical(keep, a) ? b : a;
    if (!keep.modelLoaded && other.modelLoaded) {
      keep.modelLoaded = true;
      keep.modelName ??= other.modelName;
      keep.modelPath ??= other.modelPath;
    }
    keep.modelName ??= other.modelName;
    keep.modelPath ??= other.modelPath;
    // Both views describe the same device; the one that knows the split wins
    // (they are normally identical, but a worker view may never have it).
    keep.splitSummary ??= other.splitSummary;
    if (!keep.imageModelLoaded && other.imageModelLoaded) {
      keep.imageModelLoaded = true;
      keep.imageModelName ??= other.imageModelName;
      keep.imageModelPath ??= other.imageModelPath;
    }
    keep.imageModelName ??= other.imageModelName;
    keep.imageModelPath ??= other.imageModelPath;
    keep.imageTaesdAvailable =
        keep.imageTaesdAvailable || other.imageTaesdAvailable;
    keep.imageGenerating = keep.imageGenerating || other.imageGenerating;
    keep.imageBackend ??= other.imageBackend;
    // A device is only able to master if both views agree: one of them may
    // be the platform's own "can't" (iPad) while the other is an old peer
    // that never advertised the capability.
    keep.canMaster = keep.canMaster && other.canMaster;
    if (other.systemModels.isNotEmpty) {
      final merged = <String>[...keep.systemModels];
      for (final m in other.systemModels) {
        if (!merged.contains(m)) merged.add(m);
      }
      keep.systemModels = merged;
    }
    if (keep.state != NodeState.online && other.state == NodeState.online) {
      keep.state = NodeState.online;
    }
    return keep;
  }

  /// The node currently hosting the model (master first, any node second).
  void _updateModelHost() {
    MeshNodeInfo? host;
    for (final n in nodes) {
      if (n.online && n.modelLoaded && n.isMaster) host = n;
    }
    host ??= nodes
        .firstWhereOrNull((n) => n.online && n.modelLoaded && n.id != nodeId);
    if (selfHostsModel) {
      final self = nodes.firstWhereOrNull((n) => n.id == nodeId);
      if (self != null && (self.modelLoaded)) host = self;
    }
    modelHost.value = host;

    // No GGUF anywhere? A peer's platform system model can still answer
    // (Gemini Nano / Apple Intelligence). Only used when this device has no
    // system model of its own, so local generation stays preferred.
    MeshNodeInfo? sys;
    for (final n in nodes) {
      if (n.id != nodeId && n.online && n.systemModels.isNotEmpty && n.isMaster) {
        sys = n;
      }
    }
    sys ??= nodes.firstWhereOrNull(
        (n) => n.id != nodeId && n.online && n.systemModels.isNotEmpty);
    if (sys != null && _localSystemModels().isNotEmpty) sys = null;
    systemHost.value = sys;

    _updateImageHost();
  }

  /// The node currently hosting a Stable Diffusion model. Kept separate from
  /// [_updateModelHost]'s text host on purpose.
  void _updateImageHost() {
    MeshNodeInfo? host;
    for (final n in nodes) {
      if (n.online && n.imageModelLoaded && n.isMaster) host = n;
    }
    host ??= nodes.firstWhereOrNull(
        (n) => n.online && n.imageModelLoaded && n.id != nodeId);
    if (selfHostsImage) {
      final self = nodes.firstWhereOrNull((n) => n.id == nodeId);
      if (self != null && self.imageModelLoaded) host = self;
    }
    imageHost.value = host;
  }

  MeshPeerMeta? _metaFor(dynamic worker) {
    final rpc = '${worker.host}:${worker.port}';
    return _peerMeta[rpc] ??
        (worker.id != null
            ? _peerMeta.values
                .cast<MeshPeerMeta?>()
                .firstWhere((m) => m!.id == worker.id,
                    orElse: () => null)
            : null);
  }

  /// Remembers a node learned outside pairing (announcement, heartbeat) so
  /// restarts and elections still know it.
  void _rememberAnnounced(String id, String name, String? controlEndpoint,
      {int? sinceMs}) {
    if (id.isEmpty || id == nodeId) return;
    final existing = _announced[id];
    _announced[id] = MeshPeerMeta(
      id: id,
      name: name,
      controlEndpoint:
          controlEndpoint ?? existing?.controlEndpoint ?? '',
      sinceMs: (sinceMs != null && sinceMs > 0)
          ? sinceMs
          : existing?.sinceMs ??
              DateTime.now().millisecondsSinceEpoch,
      pairedAtMs: existing?.pairedAtMs ??
          DateTime.now().millisecondsSinceEpoch,
    );
    _hive.setSetting('mesh_announced', {
      for (final e in _announced.entries) e.key: e.value.toMap(),
    });
  }

  /// Sets the master this device follows and remembers it across restarts,
  /// so a restarted device rejoins its master instead of becoming one.
  void _followMaster(String? id) {
    masterId.value = id;
    if (id != null && id.isNotEmpty) {
      _hive.setSetting('mesh_master_id', id);
    }
  }

  String _name(String? id) =>
      id == null
          ? '?'
          : id == nodeId
              ? nodeName
              : nodes.firstWhereOrNull((n) => n.id == id)?.name ?? id;

  int _sinceMs() {
    var since = _hive.getSetting<num>('mesh_since_ms');
    if (since == null || since <= 0) {
      since = DateTime.now().millisecondsSinceEpoch;
      _hive.setSetting('mesh_since_ms', since);
    }
    return since.toInt();
  }

  // ── Pairing hooks (called from ClusterService) ─────────────────────────

  /// The master just paired a new device. Register it, tell it about the
  /// mesh, and log the event. [extras] carries the mesh fields from the
  /// device's QR code (node id + control port).
  Future<void> onPeerPaired({
    required String host,
    required int port,
    String? peerNodeId,
    int? peerControlPort,
    String? peerName,
  }) async {
    final rpc = '$host:$port';
    final cport = peerControlPort ?? defaultControlPort;
    final existing = _peerMeta[rpc];
    final now = DateTime.now().millisecondsSinceEpoch;
    final meta = MeshPeerMeta(
      id: peerNodeId ?? existing?.id ?? 'peer-$rpc',
      name: peerName ?? existing?.name ?? rpc,
      controlEndpoint: '$host:$cport',
      sinceMs: existing?.sinceMs ?? now,
      pairedAtMs: existing?.pairedAtMs ?? now,
    );
    _peerMeta[rpc] = meta;
    await _savePeerMeta();
    _log('paired',
        deviceId: meta.id,
        deviceName: meta.name,
        message: 'Paired with ${meta.name} ($rpc)');
    _rebuildNodes();
    await _announceTo(host, cport);
    _runElection(reason: 'new device paired');
    if (selfIsMaster) {
      await _pushMasterChoice(nodeId);
    }
    // A model is already split? Pull the new device in by re-planning.
    final inference = Get.find<InferenceService>();
    if (selfIsMaster && inference.isModelLoaded.value) {
      if (_cooldownOk(_lastRebalanceAt, _rebalanceCooldown)) {
        _lastRebalanceAt = DateTime.now();
        _log('rebalance',
            message: 'New device ${meta.name} paired — reloading the model to '
                'share the load with it');
        await _reloadModel(reason: 'new device ${meta.name} joined');
      } else {
        // Another rebalance just ran; don't skip the new device — retry on
        // the next heartbeat.
        _rebalancePending = true;
      }
    }
  }

  Future<void> onPeerRemoved(String rpcEndpoint) async {
    final meta = _peerMeta.remove(rpcEndpoint);
    if (meta != null) await _savePeerMeta();
    _log('unpaired',
        deviceId: meta?.id,
        deviceName: meta?.name,
        message: 'Removed ${meta?.name ?? rpcEndpoint} from the mesh');
    _rebuildNodes();
  }

  Future<void> _savePeerMeta() => _hive.setSetting('mesh_peer_meta', {
        for (final e in _peerMeta.entries) e.key: e.value.toMap(),
      });

  Future<void> _saveAnnounced() => _hive.setSetting('mesh_announced', {
        for (final e in _announced.entries) e.key: e.value.toMap(),
      });

  /// Forgets a device from the list: drops its announcement cache entry and
  /// saved control metadata. A paired device's cluster worker is removed
  /// separately by ClusterService.
  Future<void> forgetPeer(MeshNodeInfo node) async {
    if (node.id == nodeId) return;
    var changed = _announced.remove(node.id) != null;
    final rpc = node.rpcEndpoint;
    if (rpc != null && _peerMeta.remove(rpc) != null) {
      await _savePeerMeta();
      changed = true;
    }
    if (!changed) return;
    await _saveAnnounced();
    _rebuildNodes();
  }

  /// How long an announced (never paired) peer may stay unreachable before
  /// it is dropped from the device list.
  static const _announcedTtl = Duration(days: 14);

  /// Drops announcement-cache entries of devices that no longer exist: our
  /// own old entries and peers that have been unreachable for a long time.
  /// Paired devices live in ClusterService.workers and are not touched.
  Future<void> _pruneAnnounced() async {
    if (_announced.isEmpty) return;
    final self = await _selfHostAddresses();
    final cutoff =
        DateTime.now().millisecondsSinceEpoch - _announcedTtl.inMilliseconds;
    final stale = <String>[];
    for (final e in _announced.entries) {
      final meta = e.value;
      final host = _endpointHost(meta.controlEndpoint);
      if (host != null && self.contains(host)) {
        stale.add(e.key);
        continue;
      }
      final lastSeen = meta.pairedAtMs > 0 ? meta.pairedAtMs : meta.sinceMs;
      if (lastSeen <= cutoff && await _fetchInfo(meta.controlEndpoint) == null) {
        stale.add(e.key);
      }
    }
    if (stale.isEmpty) return;
    for (final id in stale) {
      _announced.remove(id);
    }
    await _saveAnnounced();
    _rebuildNodes();
    _log('prune', message: 'Removed ${stale.length} stale announced device(s)');
  }

  String? _endpointHost(String endpoint) {
    final separator = endpoint.lastIndexOf(':');
    if (separator <= 0) return null;
    return endpoint.substring(0, separator);
  }

  Future<Set<String>> _selfHostAddresses() async {
    final hosts = <String>{'127.0.0.1', '::1', 'localhost'};
    final wifi = _selfLanAddress();
    if (wifi != null && wifi.isNotEmpty) hosts.add(wifi);
    try {
      for (final iface in await NetworkInterface.list()) {
        for (final addr in iface.addresses) {
          hosts.add(addr.address);
        }
      }
    } catch (_) {}
    return hosts;
  }

  // ── Heartbeat ──────────────────────────────────────────────────────────

  void _startHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = Timer.periodic(_heartbeat, (_) => unawaited(_tick()));
  }

  Future<void> _tick() async {
    // Never let a slow round overlap the next heartbeat: overlapping probes
    // were a source of the mesh flapping between online and offline.
    if (!clusterEnabled.value || _ticking) return;
    _ticking = true;
    try {
      await _refreshLinks();
      await _probePeers();
      if (selfIsMaster) {
        await _announceToPeers();
      } else if (masterId.value != null) {
        // Keep the master's view of us fresh and learn its current address;
        // a worker that restarts rejoins without waiting for discovery.
        await _announceToMaster();
      }
      _runElection(reason: 'heartbeat');
      await _maintainModel();
      _rebuildNodes();
    } finally {
      _ticking = false;
    }
  }

  /// Probes every paired device's RPC and control plane in parallel, tracks
  /// online / offline and logs state changes. A device is only marked
  /// offline after [_failoverAfterMisses] misses, so one slow answer does
  /// not disconnect it in the UI.
  Future<void> _probePeers() async {
    final peers = nodes.where((n) => n.id != nodeId).toList();
    if (peers.isNotEmpty) {
      await Future.wait(peers.map(_probePeer));
      nodes.refresh();
    }
    // Measuring our own latency to the master for the UI.
    final master = nodes.firstWhereOrNull((n) => n.id == masterId.value);
    if (master != null && master.id != nodeId && master.controlEndpoint != null) {
      final sw = Stopwatch()..start();
      final ok = await _ping(master.controlEndpoint!);
      sw.stop();
      if (ok) master.latencyMs = sw.elapsedMilliseconds;
      nodes.refresh();
    }
    // The probe may have taken a host offline or changed what it serves:
    // re-point the chat routing before anyone reads it.
    _updateModelHost();
  }

  Future<void> _probePeer(MeshNodeInfo node) async {
    final cluster = Get.find<ClusterService>();
    final rpc = node.rpcEndpoint;
    var info = await _fetchInfo(node.controlEndpoint);
    // A device of another passcode group is reachable but not ours: don't
    // learn a master or model from it.
    if (info != null && info['unauthorized'] != true && !_sameGroup(info)) {
      info = null;
    }
    final unauthorized = info?['unauthorized'] == true;
    if (unauthorized) {
      _logOnce('auth-${node.id}',
          'Passcode mismatch with ${node.name}: both devices must use the '
          'same mesh passcode');
    }
    var online = info != null ||
        (rpc != null && await cluster.probeEndpoint(rpc));
    final previous = node.state;
    // A peer that was online and misses one probe is often just busy (model
    // generating) or on a Wi-Fi power-save hop. Retry once before counting
    // an offline miss, so a slow answer does not look like a disconnect.
    if (!online && previous == NodeState.online) {
      await Future<void>.delayed(const Duration(milliseconds: 400));
      final retry = await _fetchInfo(node.controlEndpoint);
      if (retry != null && retry['unauthorized'] != true && !_sameGroup(retry)) {
        // Different passcode group: reachable, but not ours.
        online = true;
      } else {
        info = retry ?? info;
        online = info != null ||
            (rpc != null && await cluster.probeEndpoint(rpc));
      }
    }
    if (online) {
      _offlineMisses[node.id] = 0;
      if (previous == NodeState.offline) {
        _log('online',
            deviceId: node.id,
            deviceName: node.name,
            message:
                '${node.name} is back online${info != null ? ' (${info['link'] ?? 'unknown link'})' : ''}');
      }
      node.state = NodeState.online;
    } else {
      final misses = (_offlineMisses[node.id] ?? 0) + 1;
      _offlineMisses[node.id] = misses;
      if (misses >= _failoverAfterMisses && previous != NodeState.offline) {
        node.state = NodeState.offline;
        // Don't keep offering models of a device that stopped answering.
        node.modelLoaded = false;
        node.modelName = null;
        node.imageModelLoaded = false;
        node.imageModelName = null;
        node.imageModelPath = null;
        node.imageTaesdAvailable = false;
        node.imageGenerating = false;
        node.systemModels = const [];
        node.splitSummary = null;
        _log('offline',
            deviceId: node.id,
            deviceName: node.name,
            message: '${node.name} went offline');
      }
      // Keep the last known state until the miss threshold is reached.
      node.latencyMs = null;
      return;
    }
    if (info == null || unauthorized) return;
    final latency = info['latencyMs'];
    if (latency is num && latency > 0) {
      node.latencyMs = latency.toInt();
    }
    // The info answer is authoritative: a model that was unloaded elsewhere
    // must disappear here too, not stay "loaded" forever.
    final loaded = info['modelLoaded'] == true;
    node.modelLoaded = loaded;
    node.modelName =
        loaded ? MeshLogic.normalizeModelName(info['modelName']) : null;
    node.modelPath =
        MeshLogic.normalizeModelName(info['modelPath']) ?? node.modelPath;
    // Image state is authoritative too: a model unloaded on the host must
    // vanish here instead of staying selectable forever. Older peers send no
    // image fields at all and simply count as non-hosts.
    final imageLoaded = info['imageModelLoaded'] == true;
    node.imageModelLoaded = imageLoaded;
    node.imageModelName =
        imageLoaded ? MeshLogic.normalizeModelName(info['imageModelName']) : null;
    node.imageModelPath =
        imageLoaded ? MeshLogic.normalizeModelName(info['imageModelPath']) : null;
    node.imageTaesdAvailable = info['imageTaesdAvailable'] == true;
    node.imageGenerating = info['imageGenerating'] == true;
    node.imageBackend = MeshLogic.normalizeModelName(info['imageBackend']);
    // Older peers send neither field: keep what an announce taught us then.
    if (info.containsKey('systemAi')) {
      node.systemModels = MeshLogic.systemModelsFrom(info['systemAi']);
    }
    node.splitSummary = MeshLogic.mergeSplitSummary(
      hasField: info.containsKey('split'),
      value: info['split'],
      known: node.splitSummary,
    );
    // Older peers don't send it: keep the known value then, so a false
    // learned from an announcement isn't reset to true by a short answer.
    if (info.containsKey('canMaster')) {
      node.canMaster = info['canMaster'] == true;
    }
    _rememberAnnounced(
        (info['id'] as String?) ?? node.id,
        (info['name'] as String?) ?? node.name,
        node.controlEndpoint,
        sinceMs: (info['sinceMs'] as num?)?.toInt());
    if (info['isMaster'] == true && masterId.value == null) {
      _followMaster(node.id);
    }
  }

  /// Logs a message at most once per key (e.g. a passcode mismatch).
  void _logOnce(String key, String message) {
    if (!_loggedOnce.add(key)) return;
    _log('security', message: message);
  }

  Future<Map<String, dynamic>?> _fetchInfo(String? endpoint) async {
    if (endpoint == null) return null;
    try {
      final client = HttpClient()..connectionTimeout = _probeTimeout;
      final req = await client
          .getUrl(Uri.parse('http://$endpoint/mesh/info'))
          .timeout(_probeTimeout);
      _signRequest(req, const []);
      final res = await req.close().timeout(_probeTimeout);
      final body = await res.transform(utf8.decoder).join();
      client.close(force: true);
      // The device answered but rejected our passcode: it is reachable, just
      // not trusted. Report that instead of treating it as offline.
      if (res.statusCode == HttpStatus.unauthorized) {
        return {'unauthorized': true};
      }
      if (res.statusCode != 200) return null;
      final map = jsonDecode(body);
      return map is Map<String, dynamic>
          ? map
          : Map<String, dynamic>.from(map as Map);
    } catch (_) {
      return null;
    }
  }

  /// Whether a control-plane answer comes from the same passcode group.
  /// Older peers don't advertise their group: they are trusted while we have
  /// a passcode, and ignored when we are the open group.
  bool _sameGroup(Map<dynamic, dynamic> info) {
    final group = info['groupId'] as String?;
    if (_passcodeKey == null) return group == null || group.isEmpty;
    return group == null || group == _groupId;
  }

  Future<bool> _ping(String endpoint) async {
    try {
      final client = HttpClient()..connectionTimeout = _probeTimeout;
      final req = await client
          .getUrl(Uri.parse('http://$endpoint/mesh/ping'))
          .timeout(_probeTimeout);
      _signRequest(req, const []);
      final res = await req.close().timeout(_probeTimeout);
      await res.drain();
      client.close(force: true);
      return res.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  // ── Election & self-healing ────────────────────────────────────────────

  /// Deterministic re-election plus failover/rebalance decisions.
  void _runElection({required String reason}) {
    if (!clusterEnabled.value) return;
    final current = masterId.value;
    // Keep a master that is merely not probed yet (unknown) instead of
    // stealing mastership on every restart. Only a master that missed its
    // heartbeats (offline) is replaced — or one whose platform cannot host a
    // split (an iPad that still holds the old master id).
    final currentKnown =
        current == null ? null : nodes.firstWhereOrNull((n) => n.id == current);
    final currentCantMaster = currentKnown != null &&
        currentKnown.online &&
        !currentKnown.canMaster;
    if (current != null &&
        current != nodeId &&
        preferredMaster == null &&
        !currentCantMaster &&
        _nodeById(current).state != NodeState.offline) {
      return;
    }
    final previous = masterId.value;
    final elected = MeshLogic.electMaster(
      nodes: nodes,
      selfId: nodeId,
      preferredId: preferredMaster,
      excludedIds: {
        for (final n in nodes)
          if (!_mayHost(n)) n.id,
      },
    );
    if (elected != null && elected != masterId.value) {
      _followMaster(elected);
      if (elected == nodeId &&
          previous != null &&
          previous != nodeId &&
          !selfHostsModel) {
        _pendingMasterReload = false;
        unawaited(_reloadModel(reason: 'failover (master was lost)'));
      }
      _log(elected == nodeId ? 'master' : 'master',
          deviceId: elected,
          deviceName: _name(elected),
          message: elected == nodeId
              ? 'This device took over as master ($reason)'
              : '${_name(elected)} is the master now ($reason)');
    } else if (elected == null && masterId.value != null) {
      _log('offline',
          deviceId: masterId.value,
          deviceName: _name(masterId.value),
          message: 'No online master candidate right now');
    }
  }

  bool _mayHost(MeshNodeInfo node) {
    if (node.id == nodeId) {
      // Hosting a split needs the master role, which iPads don't have.
      return ClusterService.canBeMaster && localPolicy.value.contributes;
    }
    if (!node.canMaster) return false;
    if (node.linkType == LinkType.tailscaleMobile ||
        node.linkType == LinkType.cellular) {
      return false;
    }
    // A device that offers no worker, model or system model cannot host the
    // model. Letting it be master only produces takeovers and churn.
    return node.rpcEndpoint != null ||
        node.modelLoaded ||
        node.systemModels.isNotEmpty;
  }

  /// Master-side maintenance: keep the model healthy across device changes.
  Future<void> _maintainModel() async {
    if (!clusterEnabled.value || _reloading) return;
    final inference = Get.find<InferenceService>();
    final cluster = Get.find<ClusterService>();
    final masterOffline =
        masterId.value != null && !_nodeById(masterId.value).online;

    // ── I am the master ────────────────────────────────────────────────
    if (selfIsMaster) {
      // A worker disappeared while the model is split? Reload the model
      // over the remaining devices (self-healing rebalance).
      final lostWorkers = nodes
          .where((n) =>
              n.id != nodeId &&
              n.rpcEndpoint != null &&
              n.state == NodeState.offline &&
              cluster.workers.any((w) => '${w.host}:${w.port}' == n.rpcEndpoint))
          .toList();
      final holdingModel = inference.isModelLoaded.value;
      final needsRebalance = (holdingModel && lostWorkers.isNotEmpty &&
              cluster.split.isNotEmpty) ||
          (_rebalancePending && holdingModel);
      if (needsRebalance && _cooldownOk(_lastRebalanceAt, _rebalanceCooldown)) {
        _lastRebalanceAt = DateTime.now();
        _rebalancePending = false;
        if (lostWorkers.isNotEmpty) {
          _log('rebalance',
              message:
                  'Reloading the model without ${lostWorkers.map((n) => n.name).join(', ')}');
        }
        await _reloadModel(
            reason: lostWorkers.isNotEmpty
                ? 'rebalance after ${lostWorkers.map((n) => n.name).join(', ')} went offline'
                : 'rebalance to include the newly paired device');
      }
      // The model isn't loaded but this master should host one (it claimed
      // after a failover, or the user picked this device as master): load it.
      if (!holdingModel && !inference.isLoadingModel.value) {
        if (_pendingMasterReload) {
          _pendingMasterReload = false;
          await _reloadModel(reason: 'master reload after takeover');
        }
      }
      return;
    }

    // ── Someone else is master ─────────────────────────────────────────
    // Handover: a new master has the model running — free our copy so the
    // previous host's memory isn't wasted. Chats route to the master.
    if (!selfIsMaster && inference.isModelLoaded.value) {
      final master = _nodeById(masterId.value);
      if (master.online &&
          master.id != nodeId &&
          master.modelLoaded &&
          !inference.isGenerating.value &&
          _cooldownOk(_lastHandoverAt, _rebalanceCooldown)) {
        _lastHandoverAt = DateTime.now();
        _log('rebalance',
            message:
                'Handing the model over to ${master.name} — unloading here');
        await inference.unloadModel();
        _rebuildNodes();
        return;
      }
    }

    if (masterOffline && _cooldownOk(_lastFailoverAt, _rebalanceCooldown)) {
      // A master id that is not even in the node list (stale after a
      // reinstall) is never probed, so its miss counter never grows: treat
      // it as already lost instead of following a ghost forever.
      final masterKnown = nodes.any((n) => n.id == masterId.value);
      final misses = masterKnown
          ? (_offlineMisses[masterId.value] ?? 0)
          : _failoverAfterMisses;
      if (misses >= _failoverAfterMisses) {
        _lastFailoverAt = DateTime.now();
        final target = MeshLogic.failoverTarget(
            nodes: nodes, selfId: nodeId, preferredId: preferredMaster);
        if (target == nodeId && _mayHost(selfNode ?? _selfPlaceholder())) {
          _log('failover',
              deviceId: nodeId,
              deviceName: nodeName,
              message: 'Master was lost — this device takes over and '
                  'reloads the model');
          _followMaster(nodeId);
          _pendingMasterReload = true;
          await _reloadModel(reason: 'failover (master was lost)');
        } else if (target != null) {
          // Follow the best remaining candidate instead of only logging it:
          // otherwise every node keeps pointing at the lost master.
          _log('failover',
              deviceId: target,
              deviceName: _name(target),
              message: 'Master was lost — following ${_name(target)}');
          _followMaster(target);
        }
      }
    }
  }

  MeshNodeInfo _selfPlaceholder() => MeshNodeInfo(
      id: nodeId,
      name: nodeName,
      state: NodeState.online,
      linkType: localLink.value,
      sinceMs: _sinceMs(),
      pairedAtMs: 0);

  /// A model file this device could load: its own last-used path, or any
  /// online peer's path that also exists on this device (shared disk).
  String? _findReloadableModel() {
    final own = _hive.getSetting<String>(AppConstants.keyLocalModelPath);
    if (own != null && File(own).existsSync()) return own;
    for (final n in nodes.where((n) => n.id != nodeId)) {
      final p = n.modelPath;
      if (p != null && File(p).existsSync()) return p;
    }
    return null;
  }

  bool _cooldownOk(DateTime? last, Duration cooldown) =>
      last == null || DateTime.now().difference(last) > cooldown;

  /// Makes sure the mesh view contains the master as a followable node, even
  /// though it isn't one of this device's RPC workers.
  void _adoptMasterNode(String id, String name, String endpoint) {
    _rememberAnnounced(
        id, name, endpoint == 'unknown' ? null : endpoint);
    if (endpoint != 'unknown') {
      // Remember where the master lives so a restart can announce there.
      unawaited(_setMasterEndpoint(endpoint));
    }
    final existing = nodes.firstWhereOrNull((n) => n.id == id);
    if (existing != null) {
      existing.name = name;
      if (endpoint != 'unknown') existing.controlEndpoint = endpoint;
      nodes.refresh();
      return;
    }
    nodes.add(MeshNodeInfo(
      id: id,
      name: name,
      controlEndpoint: endpoint == 'unknown' ? null : endpoint,
      state: NodeState.unknown,
      sinceMs: 0,
      pairedAtMs: DateTime.now().millisecondsSinceEpoch,
    ));
  }

  MeshNodeInfo _nodeById(String? id) =>
      nodes.firstWhereOrNull((n) => n.id == id) ??
      MeshNodeInfo(id: '?', name: '?', state: NodeState.offline, sinceMs: 0, pairedAtMs: 0);

  /// Reloads the currently selected model so the new split applies.
  Future<void> _reloadModel({required String reason}) async {
    final inference = Get.find<InferenceService>();
    if (_reloading || inference.isLoadingModel.value) return;
    final path = _findReloadableModel();
    if (path == null) {
      _log('error',
          message:
              'Cannot reload the model ($reason): the model file is not on '
              'this device. Copy it with "Models on LAN" and try again.');
      return;
    }
    _reloading = true;
    try {
      _log('rebalance', message: 'Reloading model ($reason)…');
      final result = await inference.loadModel(path,
          modelName: _hive.getSetting<String>(AppConstants.keyLocalModelName));
      // Judge by the actual state: a failed engine load returns its message,
      // which doesn't necessarily start with "ERROR".
      final ok = inference.isModelLoaded.value;
      _log(ok ? 'rebalance' : 'error',
          message: ok
              ? 'Model reloaded ($reason): ${inference.loadedModelName.value}'
              : 'Model reload failed ($reason): $result');
      if (ok) {
        await _announceToPeers(modelPathOverride: path);
      }
    } catch (e) {
      _log('error', message: 'Model reload failed: $e');
    } finally {
      _reloading = false;
      _rebuildNodes();
    }
  }

  // ── Links (network analysis) ───────────────────────────────────────────

  /// Classifies this device's own network attachment.
  Future<void> _refreshLinks() async {
    var hasWifi = false, hasEthernet = false, hasTailscale = false,
        hasCellular = false;
    String? lanAddress;
    var bestScore = -1000;
    // Pick the address other devices can actually reach: a real private LAN
    // address beats VPN/tunnel interfaces (wg, tun, zt, 192.0.0.x …).
    void consider(String name, String? addr) {
      if (addr == null) return;
      var score = 0;
      if (_isPrivateIPv4(addr)) score += 10;
      if (name.startsWith('wlan') || name.startsWith('wl') ||
          (name == 'en0' && Platform.isIOS)) {
        score += 3;
      } else if (name.startsWith('eth') ||
          name.startsWith('en') ||
          name.startsWith('enp') ||
          name.startsWith('usb')) {
        score += 2;
      }
      if (_isVpnInterface(name) || addr.startsWith('100.')) score -= 20;
      if (score > bestScore) {
        bestScore = score;
        lanAddress = addr;
      }
    }

    try {
      final interfaces =
          await NetworkInterface.list(type: InternetAddressType.IPv4);
      for (final i in interfaces) {
        final name = i.name.toLowerCase();
        final addr = i.addresses.isEmpty ? null : i.addresses.first.address;
        if (name.startsWith('lo')) continue;
        if (name.startsWith('tailscale') ||
            name.startsWith('ts') ||
            (addr?.startsWith('100.') ?? false)) {
          hasTailscale = true;
          consider(name, addr);
          continue;
        }
        if (name.startsWith('wlan') ||
            name.startsWith('wl') ||
            name.startsWith('en0') && Platform.isIOS) {
          hasWifi = true;
          consider(name, addr);
        } else if (name.startsWith('eth') ||
            name.startsWith('en') ||
            name.startsWith('enp') ||
            name.startsWith('usb')) {
          hasEthernet = true;
          consider(name, addr);
        } else if (name.startsWith('rmnet') ||
            name.startsWith('ccmni') ||
            name.startsWith('pdp') ||
            name.startsWith('wwan')) {
          hasCellular = true;
        } else {
          // Unknown interface (e.g. VPN bridges) — only used as a fallback.
          consider(name, addr);
        }
      }
    } catch (_) {}
    _ifaceHasWifi = hasWifi;
    _ifaceHasEthernet = hasEthernet;
    _ifaceHasTailscale = hasTailscale;
    _ifaceHasCellular = hasCellular;
    final mobile = MeshLogic.isMobileLink(
        hasWifi: hasWifi,
        hasEthernet: hasEthernet,
        hasTailscale: hasTailscale,
        hasCellular: hasCellular);
    final next = mobile
        ? (hasTailscale ? LinkType.tailscaleMobile : LinkType.cellular)
        : hasEthernet
            ? LinkType.ethernet
            : hasWifi
                ? LinkType.wifi
                : hasTailscale
                    ? LinkType.tailscale
                    : LinkType.unknown;
    if (localLink.value != next) {
      final label = _linkLabel(next);
      _log('link',
          message: 'This device is connected via $label');
      localLink.value = next;
    } else {
      localLink.value = next;
    }
    final cluster = Get.find<ClusterService>();
    final previousAddress = cluster.wifiAddress.value;
    final newAddress = lanAddress;
    if (newAddress != null && previousAddress != newAddress) {
      cluster.wifiAddress.value = newAddress;
      // A new Wi-Fi/VPN/hotspot means every remembered endpoint may be
      // stale: look for the mesh again right away instead of waiting for
      // the next broadcast that may never arrive.
      if (previousAddress != null && clusterEnabled.value) {
        unawaited(_onNetworkChanged(previousAddress, newAddress));
      }
    }
    unawaited(_applyLocalPolicy());
  }

  /// Re-announces and restarts discovery after this device changed network.
  Future<void> _onNetworkChanged(String from, String to) async {
    _log('link',
        message: 'Network changed ($from → $to) — looking for the mesh again');
    _lastDiscoveryAt.clear();
    _autoconnectIdle = 0;
    _autoconnectActivity = true;
    await _restartDiscovery();
    await _announceToMaster();
    if (autoconnect.value) await _rejoinKnownPeers();
    _noteAutoconnectActivity();
  }

  /// RFC 1918 address (10/8, 172.16/12, 192.168/16): reachable on a home LAN.
  static bool _isPrivateIPv4(String addr) {
    final parts = addr.split('.');
    if (parts.length != 4) return false;
    final a = int.tryParse(parts[0]);
    final b = int.tryParse(parts[1]);
    if (a == null || b == null) return false;
    return a == 10 ||
        (a == 192 && b == 168) ||
        (a == 172 && b >= 16 && b <= 31);
  }

  static bool _isVpnInterface(String name) {
    final n = name.toLowerCase();
    return n.startsWith('wg') ||
        n.startsWith('tun') ||
        n.startsWith('tap') ||
        n.startsWith('zt') ||
        n.contains('tailscale') ||
        n.contains('zerotier') ||
        n.contains('vpn');
  }

  LinkType _classifyPeerLink(String host) {
    // CGNAT range: Tailscale node addresses.
    if (host.startsWith('100.')) {
      return MeshLogic.isMobileLink(
              hasWifi: _ifaceHasWifi,
              hasEthernet: _ifaceHasEthernet,
              hasTailscale: _ifaceHasTailscale,
              hasCellular: _ifaceHasCellular)
          ? LinkType.tailscaleMobile
          : LinkType.tailscale;
    }
    return localLink.value == LinkType.tailscaleMobile
        ? LinkType.tailscaleMobile
        : localLink.value;
  }

  bool _ifaceHasWifi = false,
      _ifaceHasEthernet = false,
      _ifaceHasTailscale = false,
      _ifaceHasCellular = false;

  String _linkLabel(LinkType t) => switch (t) {
        LinkType.ethernet => 'Ethernet',
        LinkType.wifi => 'Wi-Fi',
        LinkType.tailscale => 'Tailscale',
        LinkType.tailscaleMobile => 'Tailscale over mobile data',
        LinkType.cellular => 'Mobile data',
        LinkType.unknown => 'an unknown network',
      };

  /// Applies the contribution policy: on a mobile/Tailscale link this device
  /// stops lending compute while the model can still run on the others.
  Future<void> _applyLocalPolicy() async {
    final next = MeshLogic.localPolicy(
        mobileLink: localLink.value == LinkType.tailscaleMobile ||
            localLink.value == LinkType.cellular,
        clusterEnabled: clusterEnabled.value);
    final previous = localPolicy.value;
    localPolicy.value = next;
    if (previous.contribution != next.contribution && clusterEnabled.value) {
      _log('contribution',
          message: next.contributes
              ? 'This device contributes compute again'
              : next.reason);
      await _updateContribution(next.contributes);
    }
  }

  Future<void> _updateContribution(bool contribute) async {
    final cluster = Get.find<ClusterService>();
    if (contribute) {
      if (!cluster.worker.value.running &&
          ClusterService.canBeWorker) {
        await cluster.startWorker();
      }
      if (cluster.localWeight.value == 0) {
        cluster.localWeight.value = 100;
        await _hive.setSetting(
            AppConstants.keyClusterLocalWeight, 100.0);
      }
    } else {
      // Contribute nothing: stop the worker and take no local share, as
      // long as the model still fits without this device (the planner
      // falls back to this device's memory if it wouldn't).
      await cluster.stopWorker();
      cluster.localWeight.value = 0;
      await _hive.setSetting(AppConstants.keyClusterLocalWeight, 0.0);
    }
  }

  String? _selfLanAddress() {
    final cluster = Get.find<ClusterService>();
    return cluster.wifiAddress.value;
  }

  int _workerPort() {
    final envPort =
        int.tryParse(Platform.environment['PRIVATELM_WORKER_PORT'] ?? '');
    return envPort ?? 50052;
  }

  int _freeRamMb() {
    try {
      final cluster = Get.find<ClusterService>();
      final cpu = cluster.localCpuDevice.value;
      return (cpu?.freeMemoryBytes ?? 0) ~/ (1024 * 1024);
    } catch (_) {
      return 0;
    }
  }

  /// Whether this device's platform can run Stable Diffusion (Android FFI or
  /// iOS method channel).
  bool get _canHostImage =>
      Get.isRegistered<LocalImageService>() && LocalImageService.canHostImage;

  /// Image-generation state as advertised over /mesh/info, /mesh/announce and
  /// /mesh/set-master. Independent of the text model fields so both kinds of
  /// host can coexist on one device.
  Map<String, dynamic> _imageAdvert() {
    final localImage = Get.isRegistered<LocalImageService>()
        ? Get.find<LocalImageService>()
        : null;
    final loaded = localImage?.isModelLoaded.value ?? false;
    final rawName = loaded
        ? MeshLogic.normalizeModelName(localImage?.loadedModelName.value)
        : null;
    // Never advertise helper files (TAESD/VAE) as models of their own.
    final name = rawName != null && !MeshLogic.isAuxiliaryImageFile(rawName)
        ? rawName
        : null;
    return {
      'imageModelLoaded': name != null,
      'imageModelName': name,
      'imageModelPath': name != null ? localImage?.lastModelPath : null,
      'imageTaesdAvailable': localImage?.taesdAvailable.value ?? false,
      'imageGenerating': localImage?.isGenerating.value ?? false,
      // Null means "this platform cannot host image models" and is what the
      // pickers filter on.
      'imageBackend': _canHostImage
          ? (localImage?.currentBackend.value.name ?? 'cpu')
          : null,
    };
  }

  // ── Control plane ──────────────────────────────────────────────────────

  Future<void> _startControlServer() async {
    if (_controlServer != null) return;
    final server = await HttpServer.bind(
        InternetAddress.anyIPv4, controlPort);
    _controlServer = server;
    server.listen(_handleControlRequest, onError: (_) {});
    _log('cluster', message: 'Control plane listening on port $controlPort');
  }

  Future<void> _handleControlRequest(HttpRequest request) async {
    try {
      final path = request.uri.path;
      final bodyBytes = await _readBodyBytes(request);
      if (!_authorized(request, bodyBytes)) {
        await _json(request, {'error': 'unauthorized'},
            status: HttpStatus.unauthorized);
        return;
      }
      final body = _decodeJson(bodyBytes);
      switch (path) {
        case '/mesh/info':
        case '/mesh/ping':
          await _json(request, _infoJson());
        case '/mesh/log':
          await _json(request, {
            'events': [
              for (final e in recentEvents(limit: 100)) e.toMap(),
            ],
          });
        case '/mesh/announce':
          await _handleAnnounce(request, body);
        case '/mesh/set-master':
          await _handleSetMaster(request, body);
        case '/mesh/settings':
          await _handleSettings(request, body);
        case '/mesh/pair':
          await _handlePair(request, body);
        case '/mesh/load':
          await _handleLoad(request, body);
        case '/mesh/load-image':
          await _handleLoadImage(request, body);
        case '/mesh/unload-image':
          await _handleUnloadImage(request, body);
        case '/mesh/unload':
          await _handleUnload(request, body);
        case '/mesh/chat':
          await _handleChat(request, body);
        case '/mesh/image':
          await _handleImage(request, body);
        case '/mesh/metrics':
          await _json(request, await _metricsJson());
        case '/mesh/tasks':
          await _json(request, {'tasks': [for (final t in _tasks()) t.toMap()]});
        case '/mesh/locks':
          await _json(request, {'locks': [for (final l in _effectiveLocks()) l.toMap()]});
        case '/mesh/lock':
          await _handleLockAcquire(request, body);
        case '/mesh/unlock':
          await _handleUnlock(request, body);
        case '/mesh/lock-renew':
          await _handleLockRenew(request, body);
        default:
          await _json(request, {'error': 'not found'},
              status: HttpStatus.notFound);
      }
    } catch (e) {
      try {
        await _json(request, {'error': '$e'},
            status: HttpStatus.internalServerError);
      } catch (_) {}
    }
  }

  /// Checks the HMAC headers on a control-plane request. Without a passcode
  /// the mesh keeps its old open behaviour; with one, every request must be
  /// signed with the passcode-derived key and carry a fresh nonce.
  bool _authorized(HttpRequest request, List<int> body) {
    final key = _passcodeKey;
    if (key == null) return true;
    final node = request.headers.value('x-plm-node');
    final ts = int.tryParse(request.headers.value('x-plm-ts') ?? '');
    final nonce = request.headers.value('x-plm-nonce');
    final signature = request.headers.value('x-plm-sig');
    if (node == null ||
        node.isEmpty ||
        ts == null ||
        nonce == null ||
        signature == null) {
      return false;
    }
    if (!MeshSecurity.verify(
      key: key,
      nodeId: node,
      tsMs: ts,
      nonce: nonce,
      method: request.method,
      path: request.uri.path,
      body: body,
      signature: signature,
    )) {
      return false;
    }
    return _replay.accept(nodeId: node, nonce: nonce, tsMs: ts);
  }

  /// Adds the passcode-derived HMAC headers to an outgoing request.
  void _signRequest(HttpClientRequest request, List<int> body) {
    final key = _passcodeKey;
    if (key == null) return;
    final ts = DateTime.now().millisecondsSinceEpoch;
    final nonce = MeshSecurity.newNonce();
    final signature = MeshSecurity.sign(
      key: key,
      nodeId: nodeId,
      tsMs: ts,
      nonce: nonce,
      method: request.method,
      path: request.uri.path,
      body: body,
    );
    request.headers
      ..set('x-plm-node', nodeId)
      ..set('x-plm-ts', '$ts')
      ..set('x-plm-nonce', nonce)
      ..set('x-plm-sig', signature);
  }

  Map<String, dynamic> _infoJson() {
    final hasInference = Get.isRegistered<InferenceService>();
    final inference = hasInference ? Get.find<InferenceService>() : null;
    final cluster = Get.find<ClusterService>();
    return {
      'id': nodeId,
      'name': nodeName,
      'master': masterId.value,
      'groupId': _groupId ?? '',
      'clusterEnabled': clusterEnabled.value,
      'isMaster': selfIsMaster,
      'modelLoaded': inference?.isModelLoaded.value ?? false,
      'modelName': inference?.loadedModelName.value ?? '',
      'rpcEndpoint': cluster.worker.value.running
          ? '${_selfLanAddress() ?? ''}:${_workerPort()}'
          : null,
      'controlEndpoint': '${_selfLanAddress() ?? '127.0.0.1'}:$controlPort',
      'link': _linkLabel(localLink.value),
      'canMaster': ClusterService.canBeMaster,
      'latencyMs': null,
      'freeRamMb': _freeRamMb(),
      'sinceMs': _sinceMs(),
      'generating': inference?.isGenerating.value ?? false,
      // Lets a remote client tell "loading" apart from "no model".
      'loading': inference?.isLoadingModel.value ?? false,
      'loadingModel': inference?.loadingModelName.value ?? '',
      'split': cluster.splitSummary,
      'modelHost': modelHost.value?.controlEndpoint,
      ..._imageAdvert(),
      // Where this device's currently selected model file lives. Peers use
      // it after a master failover to reload the model on their side (works
      // on a shared disk, or as a hint for "Models on LAN").
      'modelPath': _modelPath(),
      // ── Resource dashboard extensions ────────────────────────────────
      'kind': _selfKind().name,
      'systemAi': _systemAiJson(),
      'tasks': [for (final t in _tasks()) t.toMap()],
      'locks': [for (final l in _effectiveLocks()) l.toMap()],
      'storage': _storageSummary(),
    };
  }

  /// The platform's built-in models this device offers to the mesh
  /// (Gemini Nano on Android, Apple Intelligence on Apple devices).
  ///
  /// Only an *available* model is listed: a model that is missing or still
  /// downloading would only route chats into a 503.
  Map<String, dynamic>? _systemAiJson() {
    if (!Get.isRegistered<SystemAiService>()) return null;
    final service = Get.find<SystemAiService>();
    if (!service.isSupportedPlatform) return null;
    final availability = service.availability.value;
    final available = availability?.available ?? false;
    return {
      'engine': service.platformEngineName,
      'available': available,
      'downloadable': availability?.downloadable ?? false,
      'status': availability?.status ?? 'unknown',
      'models': [if (available) service.platformEngineName],
    };
  }

  List<String> _localSystemModels() {
    final models = _systemAiJson()?['models'];
    return models is List ? [for (final m in models) '$m'] : const [];
  }

  String? _modelPath() {
    try {
      final inference = Get.find<InferenceService>();
      if (!inference.isModelLoaded.value) return null;
      return _hive.getSetting<String>(AppConstants.keyLocalModelPath);
    } catch (_) {
      return null;
    }
  }

  Future<void> _handleAnnounce(HttpRequest request, Map<String, dynamic> body) async {
    final senderId = body['id'] as String?;
    final senderName = (body['name'] as String?) ?? senderId ?? 'unknown';
    final senderMaster = body['master'] as String?;
    if (senderId == null) {
      await _json(request, {'error': 'id required'},
          status: HttpStatus.badRequest);
      return;
    }
    // The sender may not know its own LAN address yet (it reports 127.0.0.1
    // when no interface address was resolved). The socket's source address is
    // always the one that reached us, so use it instead.
    final remoteHost = request.connectionInfo?.remoteAddress.address;
    var senderEndpoint = body['controlEndpoint'] as String?;
    if (senderEndpoint == null ||
        senderEndpoint.startsWith('127.') ||
        senderEndpoint.startsWith('localhost')) {
      final port = int.tryParse(senderEndpoint?.split(':').last ?? '') ??
          defaultControlPort;
      if (remoteHost != null && remoteHost.isNotEmpty) {
        senderEndpoint = '$remoteHost:$port';
      }
    }
    // Learn/refresh the sender.
    _rememberAnnounced(senderId, senderName, senderEndpoint,
        sinceMs: (body['sinceMs'] as num?)?.toInt());
    final loaded = body['modelLoaded'] == true;
    final senderModelName =
        loaded ? MeshLogic.normalizeModelName(body['modelName']) : null;
    final senderModelPath =
        loaded ? MeshLogic.normalizeModelName(body['modelPath']) : null;
    final senderSystemModels = MeshLogic.systemModelsFrom(body['systemAi']);
    final imageLoaded = body['imageModelLoaded'] == true;
    final senderImageName =
        imageLoaded ? MeshLogic.normalizeModelName(body['imageModelName']) : null;
    final senderImagePath =
        imageLoaded ? MeshLogic.normalizeModelName(body['imageModelPath']) : null;
    final senderImageBackend =
        MeshLogic.normalizeModelName(body['imageBackend']);
    final known = nodes.firstWhereOrNull((n) => n.id == senderId);
    if (known != null) {
      known.state = NodeState.online;
      known.name = senderName;
      known.modelLoaded = loaded;
      // Older peers don't send these fields: keep what the probe learned
      // instead of erasing it on every announce.
      if (!loaded) {
        known.modelName = null;
      } else if (body.containsKey('modelName')) {
        known.modelName = senderModelName;
      }
      if (senderModelPath != null) known.modelPath = senderModelPath;
      if (body.containsKey('systemAi')) {
        known.systemModels = senderSystemModels;
      }
      known.splitSummary = MeshLogic.mergeSplitSummary(
        hasField: body.containsKey('split'),
        value: body['split'],
        known: known.splitSummary,
      );
      known.imageModelLoaded = senderImageName != null;
      known.imageModelName = senderImageName;
      known.imageModelPath = senderImagePath;
      known.imageTaesdAvailable = body['imageTaesdAvailable'] == true;
      known.imageGenerating = body['imageGenerating'] == true;
      if (body.containsKey('imageBackend')) {
        known.imageBackend = senderImageBackend;
      }
      // Only a sender that advertises the field can lower the capability;
      // older peers keep their default (true) and stay electable as before.
      if (body.containsKey('canMaster')) {
        known.canMaster = body['canMaster'] == true;
      }
      if (senderEndpoint != null) known.controlEndpoint = senderEndpoint;
      nodes.refresh();
    } else {
      nodes.add(MeshNodeInfo(
        id: senderId,
        name: senderName,
        controlEndpoint: senderEndpoint,
        state: NodeState.online,
        modelLoaded: loaded,
        modelName: senderModelName,
        modelPath: senderModelPath,
        splitSummary: MeshLogic.normalizeModelName(body['split']),
        imageModelLoaded: senderImageName != null,
        imageModelName: senderImageName,
        imageModelPath: senderImagePath,
        imageTaesdAvailable: body['imageTaesdAvailable'] == true,
        imageGenerating: body['imageGenerating'] == true,
        imageBackend: senderImageBackend,
        canMaster: body['canMaster'] != false,
        systemModels: senderSystemModels,
        sinceMs: (body['sinceMs'] as num?)?.toInt() ?? 0,
        pairedAtMs: DateTime.now().millisecondsSinceEpoch,
      ));
    }
    // The sender may just have started offering a system model (or dropped
    // one): re-point chat routing before anyone reads it, don't wait for the
    // next probe.
    _updateModelHost();
    _log('online',
        deviceId: senderId,
        deviceName: senderName,
        message: '$senderName announced itself');
    // Follow the sender's master when its claim is the better one. The
    // comparison is deterministic, so two devices that both think they are
    // master don't adopt each other and stop electing.
    final senderSince = (body['sinceMs'] as num?)?.toInt() ?? 0;
    if (senderMaster != null && senderMaster.isNotEmpty) {
      final next = MeshLogic.resolveMaster(
        selfId: nodeId,
        selfSinceMs: _sinceMs(),
        currentMasterId: masterId.value,
        claimedMasterId: senderMaster,
        claimedById: senderId,
        preferredId: preferredMaster,
        claimedSinceMs: senderMaster == senderId
            ? senderSince
            : _nodeById(senderMaster).sinceMs,
        currentSinceMs: _nodeById(masterId.value).sinceMs,
      );
      if (next == senderMaster) {
        _adoptMasterNode(
            senderMaster,
            senderMaster == senderId ? senderName : _name(senderMaster),
            senderMaster == senderId
                ? (senderEndpoint ?? 'unknown')
                : 'unknown');
      }
      if (next != null && next != masterId.value) {
        _followMaster(next);
        _log('master',
            deviceId: next,
            deviceName: _name(next),
            message: '${_name(next)} is the master of this mesh');
      }
    }
    // Remember where our master's control plane lives so we can announce to
    // it again after a restart.
    if (senderMaster == senderId && senderEndpoint != null) {
      await _setMasterEndpoint(senderEndpoint);
    }
    // The master's model file is a failover hint for this device. A worker's
    // path must never overwrite the model this device itself would reload.
    if (senderMaster == senderId &&
        senderId != nodeId &&
        !selfIsMaster &&
        senderModelPath != null) {
      await _hive.setSetting(
          AppConstants.keyLocalModelPath, senderModelPath);
      if (senderModelName != null) {
        await _hive.setSetting(
            AppConstants.keyLocalModelName, senderModelName);
      }
    }
    await _json(request, _infoJson());
  }

  Future<void> _handleSetMaster(HttpRequest request, Map<String, dynamic> body) async {
    final id = body['id'] as String?;
    final by = body['by'] as String?;
    if (id == null) {
      await _json(request, {'error': 'id required'},
          status: HttpStatus.badRequest);
      return;
    }
    await _hive.setSetting('mesh_master_pref', id);
    _followMaster(id);
    if (by != null) {
      final source = nodes.firstWhereOrNull((n) => n.id == by);
      if (source != null) {
        source.modelLoaded = body['modelLoaded'] == true;
        source.modelName = source.modelLoaded
            ? MeshLogic.normalizeModelName(body['modelName'])
            : null;
        source.modelPath =
            MeshLogic.normalizeModelName(body['modelPath']) ?? source.modelPath;
        final imageName = MeshLogic.normalizeModelName(body['imageModelName']);
        source.imageModelLoaded =
            body['imageModelLoaded'] == true && imageName != null;
        source.imageModelName = source.imageModelLoaded ? imageName : null;
        source.imageModelPath = source.imageModelLoaded
            ? MeshLogic.normalizeModelName(body['imageModelPath'])
            : null;
        source.imageTaesdAvailable = body['imageTaesdAvailable'] == true;
        source.imageGenerating = body['imageGenerating'] == true;
        if (body.containsKey('imageBackend')) {
          source.imageBackend =
              MeshLogic.normalizeModelName(body['imageBackend']);
        }
        nodes.refresh();
      }
    }
    _log('master',
        deviceId: id,
        deviceName: _name(id),
        message: '${_name(by)} set ${_name(id)} as master');
    // Never re-broadcast a received choice: two peers would push it back and
    // forth forever (the master-ping-pong that flooded the mesh). The master
    // state travels with the periodic announce instead.
    await _json(request, {'ok': true});
  }

  // ── Settings over the mesh ─────────────────────────────────────────────

  /// GET /mesh/settings reads this device's whitelisted settings,
  /// POST /mesh/settings applies a patch.
  ///
  /// Trust model: this sits behind the same gate as the rest of the control
  /// plane ([_authorized]): any paired mesh device may ask, and when a mesh
  /// passcode is configured every request must also carry a valid HMAC
  /// signature and a fresh nonce. Without a passcode the control plane is
  /// open to the LAN (the UI warns about that), so remote settings are only
  /// as private as the network. The whitelist in [MeshLogic.remoteSettings]
  /// is the only surface: no API keys, model paths or other secrets are ever
  /// exposed or writable.
  Future<void> _handleSettings(
      HttpRequest request, Map<String, dynamic> body) async {
    if (request.method == 'GET') {
      await _handleGetSettings(request);
    } else if (request.method == 'POST') {
      await _handleApplySettings(request, body);
    } else {
      await _json(request, {'error': 'method not allowed'},
          status: HttpStatus.methodNotAllowed);
    }
  }

  SettingsController? _settingsController() =>
      Get.isRegistered<SettingsController>()
          ? Get.find<SettingsController>()
          : null;

  /// Whether the device currently runs a LiteRT model (same check as the
  /// settings screen): its token/context ladders are capped at 4096.
  bool _liteRtActive(InferenceService? inference) {
    final savedRuntime =
        _hive.getSetting<String>(AppConstants.keyLocalModelRuntime) ?? '';
    return (inference?.isModelLoaded.value == true &&
            inference?.loadedModelRuntime.value == 'litert') ||
        (inference?.isModelLoaded.value != true &&
            savedRuntime.toLowerCase() == 'litert');
  }

  /// The whitelisted view of this device's settings. Nothing secret.
  Map<String, dynamic> _settingsSnapshot(SettingsController c) => {
        'temperature': c.temperature.value,
        'maxTokens': c.maxTokens.value,
        'contextSize': c.contextSize.value,
        'globalSystemPrompt': c.globalSystemPrompt.value,
        'stopSequences': c.stopSequences.toList(),
        'litertPerformanceMode': c.liteRtPerformanceMode.value,
        'imageSteps': c.imageSteps.value,
        'imageGenSize': c.imageGenSize.value,
        'imageGenForceCpu': c.imageGenForceCpu.value,
        'inferenceMode': c.inferenceMode.value,
        'mesh.autoconnect': autoconnect.value,
        'mesh.preferredMaster': preferredMaster ?? '',
      };

  Future<void> _handleGetSettings(HttpRequest request) async {
    final controller = _settingsController();
    if (controller == null) {
      await _json(request, {'error': 'settings are not available here'},
          status: HttpStatus.serviceUnavailable);
      return;
    }
    final inference = Get.isRegistered<InferenceService>()
        ? Get.find<InferenceService>()
        : null;
    final liteRt = _liteRtActive(inference);
    await _json(request, {
      'id': nodeId,
      'name': nodeName,
      'isMaster': selfIsMaster,
      'busy': _applyingSettings,
      // The peer's own passcode state, so a caller can warn precisely.
      'hasPasscode': hasPasscode,
      'settings': _settingsSnapshot(controller),
      'limits': {
        'maxTokensSteps': AppConstants.maxTokensSteps(liteRt: liteRt),
        'contextSizeSteps': AppConstants.contextSizeSteps(liteRt: liteRt),
        'maxSystemPromptLength': MeshLogic.maxSystemPromptLength,
        'maxStopSequences': MeshLogic.maxStopSequences,
        'stopSequenceMaxLength': MeshLogic.maxStopSequenceLength,
      },
    });
  }

  Future<void> _handleApplySettings(
      HttpRequest request, Map<String, dynamic> body) async {
    final controller = _settingsController();
    if (controller == null) {
      await _json(request, {'error': 'settings are not available here'},
          status: HttpStatus.serviceUnavailable);
      return;
    }
    if (_applyingSettings) {
      await _json(
          request,
          {
            'ok': false,
            'error': 'settings are being applied, retry',
            'settings': _settingsSnapshot(controller),
          },
          status: HttpStatus.conflict);
      return;
    }
    final inference = Get.isRegistered<InferenceService>()
        ? Get.find<InferenceService>()
        : null;
    // Accept both {'settings': {...}} (what our helper sends) and a flat
    // patch. Garbage JSON was already decoded to {} by _decodeJson.
    final raw = body['settings'] is Map ? body['settings'] : body;
    final liteRt = _liteRtActive(inference);
    final result = MeshLogic.validateSettingsPatch(
      raw,
      maxTokensSteps: AppConstants.maxTokensSteps(liteRt: liteRt),
      contextSizeSteps: AppConstants.contextSizeSteps(liteRt: liteRt),
    );
    if (!result.ok) {
      await _json(
          request,
          {
            'ok': false,
            'errors': result.errors,
            'settings': _settingsSnapshot(controller),
          },
          status: HttpStatus.badRequest);
      return;
    }
    final blocked = _settingsBlocked(result.values.keys, inference);
    if (blocked.isNotEmpty) {
      await _json(
          request,
          {
            'ok': false,
            'errors': blocked,
            'settings': _settingsSnapshot(controller),
          },
          status: HttpStatus.conflict);
      return;
    }
    _applyingSettings = true;
    try {
      final applied = <String, dynamic>{};
      for (final entry in result.values.entries) {
        await _applySetting(entry.key, entry.value);
        applied[entry.key] = entry.value;
      }
      final requester = request.headers.value('x-plm-node');
      final who = requester == null ? 'A mesh device' : _name(requester);
      _log('settings',
          deviceId: requester,
          deviceName: requester == null ? null : _name(requester),
          message:
              '$who changed ${applied.keys.join(', ')} on ${_name(nodeId)}');
      await _json(request, {
        'ok': true,
        'applied': applied,
        'settings': _settingsSnapshot(controller),
      });
    } catch (e) {
      final snapshot = _settingsSnapshot(controller);
      await _json(request, {'ok': false, 'error': '$e', 'settings': snapshot},
          status: HttpStatus.internalServerError);
    } finally {
      _applyingSettings = false;
    }
  }

  /// Why each key may not change right now (missing keys are allowed).
  /// Structural changes are refused while a model is loading or generating;
  /// the context window cannot change under an already loaded model either.
  Map<String, String> _settingsBlocked(
      Iterable<String> keys, InferenceService? inference) {
    return MeshLogic.blockedSettings(
      keys: keys,
      modelLoading: inference?.isLoadingModel.value == true,
      modelGenerating: inference?.isGenerating.value == true,
      modelLoaded: inference?.isModelLoaded.value == true,
      imageGenerating: Get.isRegistered<LocalImageService>() &&
          Get.find<LocalImageService>().isGenerating.value,
    );
  }

  /// Applies one already-validated value through the SettingsController
  /// setters, so the Rx values on that device update live.
  Future<void> _applySetting(String key, dynamic value) async {
    final c = Get.find<SettingsController>();
    switch (key) {
      case 'temperature':
        await c.setTemperature(value as double);
      case 'maxTokens':
        await c.setMaxTokens(value as int);
      case 'contextSize':
        await c.setContextSize(value as int);
      case 'globalSystemPrompt':
        await c.setGlobalSystemPrompt(value as String);
      case 'stopSequences':
        await c.setStopSequences((value as List).join('\n'), quiet: true);
      case 'litertPerformanceMode':
        await c.setLiteRtPerformanceMode(value as String);
      case 'imageSteps':
        await c.setImageSteps(value as int);
      case 'imageGenSize':
        await c.setImageGenSize(value as int);
      case 'imageGenForceCpu':
        await c.setImageGenForceCpu(value as bool);
      case 'inferenceMode':
        await c.setInferenceMode(value as String);
      case 'mesh.autoconnect':
        await setAutoconnect(value as bool);
      case 'mesh.preferredMaster':
        final id = (value as String).trim();
        if (id.isEmpty) {
          await _hive.setSetting('mesh_master_pref', null);
          _log('master', message: 'Preferred master cleared by a mesh peer');
        } else {
          await setPreferredMaster(id);
        }
    }
  }

  /// Headless helper for tests/automation: pair an RPC endpoint into the mesh.
  Future<void> _handlePair(HttpRequest request, Map<String, dynamic> body) async {
    final host = body['host'] as String?;
    final port = (body['port'] as num?)?.toInt();
    final id = body['id'] as String?;
    final name = body['name'] as String?;
    final cport = (body['cport'] as num?)?.toInt();
    if (host == null || port == null) {
      await _json(request, {'error': 'host and port required'},
          status: HttpStatus.badRequest);
      return;
    }
    final cluster = Get.find<ClusterService>();
    final error = await cluster.addManual('$host:$port',
        peerNodeId: id, peerControlPort: cport, peerName: name);
    if (error != null) {
      await _json(request, {'error': error},
          status: HttpStatus.badRequest);
      return;
    }
    await _json(request, {'ok': true});
  }

  /// Headless helper for tests/automation: load a GGUF on this device.
  Future<void> _handleLoad(HttpRequest request, Map<String, dynamic> body) async {
    final path = body['path'] as String?;
    if (path == null || !await File(path).exists()) {
      await _json(request, {'error': 'path required'},
          status: HttpStatus.badRequest);
      return;
    }
    final inference = Get.find<InferenceService>();
    final result = await inference.loadModel(path);
    await _announceToPeers(modelPathOverride: path);
    await _json(request, {
      'ok': !result.startsWith('ERROR'),
      'result': result,
      'loaded': inference.isModelLoaded.value,
      'split': Get.find<ClusterService>().splitSummary,
    });
  }

  // ── Image models over the mesh ─────────────────────────────────────────

  /// Loads a Stable Diffusion model on this device on request of another
  /// node. The requester sends the model *filename*; the path is resolved
  /// here so a file that only exists on the requester is never loaded.
  Future<void> _handleLoadImage(
      HttpRequest request, Map<String, dynamic> body) async {
    if (!_canHostImage) {
      await _json(
          request,
          {
            'error': 'This device cannot host image models',
            'hint': 'Stable Diffusion runs on Android and iOS devices only.',
          },
          status: HttpStatus.serviceUnavailable);
      return;
    }
    final filename = (body['filename'] as String?)?.trim() ?? '';
    // GGUF image models (e.g. ideogram4-Q4_0.gguf) are only recognizable
    // through the catalogue entry, not the file extension.
    var knownImageModel = false;
    if (Get.isRegistered<ModelController>()) {
      final controller = Get.find<ModelController>();
      final model = controller.availableModels
          .firstWhereOrNull((m) => m.filename == filename);
      knownImageModel = model != null && controller.isImageModel(model);
    }
    final requestError = MeshLogic.imageModelRequestError(filename,
        knownImageModel: knownImageModel);
    if (requestError != null) {
      await _json(request, {'error': requestError},
          status: HttpStatus.badRequest);
      return;
    }
    final localImage = Get.find<LocalImageService>();
    if (localImage.isLoadingModel.value) {
      await _json(request, {'error': 'an image model is already loading'},
          status: 429);
      return;
    }
    if (localImage.isGenerating.value) {
      await _json(request, {'error': 'an image is still generating'}, status: 429);
      return;
    }
    final download = Get.find<DownloadService>();
    // An explicit path is only trusted when the file is really there; it must
    // never overwrite this device's model path with something non-existent.
    String? path;
    final explicitPath = (body['path'] as String?)?.trim();
    if (explicitPath != null &&
        explicitPath.isNotEmpty &&
        await _modelPathExists(explicitPath)) {
      path = explicitPath;
    }
    path ??= await download.modelPath(filename);
    if (!await _modelPathExists(path)) {
      await _json(request, {
        'error': 'model file not found on this device',
        'filename': filename,
        'hint': 'Copy it first via "Models on LAN" (share the models folder '
            'on the device that has the file).',
      }, status: HttpStatus.conflict);
      return;
    }
    // Only hand sd.cpp a TAESD path that is fully on disk; otherwise use the
    // standard VAE (a missing file makes every backend fail to load).
    String? taesdPath;
    final requestedTaesd = (body['taesdPath'] as String?)?.trim();
    if (requestedTaesd != null &&
        requestedTaesd.isNotEmpty &&
        await File(requestedTaesd).exists()) {
      taesdPath = requestedTaesd;
    } else if (await download.isModelDownloaded('taesd.safetensors')) {
      taesdPath = await download.modelPath('taesd.safetensors');
    }
    // Stable Diffusion needs headroom for weights + activations. Unknown
    // memory (0) is not treated as "no memory".
    final freeRam = _freeRamMb();
    if (freeRam > 0 && freeRam < _minImageLoadRamMb) {
      await _json(request, {
        'error': 'not enough free memory to load an image model',
        'freeRamMb': freeRam,
        'neededMb': _minImageLoadRamMb,
      }, status: HttpStatus.insufficientStorage);
      return;
    }
    final result = await localImage.loadModel(path,
        modelName: filename, taesdPath: taesdPath);
    _rebuildNodes();
    await _announceToPeers();
    await _json(request, {
      'ok': localImage.isModelLoaded.value,
      'result': result,
      'loaded': localImage.isModelLoaded.value,
      'modelName': localImage.loadedModelName.value,
      'backend': localImage.currentBackend.value.name,
      'taesd': taesdPath != null,
    });
  }

  /// A model path can be a file (.safetensors) or a directory (.mlmodelc /
  /// .mlpackage CoreML bundles on iOS).
  Future<bool> _modelPathExists(String path) async {
    final type = await FileSystemEntity.type(path);
    return type == FileSystemEntityType.file ||
        type == FileSystemEntityType.directory;
  }

  /// Unloads this device's image model on request of another node.
  Future<void> _handleUnloadImage(
      HttpRequest request, Map<String, dynamic> body) async {
    if (!_canHostImage) {
      await _json(request, {'error': 'This device cannot host image models'},
          status: HttpStatus.serviceUnavailable);
      return;
    }
    final localImage = Get.find<LocalImageService>();
    if (localImage.isGenerating.value) {
      await _json(request, {'error': 'an image is still generating'}, status: 429);
      return;
    }
    await localImage.unloadModel();
    _rebuildNodes();
    await _announceToPeers();
    await _json(request, {
      'ok': !localImage.isModelLoaded.value,
      'loaded': localImage.isModelLoaded.value,
      'modelName': localImage.loadedModelName.value,
    });
  }

  /// Unloads this device's text model on request of another node.
  Future<void> _handleUnload(
      HttpRequest request, Map<String, dynamic> body) async {
    if (!Get.isRegistered<InferenceService>()) {
      await _json(request, {'error': 'no inference on this device'},
          status: HttpStatus.serviceUnavailable);
      return;
    }
    final inference = Get.find<InferenceService>();
    if (inference.isGenerating.value ||
        inference.isLoadingModel.value ||
        _busyServing.value ||
        _reloading) {
      await _json(request, {'error': 'model busy'}, status: 429);
      return;
    }
    // The requester names the model it saw. If this device swapped models
    // since then, refuse (409) instead of unloading the wrong one.
    final requested = MeshLogic.normalizeModelName(body['modelName']);
    final loadedName =
        MeshLogic.normalizeModelName(inference.loadedModelName.value);
    if (requested != null && requested != loadedName) {
      await _json(request, {
        'error': 'model not loaded here',
        'requested': requested,
        'loaded': loadedName,
      }, status: HttpStatus.conflict);
      return;
    }
    final wasLoaded = inference.isModelLoaded.value;
    await inference.unloadModel();
    _rebuildNodes();
    await _announceToPeers();
    await _json(request, {
      'ok': !inference.isModelLoaded.value,
      'loaded': inference.isModelLoaded.value,
      'wasLoaded': wasLoaded,
      'modelName': loadedName,
    });
  }

  /// Streaming image generation for other mesh nodes: ndjson progress
  /// chunks, then `{done, image: base64(PNG), mime, model}` or `{error}`.
  /// The request body stays small (prompt only), so it fits under the
  /// control-plane body cap; the image travels back in the response.
  Future<void> _handleImage(
      HttpRequest request, Map<String, dynamic> body) async {
    if (!Get.isRegistered<LocalImageService>()) {
      await _json(request, {'error': 'no image generator on this device'},
          status: HttpStatus.serviceUnavailable);
      return;
    }
    final localImage = Get.find<LocalImageService>();
    if (!localImage.isModelLoaded.value) {
      await _json(request, {'error': 'no image model loaded'},
          status: HttpStatus.serviceUnavailable);
      return;
    }
    final requested = MeshLogic.normalizeModelName(body['modelName']);
    final loadedName =
        MeshLogic.normalizeModelName(localImage.loadedModelName.value);
    if (requested != null && requested != loadedName) {
      await _json(request, {
        'error': 'image model not loaded here',
        'requested': requested,
        'loaded': loadedName,
      }, status: HttpStatus.conflict);
      return;
    }
    if (localImage.isGenerating.value || _busyServing.value) {
      await _json(request, {'error': 'image model busy'}, status: 429);
      return;
    }
    final prompt = (body['prompt'] ?? '').toString().trim();
    if (prompt.isEmpty) {
      await _json(request, {'error': 'prompt required'},
          status: HttpStatus.badRequest);
      return;
    }
    request.response.headers.contentType = ContentType('application', 'json');
    request.response.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
    _busyServing.value = true;
    try {
      final png = await localImage.generateImage(
        prompt: prompt,
        onProgress: (step, total) {
          try {
            request.response.add(utf8.encode(
                '${jsonEncode({'step': step, 'total': total})}\n'));
          } catch (_) {}
        },
      );
      try {
        if (png == null) {
          request.response.add(utf8.encode(
              '${jsonEncode({'error': localImage.lastFailureReason ?? 'image generation failed'})}\n'));
        } else {
          request.response.add(utf8.encode('${jsonEncode({
                'done': true,
                'image': base64Encode(png),
                'mime': 'image/png',
                'model': loadedName,
              })}\n'));
        }
        await request.response.close();
      } catch (_) {}
      _log('image',
          message: png == null
              ? 'Image generation for a mesh peer failed on ${_name(nodeId)}'
              : 'Generated an image for a mesh peer on ${_name(nodeId)}');
    } catch (e) {
      try {
        request.response
            .add(utf8.encode('${jsonEncode({'error': '$e'})}\n'));
        await request.response.close();
      } catch (_) {}
    } finally {
      _busyServing.value = false;
    }
  }

  /// Streaming chat for other mesh nodes: ndjson token chunks.
  Future<void> _handleChat(HttpRequest request, Map<String, dynamic> body) async {
    // Peers can explicitly ask for this device's built-in system model
    // (Gemini Nano / Apple Intelligence) instead of the loaded GGUF.
    if ((body['mode'] ?? '').toString() == 'system') {
      await _handleSystemChat(request, body);
      return;
    }
    final inference = Get.find<InferenceService>();
    if (!inference.isModelLoaded.value) {
      await _json(request, {'error': 'no model loaded'},
          status: HttpStatus.serviceUnavailable);
      return;
    }
    // The sender names the model it expects. If this device swapped models
    // since the sender's last probe, refuse (409) instead of silently
    // answering with a different model.
    final requested = MeshLogic.normalizeModelName(body['modelName']);
    final loadedName =
        MeshLogic.normalizeModelName(inference.loadedModelName.value);
    if (requested != null && requested != loadedName) {
      await _json(request, {
        'error': 'model not loaded here',
        'requested': requested,
        'loaded': loadedName,
      }, status: HttpStatus.conflict);
      return;
    }
    if (inference.isGenerating.value || _busyServing.value) {
      await _json(request, {'error': 'model busy'}, status: 429);
      return;
    }
    final history = [
      for (final m in (body['history'] as List?) ?? const [])
        if (m is Map)
          {
            'role': (m['role'] ?? 'user').toString(),
            'content': (m['content'] ?? '').toString(),
          },
    ];
    final prompt = (body['prompt'] ?? '').toString();
    final systemPrompt = body['systemPrompt']?.toString();
    final maxTokens = (body['maxTokens'] as num?)?.toInt();

    request.response.headers.contentType =
        ContentType('application', 'json');
    request.response.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
    _busyServing.value = true;
    try {
      final text = await inference.generate(
        prompt: prompt,
        systemPrompt: systemPrompt,
        conversationHistory: history,
        source: 'mesh',
        maxTokens: maxTokens,
        onToken: (token) {
          try {
            request.response.add(utf8.encode(
                '${jsonEncode({'t': token})}\n'));
          } catch (_) {}
        },
      );
      try {
        request.response.add(utf8
            .encode('${jsonEncode({'done': true, 'text': text})}\n'));
        await request.response.close();
      } catch (_) {}
      _log('chat',
          message: 'Served a mesh prompt from ${_name(nodeId)}');
    } catch (e) {
      try {
        request.response.add(utf8.encode(
            '${jsonEncode({'error': '$e'})}\n'));
        await request.response.close();
      } catch (_) {}
    } finally {
      _busyServing.value = false;
    }
  }

  /// Serves a prompt with this device's built-in system model so mesh peers
  /// can use it like any other model (Body: `mode: "system"`).
  Future<void> _handleSystemChat(
      HttpRequest request, Map<String, dynamic> body) async {
    if (!Get.isRegistered<SystemAiService>()) {
      await _json(request, {'error': 'no system AI on this device'},
          status: HttpStatus.serviceUnavailable);
      return;
    }
    final service = Get.find<SystemAiService>();
    var availability = service.availability.value;
    // A cached "unavailable" may be stale (the model was installed since):
    // ask the platform again before refusing. A cached "available" is trusted.
    if (availability == null || !availability.available) {
      availability = await service.refreshAvailability();
    }
    if (!availability.available) {
      await _json(request, {'error': availability.label},
          status: HttpStatus.serviceUnavailable);
      return;
    }
    if (service.isGenerating.value || _busyServing.value) {
      await _json(request, {'error': 'model busy'}, status: 429);
      return;
    }
    final history = [
      for (final m in (body['history'] as List?) ?? const [])
        if (m is Map)
          {
            'role': (m['role'] ?? 'user').toString(),
            'content': (m['content'] ?? '').toString(),
          },
    ];
    final prompt = (body['prompt'] ?? '').toString();
    final systemPrompt = body['systemPrompt']?.toString();
    final maxTokens = (body['maxTokens'] as num?)?.toInt();

    request.response.headers.contentType = ContentType('application', 'json');
    request.response.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
    _busyServing.value = true;
    try {
      final text = await service.generate(
        prompt: prompt,
        systemPrompt: systemPrompt,
        conversationHistory: history,
        maxTokens: maxTokens,
        onToken: (token) {
          try {
            request.response
                .add(utf8.encode('${jsonEncode({'t': token})}\n'));
          } catch (_) {}
        },
      );
      try {
        // SystemAiService reports failures as an "ERROR: …" string. Passing
        // that through as a normal answer would show the error as the reply.
        if (text.startsWith('ERROR:')) {
          request.response.add(utf8.encode(
              '${jsonEncode({'error': text.substring(6).trim()})}\n'));
        } else {
          request.response.add(utf8
              .encode('${jsonEncode({'done': true, 'text': text})}\n'));
        }
        await request.response.close();
      } catch (_) {}
      _log('chat',
          message:
              'Served a ${service.platformEngineName} prompt from ${_name(nodeId)}');
    } catch (e) {
      try {
        request.response.add(utf8.encode(
            '${jsonEncode({'error': '$e'})}\n'));
        await request.response.close();
      } catch (_) {}
    } finally {
      _busyServing.value = false;
    }
  }

  // ── Resource dashboard ────────────────────────────────────────────────

  NodeKind _selfKind() {
    if (kIsWeb) return NodeKind.unknown;
    if (Platform.isAndroid || Platform.isIOS) return NodeKind.phone;
    return NodeKind.pc;
  }

  /// Locally-known running tasks (also used by the UI).
  List<ClusterTask> tasksLocal() => _tasks();

  List<ClusterTask> _tasks() {
    final tasks = <ClusterTask>[];
    final now = DateTime.now().millisecondsSinceEpoch;
    final inference =
        Get.isRegistered<InferenceService>() ? Get.find<InferenceService>() : null;
    final cluster = Get.find<ClusterService>();
    final modelName = inference?.loadedModelName.value ?? '';

    if (inference != null && inference.isGenerating.value) {
      tasks.add(ClusterTask(
        taskId: 'inference',
        nodeId: nodeId,
        kind: TaskKind.inference,
        title: modelName.isEmpty ? 'inference' : modelName,
        startedAtMs: now,
      ));
    }
    if (cluster.worker.value.running) {
      tasks.add(ClusterTask(
        taskId: 'clusterShard',
        nodeId: nodeId,
        kind: TaskKind.clusterShard,
        title: 'model shard on this device',
        startedAtMs: now,
        heldMb: cluster.worker.value.heldMb,
        resources: TaskResources(vramMb: cluster.worker.value.heldMb),
      ));
    }
    return tasks;
  }

  List<ResourceLock> _effectiveLocks() {
    lockStore.sweep();
    final explicit = lockStore.list();
    final implicit = <ResourceLock>[];
    final inference =
        Get.isRegistered<InferenceService>() ? Get.find<InferenceService>() : null;
    final cluster = Get.find<ClusterService>();
    final modelName = inference?.loadedModelName.value ?? '';

    if (inference != null && inference.isModelLoaded.value) {
      implicit.add(ResourceLock(
        lockId: 'implicit:model',
        resource: 'model:${modelName.isEmpty ? 'loaded' : modelName}',
        kind: ResourceKind.model,
        holder: LockHolder(nodeId: nodeId, taskId: 'inference'),
        mode: LockMode.exclusive,
        acquiredAtMs: 0,
        expiresAtMs: 1 << 62, // does not expire
        purpose: 'inference',
      ));
    }
    if (cluster.worker.value.running && cluster.worker.value.heldMb > 0) {
      implicit.add(ResourceLock(
        lockId: 'implicit:clusterShard',
        resource: 'vram:$nodeId',
        kind: ResourceKind.vram,
        holder: LockHolder(nodeId: nodeId, taskId: 'clusterShard'),
        mode: LockMode.exclusive,
        acquiredAtMs: 0,
        expiresAtMs: 1 << 62,
        amount: cluster.worker.value.heldMb,
        purpose: 'cluster_shard',
      ));
    }
    return [...explicit, ...implicit];
  }

  Map<String, dynamic> _storageSummary() {
    final cluster = Get.find<ClusterService>();
    final shares = Get.isRegistered<SharedStorageService>()
        ? Get.find<SharedStorageService>().shares
        : const <String, String>{};
    return {
      'freeStorageBytes': cluster.freeStorageBytes.value,
      'shares': [
        for (final e in shares.entries) {'name': e.key, 'path': e.value},
      ],
    };
  }

  Future<Map<String, dynamic>> _metricsJson() async {
    final collector = _metrics ??
        MetricsCollector(
            nodeId: nodeId, name: nodeName, kind: _selfKind());
    final base = await collector.collect();
    final inference =
        Get.isRegistered<InferenceService>() ? Get.find<InferenceService>() : null;
    final cluster = Get.find<ClusterService>();
    final map = base.toMap();
    map['role'] = selfIsMaster ? 'master' : 'worker';
    map['kind'] = _selfKind().name;
    map['modelLoaded'] = inference?.isModelLoaded.value ?? false;
    map['modelName'] = inference?.loadedModelName.value ?? '';
    map['generating'] = inference?.isGenerating.value ?? false;
    map['splitSummary'] = cluster.splitSummary;
    map['taskCount'] = _tasks().length;
    map['lockCount'] = _effectiveLocks().length;
    // Prefer the cluster's own (already-subtracting-iGPU) CPU/RAM reading.
    final cpu = cluster.localCpuDevice.value;
    if (cpu != null) {
      map['ram'] = {
        'totalMb': cpu.totalMemoryBytes ~/ (1024 * 1024),
        'freeMb': cpu.usableMemoryBytes ~/ (1024 * 1024),
        'usedMb':
            (cpu.totalMemoryBytes - cpu.freeMemoryBytes) ~/ (1024 * 1024),
        'integratedGpuMb': cpu.integratedGpuMemoryBytes ~/ (1024 * 1024),
      };
      map['cpu'] = {
        ...(map['cpu'] as Map).cast<String, dynamic>(),
        'model': cpu.name,
        'cores': cpu.logicalCores,
        'allocatedCores': cpu.allocatedCores,
      };
    }
    return map;
  }

  Future<void> _handleLockAcquire(HttpRequest request, Map<String, dynamic> body) async {
    final resource = body['resource'] as String?;
    if (resource == null || resource.isEmpty) {
      await _json(request, {'error': 'resource required'},
          status: HttpStatus.badRequest);
      return;
    }
    try {
      final lock = lockStore.acquire(
        resource: resource,
        kind: resourceKindFromString(body['kind'] as String?),
        holderNodeId: (body['holderNodeId'] as String?) ?? nodeId,
        holderTaskId: body['holderTaskId'] as String?,
        mode: lockModeFromString(body['mode'] as String?),
        amount: (body['amount'] as num?)?.toInt(),
        purpose: body['purpose'] as String?,
        ttlMs: (body['ttlMs'] as num?)?.toInt() ?? 30000,
      );
      await _json(request, lock.toMap());
    } on LockConflict catch (e) {
      await _json(request, {'error': e.message, 'conflict': true},
          status: HttpStatus.conflict);
    }
  }

  Future<void> _handleUnlock(HttpRequest request, Map<String, dynamic> body) async {
    final lockId = body['lockId'] as String?;
    if (lockId != null) {
      final ok = lockStore.release(lockId);
      await _json(request, {'ok': ok});
      return;
    }
    final nodeId = body['holderNodeId'] as String? ?? this.nodeId;
    final released = lockStore.releaseAllFor(nodeId,
        taskId: body['holderTaskId'] as String?);
    await _json(request, {'ok': true, 'released': released});
  }

  Future<void> _handleLockRenew(HttpRequest request, Map<String, dynamic> body) async {
    final lockId = body['lockId'] as String?;
    if (lockId == null) {
      await _json(request, {'error': 'lockId required'},
          status: HttpStatus.badRequest);
      return;
    }
    final lock = lockStore.renew(lockId,
        ttlMs: (body['ttlMs'] as num?)?.toInt() ?? 30000);
    if (lock == null) {
      await _json(request, {'error': 'unknown or expired lock'},
          status: HttpStatus.notFound);
      return;
    }
    await _json(request, lock.toMap());
  }

  /// Reads the request body once (bounded), so the same bytes can be
  /// authenticated and then parsed by the handler.
  Future<List<int>> _readBodyBytes(HttpRequest request) async {
    const maxBody = 1024 * 1024;
    final builder = BytesBuilder(copy: false);
    try {
      await for (final chunk in request.timeout(const Duration(seconds: 5))) {
        builder.add(chunk);
        if (builder.length > maxBody) break;
      }
    } catch (_) {}
    return builder.takeBytes();
  }

  Map<String, dynamic> _decodeJson(List<int> bytes) {
    if (bytes.isEmpty) return {};
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      return decoded is Map ? Map<String, dynamic>.from(decoded) : {};
    } catch (_) {
      return {};
    }
  }

  Future<void> _json(HttpRequest request, Map<String, dynamic> data,
      {int status = HttpStatus.ok}) async {
    request.response.statusCode = status;
    request.response.headers.contentType =
        ContentType('application', 'json');
    request.response.add(utf8.encode(jsonEncode(data)));
    await request.response.close();
  }

  // ── Announcements ──────────────────────────────────────────────────────

  /// Control endpoint of the node we believe is master (persisted, so a
  /// worker can find the master again after an app restart).
  String? get _masterEndpoint =>
      _hive.getSetting<String>('mesh_master_endpoint');

  Future<void> _setMasterEndpoint(String? endpoint) async {
    if (endpoint == null || endpoint.isEmpty) return;
    // A loopback address is useless to other devices (and would make the
    // worker announce to itself after a restart).
    if (endpoint.startsWith('127.') || endpoint.startsWith('localhost')) {
      return;
    }
    if (_masterEndpoint == endpoint) return;
    await _hive.setSetting('mesh_master_endpoint', endpoint);
  }

  Future<void> _announceToMaster() async {
    final master = _nodeById(masterId.value);
    if (master.id != nodeId) {
      final endpoint = master.controlEndpoint ?? _masterEndpoint;
      if (endpoint != null) await _announceToEndpoint(endpoint);
    }
  }

  Future<void> _announceTo(String host, int port) async {
    await _announceToEndpoint('$host:$port');
  }

  Future<void> _announceToPeers({String? modelPathOverride}) async {
    for (final node in nodes.where((n) => n.id != nodeId)) {
      final endpoint = node.controlEndpoint;
      if (endpoint != null) {
        await _announceToEndpoint(endpoint,
            modelPathOverride: modelPathOverride);
      }
    }
  }

  Future<bool> _announceToEndpoint(String endpoint,
      {String? modelPathOverride}) async {
    try {
      final client = HttpClient()..connectionTimeout = _probeTimeout;
      final req = await client
          .postUrl(Uri.parse('http://$endpoint/mesh/announce'))
          .timeout(_probeTimeout);
      final inference = Get.find<InferenceService>();
      final loaded = inference.isModelLoaded.value;
      final payload = utf8.encode(jsonEncode({
        'id': nodeId,
        'name': nodeName,
        'master': masterId.value,
        'modelLoaded': loaded,
        'modelName':
            loaded ? MeshLogic.normalizeModelName(inference.loadedModelName.value) : null,
        'modelPath': modelPathOverride ?? _modelPath(),
        'split': Get.find<ClusterService>().splitSummary,
        'systemAi': _systemAiJson(),
        ..._imageAdvert(),
        'canMaster': ClusterService.canBeMaster,
        'sinceMs': _sinceMs(),
        'controlEndpoint': '${_selfLanAddress() ?? '127.0.0.1'}:$controlPort',
      }));
      _signRequest(req, payload);
      req.add(payload);
      final res = await req.close().timeout(_probeTimeout);
      final body = await res.transform(utf8.decoder).join();
      client.close(force: true);
      if (res.statusCode != 200) return false;
      final info = jsonDecode(body);
      if (info is Map && _sameGroup(info)) {
        final theirMaster = info['master'] as String?;
        final theirId = info['id'] as String?;
        if (theirMaster != null && theirMaster.isNotEmpty) {
          final theirSince = (info['sinceMs'] as num?)?.toInt() ?? 0;
          final next = MeshLogic.resolveMaster(
            selfId: nodeId,
            selfSinceMs: _sinceMs(),
            currentMasterId: masterId.value,
            claimedMasterId: theirMaster,
            claimedById: theirId,
            preferredId: preferredMaster,
            claimedSinceMs: theirMaster == theirId
                ? theirSince
                : _nodeById(theirMaster).sinceMs,
            currentSinceMs: _nodeById(masterId.value).sinceMs,
          );
          if (next == theirMaster) {
            _adoptMasterNode(
                theirMaster,
                theirMaster == theirId
                    ? ((info['name'] as String?) ?? theirMaster)
                    : _name(theirMaster),
                theirMaster == theirId ? endpoint : 'unknown');
          }
          if (next != null && next != masterId.value) {
            _followMaster(next);
            _log('master',
                deviceId: next,
                deviceName: _name(next),
                message: 'Joined ${theirId ?? 'the mesh'} — its master '
                    'is ${_name(next)}');
          }
        }
        // Remember where the master's control plane lives.
        if (theirMaster != null && theirId == theirMaster) {
          await _setMasterEndpoint(endpoint);
        }
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _pushMasterChoice(String id) async {
    for (final node in nodes.where((n) => n.id != nodeId)) {
      final endpoint = node.controlEndpoint;
      if (endpoint == null) continue;
      try {
        final client = HttpClient()..connectionTimeout = _probeTimeout;
        final req = await client
            .postUrl(Uri.parse('http://$endpoint/mesh/set-master'))
            .timeout(_probeTimeout);
        final inference = Get.find<InferenceService>();
        final payload = utf8.encode(jsonEncode({
          'id': id,
          'by': nodeId,
          'modelLoaded': inference.isModelLoaded.value,
          'modelName': inference.loadedModelName.value,
          'modelPath': _modelPath(),
          ..._imageAdvert(),
        }));
        _signRequest(req, payload);
        req.add(payload);
        final res = await req.close().timeout(_probeTimeout);
        await res.drain();
        client.close(force: true);
      } catch (_) {}
    }
  }

  /// Reads [endpoint]'s whitelisted settings. Null when the device does not
  /// answer or runs an older build without /mesh/settings; `{unauthorized:
  /// true}` when it answered but rejected our passcode.
  Future<Map<String, dynamic>?> getRemoteSettings(String endpoint) async {
    try {
      final client = HttpClient()..connectionTimeout = _probeTimeout;
      final req = await client
          .getUrl(Uri.parse('http://$endpoint/mesh/settings'))
          .timeout(_probeTimeout);
      _signRequest(req, const []);
      final res = await req.close().timeout(_probeTimeout);
      final body = await res.transform(utf8.decoder).join();
      client.close(force: true);
      if (res.statusCode == HttpStatus.unauthorized) {
        return {'unauthorized': true};
      }
      if (res.statusCode != 200) return null;
      final map = jsonDecode(body);
      return map is Map ? Map<String, dynamic>.from(map) : null;
    } catch (_) {
      return null;
    }
  }

  /// Applies [patch] on [endpoint]. The answer always carries `ok`; on
  /// success `applied` and the fresh `settings`, otherwise `error`/`errors`
  /// (e.g. a 409 while that device is generating).
  Future<Map<String, dynamic>> applyRemoteSettings(
      String endpoint, Map<String, dynamic> patch) async {
    // A master change can push to every peer, so allow more than a probe.
    const timeout = Duration(seconds: 8);
    try {
      final client = HttpClient()..connectionTimeout = _probeTimeout;
      final req = await client
          .postUrl(Uri.parse('http://$endpoint/mesh/settings'))
          .timeout(_probeTimeout);
      final payload = utf8.encode(jsonEncode({'settings': patch}));
      _signRequest(req, payload);
      req.add(payload);
      final res = await req.close().timeout(timeout);
      final body = await res.transform(utf8.decoder).join();
      client.close(force: true);
      final decoded = body.isEmpty ? null : jsonDecode(body);
      final out = decoded is Map
          ? Map<String, dynamic>.from(decoded)
          : <String, dynamic>{};
      out['status'] = res.statusCode;
      out['ok'] = out['ok'] == true && res.statusCode == 200;
      if (res.statusCode != 200 && out['error'] == null) {
        out['error'] = 'HTTP ${res.statusCode}';
      }
      return out;
    } catch (e) {
      return {'ok': false, 'error': '$e'};
    }
  }

  // ── Chat from any node ─────────────────────────────────────────────────

  /// The control endpoint of the node currently hosting a model, or null.
  String? get chatTargetEndpoint {
    if (selfHostsModel) return null; // local generation is faster
    final host = modelHost.value;
    if (host != null && host.id != nodeId && host.online) {
      final endpoint = host.controlEndpoint;
      if (endpoint != null) return endpoint;
    }
    // A known model host without a control endpoint (e.g. an online remote
    // node that has not reported one) must not hide the system model host.
    final system = systemHost.value;
    if (system != null && system.id != nodeId && system.online) {
      return system.controlEndpoint;
    }
    return null;
  }

  /// The control endpoint of the node currently hosting an image model, or
  /// null. Mirrors [chatTargetEndpoint] but never mixes the two kinds.
  String? get imageTargetEndpoint {
    if (selfHostsImage) return null; // local generation is faster
    final host = imageHost.value;
    if (host != null && host.id != nodeId && host.online) {
      return host.controlEndpoint;
    }
    return null;
  }

  /// Streams a prompt to the node hosting the model. If that host is lost,
  /// busy or swapped models, the mesh is re-probed and the next host is
  /// tried (see [_collectChat]).
  Future<String> generateRemote({
    required String prompt,
    String? systemPrompt,
    List<Map<String, String>>? conversationHistory,
    int? maxTokens,
    void Function(String token)? onToken,
  }) async {
    if (chatTargetEndpoint == null) {
      throw Exception('No mesh device currently hosts a model');
    }
    return _collectChat(
      what: 'the mesh model',
      resolveTargets: _autoChatTargets,
      prompt: prompt,
      systemPrompt: systemPrompt,
      conversationHistory: conversationHistory,
      maxTokens: maxTokens,
      onToken: onToken,
    );
  }

  /// Candidate hosts for an automatic mesh chat, best first. Re-evaluated on
  /// every attempt, so failover follows the live node view: the current
  /// model host, other devices with the same model, any loaded model, and
  /// finally a peer's system model.
  List<MeshChatTarget> _autoChatTargets() {
    final out = <MeshChatTarget>[];
    final seen = <String>{};
    void add(MeshNodeInfo? n, {required bool systemMode, String? modelName}) {
      if (n == null || n.id == nodeId || !n.online) return;
      final endpoint = n.controlEndpoint;
      if (endpoint == null || endpoint.isEmpty || !seen.add(endpoint)) return;
      out.add(MeshChatTarget(
        nodeId: n.id,
        endpoint: endpoint,
        modelName: modelName,
        systemMode: systemMode,
      ));
    }

    final host = modelHost.value;
    add(host, systemMode: false, modelName: host?.modelName);
    if (host?.modelName != null) {
      for (final n in nodes) {
        if (n.id == nodeId || !n.online || !n.modelLoaded) continue;
        if (n.modelName != host!.modelName) continue;
        add(n, systemMode: false, modelName: n.modelName);
      }
    }
    for (final n in nodes) {
      if (n.id == nodeId || !n.online || !n.modelLoaded) continue;
      add(n, systemMode: false, modelName: n.modelName);
    }
    final system = systemHost.value;
    if (system != null && system.systemModels.isNotEmpty) {
      add(system, systemMode: true, modelName: system.systemModels.first);
    }
    for (final n in nodes) {
      if (n.id == nodeId || !n.online || n.systemModels.isEmpty) continue;
      add(n, systemMode: true, modelName: n.systemModels.first);
    }
    return out;
  }

  /// Streams a prompt to one explicit node and model kind. Used when the user
  /// picked a model from another device in the model list. Other devices
  /// offering the same model are used as failover.
  Future<String> generateRemoteTo({
    required String nodeId,
    required bool systemMode,
    String? modelName,
    required String prompt,
    String? systemPrompt,
    List<Map<String, String>>? conversationHistory,
    int? maxTokens,
    void Function(String token)? onToken,
  }) async {
    final wanted = MeshLogic.normalizeModelName(modelName);
    List<MeshChatTarget> resolve() => MeshLogic.chatTargets(
          nodes: nodes,
          selfId: this.nodeId,
          preferredNodeId: nodeId,
          modelName: wanted,
          systemMode: systemMode,
        );
    // A device we picked before a restart may still be marked offline in a
    // stale view: probe once before giving up.
    if (resolve().isEmpty) {
      await _probePeers();
      if (resolve().isEmpty) {
        throw Exception('${_name(nodeId)} is not reachable right now');
      }
    }
    return _collectChat(
      what: wanted ?? (systemMode ? 'the system model' : 'the mesh model'),
      resolveTargets: resolve,
      prompt: prompt,
      systemPrompt: systemPrompt,
      conversationHistory: conversationHistory,
      maxTokens: maxTokens,
      onToken: onToken,
    );
  }

  /// Streams a prompt to the best reachable host and retries on another one
  /// when that host is gone, busy or swapped models. [resolveTargets] is
  /// re-evaluated after every failed attempt (the node view was re-probed in
  /// between), so failover never targets a stale endpoint.
  Future<String> _collectChat({
    required String what,
    required List<MeshChatTarget> Function() resolveTargets,
    required String prompt,
    String? systemPrompt,
    List<Map<String, String>>? conversationHistory,
    int? maxTokens,
    void Function(String token)? onToken,
  }) async {
    final tried = <String>{};
    Object? lastError;
    var busyRetries = 0;
    while (true) {
      MeshChatTarget? target;
      for (final t in resolveTargets()) {
        if (tried.add(t.endpoint)) {
          target = t;
          break;
        }
      }
      if (target == null) break;
      final buffer = StringBuffer();
      try {
        await for (final chunk in _streamChat(
          target: target,
          prompt: prompt,
          systemPrompt: systemPrompt,
          history: conversationHistory,
          maxTokens: maxTokens,
        )) {
          final decoded = _decodeChunk(chunk);
          if (decoded == null) continue;
          final token = decoded.token;
          if (token != null) {
            buffer.write(token);
            onToken?.call(token);
          } else if (decoded.error != null) {
            throw Exception(decoded.error);
          } else if (decoded.doneText != null) {
            if (buffer.isEmpty) {
              buffer.write(decoded.doneText!);
              onToken?.call(decoded.doneText!);
            }
          }
        }
        return buffer.toString();
      } on _MeshChatError catch (e) {
        lastError = e;
        _log('chat',
            message: 'Mesh chat on ${target.nodeId} failed (${e.short}); '
                're-probing the mesh…');
        // A host that is merely busy gets one more chance after a backoff.
        if (e.isBusy && busyRetries < 2) {
          busyRetries++;
          tried.remove(target.endpoint);
          await Future<void>.delayed(
              Duration(milliseconds: 400 * busyRetries));
        }
        // Never retry after tokens were streamed: the answer would be
        // duplicated.
        if (buffer.isNotEmpty) rethrow;
        await _probePeers();
      } catch (e) {
        lastError = e;
        if (buffer.isNotEmpty) rethrow;
        _log('chat',
            message: 'Mesh chat on ${target.nodeId} failed '
                '(${e.toString().split('\n').first}); looking for the next host…');
        await _probePeers();
      }
    }
    throw Exception('No device answered for $what'
        '${lastError == null ? '' : ': $lastError'}');
  }

  Stream<String> _streamChat({
    required MeshChatTarget target,
    required String prompt,
    String? systemPrompt,
    List<Map<String, String>>? history,
    int? maxTokens,
  }) async* {
    final client = HttpClient();
    try {
      final req = await client
          .postUrl(Uri.parse('http://${target.endpoint}/mesh/chat'))
          .timeout(_probeTimeout);
      req.headers.contentType = ContentType.json;
      final payload = utf8.encode(jsonEncode({
        if (target.systemMode) 'mode': 'system',
        if (!target.systemMode && target.modelName != null)
          'modelName': target.modelName,
        'prompt': prompt,
        if (systemPrompt != null) 'systemPrompt': systemPrompt,
        if (history != null)
          'history': [for (final m in history) {'role': m['role'], 'content': m['content']}],
        if (maxTokens != null) 'maxTokens': maxTokens,
      }));
      _signRequest(req, payload);
      req.add(payload);
      final res = await req.close().timeout(const Duration(minutes: 10));
      if (res.statusCode != 200) {
        final body = await res.transform(utf8.decoder).join();
        throw _MeshChatError(res.statusCode, body);
      }
      await for (final chunk
          in res.transform(utf8.decoder).transform(const LineSplitter())) {
        yield chunk;
      }
    } finally {
      client.close(force: true);
    }
  }

  _ChatChunk? _decodeChunk(String line) {
    if (line.trim().isEmpty) return null;
    try {
      final map = jsonDecode(line);
      if (map is! Map) return null;
      final t = map['t'] as String?;
      final err = map['error'] as String?;
      final text = map['text'] as String?;
      final done = map['done'] == true;
      if (t != null) return _ChatChunk(token: t);
      if (err != null) return _ChatChunk(error: err);
      if (done) return _ChatChunk(doneText: text);
    } catch (_) {}
    return null;
  }

  // ── Image models from any node ────────────────────────────────────────

  /// Control endpoint of [nodeId] (the online view first), or null.
  String? _endpointFor(String nodeId) {
    final node = nodes.firstWhereOrNull((n) => n.id == nodeId && n.online) ??
        nodes.firstWhereOrNull((n) => n.id == nodeId);
    return node?.controlEndpoint;
  }

  /// Posts a small JSON request to a peer's control plane and returns the
  /// decoded answer. Throws [_MeshChatError] on a non-200 answer.
  Future<Map<String, dynamic>> _postControl(
    String endpoint,
    String path,
    Map<String, dynamic> body, {
    Duration timeout = _probeTimeout,
  }) async {
    final client = HttpClient()..connectionTimeout = _probeTimeout;
    try {
      final req = await client
          .postUrl(Uri.parse('http://$endpoint$path'))
          .timeout(_probeTimeout);
      req.headers.contentType = ContentType.json;
      final payload = utf8.encode(jsonEncode(body));
      _signRequest(req, payload);
      req.add(payload);
      final res = await req.close().timeout(timeout);
      final text = await res.transform(utf8.decoder).join();
      Map<String, dynamic> map = {};
      try {
        final decoded = jsonDecode(text);
        if (decoded is Map) map = Map<String, dynamic>.from(decoded);
      } catch (_) {}
      if (res.statusCode != 200) {
        throw _MeshChatError(
            res.statusCode, map['error']?.toString() ?? text.trim());
      }
      return map;
    } finally {
      client.close(force: true);
    }
  }

  /// Asks another mesh device to load an image model that is on its disk.
  /// Returns the host's answer (ok, loaded, modelName, backend, …).
  Future<Map<String, dynamic>> loadImageRemote({
    required String nodeId,
    required String filename,
    String? path,
    String? taesdPath,
  }) async {
    final endpoint = _endpointFor(nodeId);
    if (endpoint == null) {
      throw Exception('${_name(nodeId)} is not reachable right now');
    }
    return _postControl(
      endpoint,
      '/mesh/load-image',
      {
        'filename': filename,
        if (path != null) 'path': path,
        if (taesdPath != null) 'taesdPath': taesdPath,
      },
      // The host may need up to two minutes to load the weights.
      timeout: const Duration(minutes: 5),
    );
  }

  /// Asks another mesh device to unload its image model.
  Future<Map<String, dynamic>> unloadImageRemote(
      {required String nodeId}) async {
    final endpoint = _endpointFor(nodeId);
    if (endpoint == null) {
      throw Exception('${_name(nodeId)} is not reachable right now');
    }
    return _postControl(endpoint, '/mesh/unload-image', const {},
        timeout: const Duration(seconds: 30));
  }

  /// Asks another mesh device to unload its text model. [modelName] makes the
  /// host refuse (409) when it swapped models since we last probed it.
  Future<Map<String, dynamic>> unloadRemote({
    required String nodeId,
    String? modelName,
  }) async {
    final endpoint = _endpointFor(nodeId);
    if (endpoint == null) {
      throw Exception('${_name(nodeId)} is not reachable right now');
    }
    return _postControl(
      endpoint,
      '/mesh/unload',
      {if (modelName != null) 'modelName': modelName},
      timeout: const Duration(seconds: 30),
    );
  }

  /// Generates an image on an explicit mesh node, failing over to other
  /// devices hosting the same image model. Returns the PNG bytes.
  Future<Uint8List> generateImageRemoteTo({
    required String nodeId,
    String? modelName,
    required String prompt,
    void Function(int step, int total)? onProgress,
  }) async {
    final wanted = MeshLogic.normalizeModelName(modelName);
    List<MeshChatTarget> resolve() => MeshLogic.imageTargets(
          nodes: nodes,
          selfId: this.nodeId,
          preferredNodeId: nodeId,
          modelName: wanted,
        );
    // A device we picked before a restart may still be marked offline in a
    // stale view: probe once before giving up.
    if (resolve().isEmpty) {
      await _probePeers();
      if (resolve().isEmpty) {
        throw Exception(
            '${_name(nodeId)} does not host an image model right now');
      }
    }
    return _collectImage(
      what: wanted ?? 'the mesh image model',
      resolveTargets: resolve,
      prompt: prompt,
      onProgress: onProgress,
    );
  }

  /// Generates on the best reachable image host, retrying on another one
  /// when the host is gone, busy or swapped models. [resolveTargets] is
  /// re-evaluated after every failed attempt.
  Future<Uint8List> _collectImage({
    required String what,
    required List<MeshChatTarget> Function() resolveTargets,
    required String prompt,
    void Function(int step, int total)? onProgress,
  }) async {
    final tried = <String>{};
    Object? lastError;
    var busyRetries = 0;
    while (true) {
      MeshChatTarget? target;
      for (final t in resolveTargets()) {
        if (tried.add(t.endpoint)) {
          target = t;
          break;
        }
      }
      if (target == null) break;
      Uint8List? image;
      try {
        await for (final chunk
            in _streamImage(target: target, prompt: prompt)) {
          final decoded = _decodeImageChunk(chunk);
          if (decoded == null) continue;
          if (decoded.error != null) throw Exception(decoded.error);
          final progress = decoded.progress;
          if (progress != null) {
            onProgress?.call(progress.$1, progress.$2);
          }
          if (decoded.imageBase64 != null) {
            image = base64Decode(decoded.imageBase64!);
          }
        }
        if (image != null) return image;
        throw Exception('the host returned no image');
      } on _MeshChatError catch (e) {
        lastError = e;
        _log('image',
            message: 'Mesh image on ${target.nodeId} failed (${e.short}); '
                're-probing the mesh…');
        // A host that is merely busy gets one more chance after a backoff.
        if (e.isBusy && busyRetries < 2) {
          busyRetries++;
          tried.remove(target.endpoint);
          await Future<void>.delayed(
              Duration(milliseconds: 400 * busyRetries));
        }
        await _probePeers();
      } catch (e) {
        lastError = e;
        _log('image',
            message: 'Mesh image on ${target.nodeId} failed '
                '(${e.toString().split('\n').first}); looking for the next host…');
        await _probePeers();
      }
    }
    throw Exception('No device answered for $what'
        '${lastError == null ? '' : ': $lastError'}');
  }

  Stream<String> _streamImage({
    required MeshChatTarget target,
    required String prompt,
  }) async* {
    final client = HttpClient();
    try {
      final req = await client
          .postUrl(Uri.parse('http://${target.endpoint}/mesh/image'))
          .timeout(_probeTimeout);
      req.headers.contentType = ContentType.json;
      final payload = utf8.encode(jsonEncode({
        if (target.modelName != null) 'modelName': target.modelName,
        'prompt': prompt,
      }));
      _signRequest(req, payload);
      req.add(payload);
      // A diffusion render can take minutes on a phone.
      final res = await req.close().timeout(const Duration(minutes: 10));
      if (res.statusCode != 200) {
        final body = await res.transform(utf8.decoder).join();
        throw _MeshChatError(res.statusCode, body);
      }
      await for (final chunk
          in res.transform(utf8.decoder).transform(const LineSplitter())) {
        yield chunk;
      }
    } finally {
      client.close(force: true);
    }
  }

  _ImageChunk? _decodeImageChunk(String line) {
    if (line.trim().isEmpty) return null;
    try {
      final map = jsonDecode(line);
      if (map is! Map) return null;
      final err = map['error'] as String?;
      if (err != null) return _ImageChunk(error: err);
      final image = map['image'] as String?;
      if (map['done'] == true && image != null) {
        return _ImageChunk(imageBase64: image);
      }
      final step = (map['step'] as num?)?.toInt();
      final total = (map['total'] as num?)?.toInt();
      if (step != null && total != null) {
        return _ImageChunk(progress: (step, total));
      }
    } catch (_) {}
    return null;
  }

  // ── Logging ────────────────────────────────────────────────────────────

  void _log(String kind,
      {String? deviceId, String? deviceName, required String message}) {
    final event = MeshNetEvent(
      tsMs: DateTime.now().millisecondsSinceEpoch,
      kind: kind,
      deviceId: deviceId,
      deviceName: deviceName,
      message: message,
    );
    netEvents.insert(0, event);
    if (netEvents.length > _maxNetEvents) {
      netEvents.removeRange(_maxNetEvents, netEvents.length);
    }
    _hive.setSetting(
        'mesh_netlog', [for (final e in netEvents) e.toMap()]);
    Get.find<AppLogService>().info('[Mesh] $message');
  }

  /// Network analysis for the UI: recent events, grouped.
  List<MeshNetEvent> recentEvents({int limit = 30}) =>
      netEvents.take(limit).toList();
}

class _ChatChunk {
  final String? token;
  final String? error;
  final String? doneText;
  const _ChatChunk({this.token, this.error, this.doneText});
}

/// One ndjson line from a mesh image host: a progress update or the final
/// base64 PNG (or an error).
class _ImageChunk {
  final (int, int)? progress;
  final String? imageBase64;
  final String? error;
  const _ImageChunk({this.progress, this.imageBase64, this.error});
}

/// A non-200 answer from a mesh host's `/mesh/chat` or `/mesh/image`.
class _MeshChatError implements Exception {
  final int status;
  final String body;

  const _MeshChatError(this.status, this.body);

  bool get isBusy => status == 429;

  String get short => '$status ${body.trim()}';

  @override
  String toString() => 'Host refused the prompt ($short)';
}
