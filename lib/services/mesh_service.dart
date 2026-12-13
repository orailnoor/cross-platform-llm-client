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
import 'dart:typed_data' show BytesBuilder;
import 'dart:io'
    show
        ContentType,
        File,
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
import 'app_log_service.dart';
import 'cluster_service.dart';
import 'hive_service.dart';
import 'inference_service.dart';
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

  /// Nodes learned through announcements or heartbeats (they may not be RPC
  /// workers of ours — e.g. our master). Persisted so elections and
  /// heartbeats survive an app restart.
  Map<String, MeshPeerMeta> _announced = {};

  /// Passcode-derived HMAC key (never the passcode itself) and the public
  /// group id derived from it. Null when no mesh passcode is configured.
  List<int>? _passcodeKey;
  String? _groupId;

  /// LAN discovery used by autoconnect when a passcode is set.
  MeshDiscovery? _discovery;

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
    // Migration from the old Master/Worker switch.
    final wasEnabled =
        _hive.getSetting<bool>('mesh_cluster_enabled') ??
            _hive.getSetting<bool>(AppConstants.keyClusterEnabled) ??
            false;
    autoconnect.value = _hive.getSetting<bool>('mesh_autoconnect') ?? false;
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
  /// discovery socket go stale. On resume, probe, re-announce and restart
  /// discovery right away instead of waiting for the next heartbeat.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || !clusterEnabled.value) return;
    unawaited(() async {
      await _refreshLinks();
      await _probePeers();
      await _announceToMaster();
      await _syncDiscovery();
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

    // Let other devices find this node in pairing codes.
    cluster.meshQrExtras = {
      'nid': nodeId,
      'cport': '$controlPort',
      'mname': nodeName,
    };

    // First node that turns the mesh on is the master until election moves
    // it. This is "the device you pair from is the master".
    if (masterId.value == null) {
      masterId.value = nodeId;
      _log('master', message:
          '${_name(nodeId)} became master (first device in the mesh)');
    }
    _rebuildNodes();

    // Contribute unless we're on a slow link.
    await _applyLocalPolicy();

    // Let the master know we exist (worker side after re-enabling).
    unawaited(_announceToMaster());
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
    nodes.removeWhere((n) => n.id != nodeId);
    await cluster.stopWorker();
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

  /// Starts/stops passcode-grouped LAN discovery alongside autoconnect.
  Future<void> _syncDiscovery() async {
    final key = _passcodeKey;
    if (!clusterEnabled.value || !autoconnect.value || key == null) {
      await _discovery?.stop();
      _discovery = null;
      return;
    }
    if (_discovery?.running ?? false) return;
    final discovery = MeshDiscovery(
      nodeId: nodeId,
      nodeName: nodeName,
      controlPort: controlPort,
      key: key,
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

  /// A device of the same passcode group answered. It may be the master
  /// (which often runs no RPC worker), so it is folded in as a mesh node
  /// even when there is nothing to pair.
  Future<void> _onDiscoveredPeer(MeshDiscoveryPeer peer) async {
    if (!clusterEnabled.value || !autoconnect.value || peer.id == nodeId) {
      return;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final isNew = !_announced.containsKey(peer.id);
    final last = _lastDiscoveryAt[peer.id] ?? 0;
    if (!isNew && now - last < 15000) return;
    _lastDiscoveryAt[peer.id] = now;
    _noteAutoconnectActivity();

    _rememberAnnounced(peer.id, peer.name, peer.controlEndpoint);

    final theirMaster = peer.masterId;
    if (theirMaster != null &&
        theirMaster != nodeId &&
        (masterId.value == null ||
            (masterId.value == nodeId && preferredMaster == null))) {
      masterId.value = theirMaster;
      _log('master',
          deviceId: theirMaster,
          deviceName: _name(theirMaster),
          message: '${_name(theirMaster)} is the master of this mesh');
      _adoptMasterNode(
          theirMaster,
          theirMaster == peer.id ? peer.name : _name(theirMaster),
          theirMaster == peer.id ? peer.controlEndpoint : 'unknown');
    }

    // Pair the worker half only when the peer advertises an RPC worker.
    final rpc = peer.rpcEndpoint;
    if (rpc != null && rpc.isNotEmpty) {
      final cluster = Get.find<ClusterService>();
      if (!cluster.workers.any((w) => w.endpoint == rpc)) {
        final cport = int.tryParse(peer.controlEndpoint.split(':').last);
        final error = await cluster.addManual(rpc,
            peerNodeId: peer.id,
            peerControlPort: cport,
            peerName: peer.name);
        if (error == null) {
          _log('paired',
              deviceId: peer.id,
              deviceName: peer.name,
              message:
                  '${peer.name} ($rpc) joined the mesh (autoconnect)');
        } else {
          _log('error',
              message: 'Autoconnect could not add ${peer.name}: $error');
        }
      }
    }

    await _announceToEndpoint(peer.controlEndpoint);
    _rebuildNodes();
    _runElection(reason: 'discovered ${peer.name}');
  }

  /// One autoconnect round. With a passcode, LAN discovery does the work
  /// (it also finds masters without an RPC worker); without one, the old
  /// worker-only nearby scan is kept.
  Future<void> _autoconnectTick() async {
    if (!clusterEnabled.value || !autoconnect.value) return;
    if (_passcodeKey != null) {
      await _discovery?.announce();
      // Broadcasts are often filtered (Wi-Fi AP isolation, multicast
      // filtering, firewalls), so also push a unicast hello to every peer we
      // know: a device that missed an announcement re-attaches on its own.
      final now = DateTime.now().millisecondsSinceEpoch;
      _lastDiscoveryAt.removeWhere((_, at) => now - at > 300000);
      final peers = _announced.values.toList()
        ..sort((a, b) => b.sinceMs.compareTo(a.sinceMs));
      for (final peer in peers.take(8)) {
        if (peer.controlEndpoint.isEmpty) continue;
        await _announceToEndpoint(peer.controlEndpoint);
      }
      return;
    }
    final cluster = Get.find<ClusterService>();
    if (!ClusterService.isSupported || cluster.isScanning.value) return;
    try {
      await cluster.scanNearby();
    } catch (e) {
      _log('error', message: 'Autoconnect: nearby search failed: $e');
      return;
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

  // ── Master selection ───────────────────────────────────────────────────

  /// User picks a master. Persisted and honoured by election on all nodes
  /// that hear about it (pushed to peers right away).
  Future<void> setPreferredMaster(String id) async {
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
    if (keep.systemModels.isEmpty && other.systemModels.isNotEmpty) {
      keep.systemModels = other.systemModels;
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
  }

  Future<void> _probePeer(MeshNodeInfo node) async {
    final cluster = Get.find<ClusterService>();
    final rpc = node.rpcEndpoint;
    final info = await _fetchInfo(node.controlEndpoint);
    final unauthorized = info?['unauthorized'] == true;
    if (unauthorized) {
      _logOnce('auth-${node.id}',
          'Passcode mismatch with ${node.name}: both devices must use the '
          'same mesh passcode');
    }
    final online = info != null ||
        (rpc != null && await cluster.probeEndpoint(rpc));
    final previous = node.state;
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
    if (info['modelLoaded'] == true) node.modelLoaded = true;
    if (info['modelName'] is String) node.modelName = info['modelName'];
    if (info['modelPath'] is String) node.modelPath = info['modelPath'];
    final systemAi = info['systemAi'];
    if (systemAi is Map && systemAi['models'] is List) {
      node.systemModels = [for (final m in systemAi['models'] as List) '$m'];
    }
    _rememberAnnounced(
        (info['id'] as String?) ?? node.id,
        (info['name'] as String?) ?? node.name,
        node.controlEndpoint,
        sinceMs: (info['sinceMs'] as num?)?.toInt());
    if (info['isMaster'] == true && masterId.value == null) {
      masterId.value = node.id;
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
    if (current != null &&
        current != nodeId &&
        preferredMaster == null &&
        _nodeById(current).online) {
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
      masterId.value = elected;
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
    if (node.id == nodeId) return localPolicy.value.contributes;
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
      _lastFailoverAt = DateTime.now();
      final misses = _offlineMisses[masterId.value] ?? 0;
      if (misses >= _failoverAfterMisses) {
        final target = MeshLogic.failoverTarget(
            nodes: nodes, selfId: nodeId, preferredId: preferredMaster);
        if (target == nodeId && _mayHost(selfNode ?? _selfPlaceholder())) {
          _log('failover',
              deviceId: nodeId,
              deviceName: nodeName,
              message: 'Master was lost — this device takes over and '
                  'reloads the model');
          masterId.value = nodeId;
          _pendingMasterReload = true;
          await _reloadModel(reason: 'failover (master was lost)');
        } else if (target != null) {
          _log('failover',
              deviceId: target,
              deviceName: _name(target),
              message:
                  'Master was lost — ${_name(target)} should take over');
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
    if (lanAddress != null && cluster.wifiAddress.value != lanAddress) {
      cluster.wifiAddress.value = lanAddress;
    }
    unawaited(_applyLocalPolicy());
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
        case '/mesh/pair':
          await _handlePair(request, body);
        case '/mesh/load':
          await _handleLoad(request, body);
        case '/mesh/chat':
          await _handleChat(request, body);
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
      'clusterEnabled': clusterEnabled.value,
      'isMaster': selfIsMaster,
      'modelLoaded': inference?.isModelLoaded.value ?? false,
      'modelName': inference?.loadedModelName.value ?? '',
      'rpcEndpoint': cluster.worker.value.running
          ? '${_selfLanAddress() ?? ''}:${_workerPort()}'
          : null,
      'controlEndpoint': '${_selfLanAddress() ?? '127.0.0.1'}:$controlPort',
      'link': _linkLabel(localLink.value),
      'latencyMs': null,
      'freeRamMb': _freeRamMb(),
      'sinceMs': _sinceMs(),
      'generating': inference?.isGenerating.value ?? false,
      'split': cluster.splitSummary,
      'modelHost': modelHost.value?.controlEndpoint,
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
  Map<String, dynamic>? _systemAiJson() {
    if (!Get.isRegistered<SystemAiService>()) return null;
    final service = Get.find<SystemAiService>();
    if (!service.isSupportedPlatform) return null;
    final availability = service.availability.value;
    return {
      'engine': service.platformEngineName,
      'available': availability?.available ?? false,
      'downloadable': availability?.downloadable ?? false,
      'status': availability?.status ?? 'unknown',
      'models': [service.platformEngineName],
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
    final announcedModelPath = body['modelPath'] as String?;
    if (announcedModelPath != null && announcedModelPath.isNotEmpty) {
      await _hive.setSetting(
          AppConstants.keyLocalModelPath, announcedModelPath);
      final announcedModelName = body['modelName'] as String?;
      if (announcedModelName != null && announcedModelName.isNotEmpty) {
        await _hive.setSetting(
            AppConstants.keyLocalModelName, announcedModelName);
      }
    }
    // Learn/refresh the sender.
    _rememberAnnounced(senderId, senderName,
        body['controlEndpoint'] as String?,
        sinceMs: (body['sinceMs'] as num?)?.toInt());
    final known = nodes.firstWhereOrNull((n) => n.id == senderId);
    if (known != null) {
      known.state = NodeState.online;
      known.name = senderName;
      known.modelLoaded = body['modelLoaded'] == true;
      known.modelName = body['modelName'] as String?;
      known.modelPath = body['modelPath'] as String?;
      nodes.refresh();
    } else {
      nodes.add(MeshNodeInfo(
        id: senderId,
        name: senderName,
        state: NodeState.online,
        modelLoaded: body['modelLoaded'] == true,
        modelName: body['modelName'] as String?,
        modelPath: body['modelPath'] as String?,
        sinceMs: (body['sinceMs'] as num?)?.toInt() ?? 0,
        pairedAtMs: DateTime.now().millisecondsSinceEpoch,
      ));
    }
    _log('online',
        deviceId: senderId,
        deviceName: senderName,
        message: '$senderName announced itself');
    // Adopt the sender's master if we don't have one (worker joining a mesh).
    if (senderMaster != null &&
        senderMaster != senderId &&
        senderMaster != nodeId &&
        (masterId.value == null ||
            (masterId.value == nodeId && preferredMaster == null))) {
      masterId.value = senderMaster;
      _log('master',
          deviceId: senderMaster,
          deviceName: _name(senderMaster),
          message: '${_name(senderMaster)} is the master of this mesh');
      _adoptMasterNode(
          senderMaster,
          senderName,
          (body['controlEndpoint'] as String?) ?? 'unknown');
    }
    // Remember where our master's control plane lives so we can announce to
    // it again after a restart.
    final senderEndpoint = body['controlEndpoint'] as String?;
    if (senderMaster == senderId && senderEndpoint != null) {
      await _setMasterEndpoint(senderEndpoint);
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
    masterId.value = id;
    if (by != null) {
      final source = nodes.firstWhereOrNull((n) => n.id == by);
      if (source != null) {
        source.modelLoaded = body['modelLoaded'] == true;
        source.modelName = body['modelName'] as String?;
        source.modelPath = body['modelPath'] as String?;
        nodes.refresh();
      }
    }
    _log('master',
        deviceId: id,
        deviceName: _name(id),
        message: '${_name(by)} set ${_name(id)} as master');
    await _pushMasterChoice(id);
    await _json(request, {'ok': true});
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
    final availability =
        service.availability.value ?? await service.refreshAvailability();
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
        request.response.add(utf8
            .encode('${jsonEncode({'done': true, 'text': text})}\n'));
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
    if (endpoint == null) return;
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
      final payload = utf8.encode(jsonEncode({
        'id': nodeId,
        'name': nodeName,
        'master': masterId.value,
        'modelLoaded': Get.find<InferenceService>().isModelLoaded.value,
        'modelPath': modelPathOverride ?? _modelPath(),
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
      if (info is Map) {
        // Adopt the peer's master when we have none of our own.
        final theirMaster = info['master'] as String?;
        final theirId = info['id'] as String?;
        if (masterId.value == null && theirMaster != null) {
          masterId.value = theirMaster;
          _log('master',
              deviceId: theirMaster,
              deviceName: _name(theirMaster),
              message: 'Joined ${theirId ?? 'the mesh'} — its master '
                  'is ${_name(theirMaster)}');
          _adoptMasterNode(
              theirMaster,
              (info['name'] as String?) ?? theirMaster,
              endpoint);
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
        }));
        _signRequest(req, payload);
        req.add(payload);
        final res = await req.close().timeout(_probeTimeout);
        await res.drain();
        client.close(force: true);
      } catch (_) {}
    }
  }

  // ── Chat from any node ─────────────────────────────────────────────────

  /// The control endpoint of the node currently hosting the model, or null.
  String? get chatTargetEndpoint {
    if (selfHostsModel) return null; // local generation is faster
    final host = modelHost.value;
    if (host != null && host.id != nodeId && host.online) {
      return host.controlEndpoint;
    }
    return null;
  }

  /// Streams a prompt to the node hosting the model. Follows a master
  /// failover once: if the host is lost mid-generation the mesh has usually
  /// already elected a new one, and this retries there.
  Future<String> generateRemote({
    required String prompt,
    String? systemPrompt,
    List<Map<String, String>>? conversationHistory,
    int? maxTokens,
    void Function(String token)? onToken,
  }) async {
    final target = chatTargetEndpoint;
    if (target == null) {
      throw Exception('No mesh device currently hosts a model');
    }
    return _collectChat(
      endpoint: target,
      prompt: prompt,
      systemPrompt: systemPrompt,
      conversationHistory: conversationHistory,
      maxTokens: maxTokens,
      onToken: onToken,
    );
  }

  /// Streams a prompt to one explicit node and model kind. Used when the user
  /// picked a model from another device in the model list.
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
    // Prefer the picked device, then any other device hosting the same model
    // (failover when one device drops off the network).
    final candidates = <MeshNodeInfo>[];
    final explicit = nodes.firstWhereOrNull((n) => n.id == nodeId);
    if (explicit != null) candidates.add(explicit);
    if (modelName != null && modelName.isNotEmpty) {
      for (final n in nodes) {
        if (n.id == nodeId || !n.online || n.controlEndpoint == null) continue;
        final hosts = systemMode
            ? n.systemModels.contains(modelName)
            : n.modelLoaded && n.modelName == modelName;
        if (hosts) candidates.add(n);
      }
    }
    final reachable = candidates
        .where((n) => n.online && n.controlEndpoint != null)
        .toList();
    if (reachable.isEmpty) {
      throw Exception('${_name(nodeId)} is not reachable right now');
    }
    Object? lastError;
    for (final node in reachable) {
      try {
        return await _collectChat(
          endpoint: node.controlEndpoint!,
          prompt: prompt,
          systemPrompt: systemPrompt,
          conversationHistory: conversationHistory,
          maxTokens: maxTokens,
          systemMode: systemMode,
          onToken: onToken,
        );
      } catch (e) {
        lastError = e;
      }
    }
    throw Exception('No device hosting $modelName answered: $lastError');
  }

  Future<String> _collectChat({
    required String endpoint,
    required String prompt,
    String? systemPrompt,
    List<Map<String, String>>? conversationHistory,
    int? maxTokens,
    bool systemMode = false,
    void Function(String token)? onToken,
  }) async {
    final buffer = StringBuffer();
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        await for (final chunk in _streamChat(
            endpoint, prompt, systemPrompt, conversationHistory, maxTokens,
            systemMode: systemMode)) {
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
      } catch (e) {
        _log('chat',
            message: 'Mesh chat failed (${e.toString().split('\n').first}); '
                'looking for the next host…');
        await _probePeers();
        if (attempt == 1) rethrow;
      }
    }
    return buffer.toString();
  }

  Stream<String> _streamChat(
      String endpoint,
      String prompt,
      String? systemPrompt,
      List<Map<String, String>>? history,
      int? maxTokens,
      {bool systemMode = false}) async* {
    final client = HttpClient();
    try {
      final req = await client
          .postUrl(Uri.parse('http://$endpoint/mesh/chat'))
          .timeout(_probeTimeout);
      req.headers.contentType = ContentType.json;
      final payload = utf8.encode(jsonEncode({
        if (systemMode) 'mode': 'system',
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
        throw Exception('Host refused the prompt ($body)');
      }
      final lineBuffer = StringBuffer();
      await for (final chunk
          in res.transform(utf8.decoder).transform(const LineSplitter())) {
        yield chunk;
        lineBuffer.clear();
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
