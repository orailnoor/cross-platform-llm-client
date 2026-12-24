// LAN discovery for the device mesh.
//
// Discovery has two layers, mirroring the model-sharing service:
// 1. UDP broadcast announcements that carry the group id and (with a
//    passcode) an HMAC signature. Only devices of the same group accept each
//    other: devices that entered the same passcode, or all devices without a
//    passcode (the open group has an empty group id). The passcode itself is
//    never sent.
// 2. A rate-limited TCP probe of the local /24 on the control port, for
//    networks that filter broadcasts (Windows Firewall, Android multicast
//    filtering, Wi-Fi AP isolation).
//
// A discovered peer is handed to [onPeer]; the mesh service decides whether
// to pair its RPC worker and how to fold it into the node view.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../core/platform_caps.dart';

import 'mesh_security.dart';

/// One device found on the LAN that belongs to the same mesh group.
class MeshDiscoveryPeer {
  final String id;
  final String name;
  final String controlEndpoint;
  final String? rpcEndpoint;
  final String? masterId;

  const MeshDiscoveryPeer({
    required this.id,
    required this.name,
    required this.controlEndpoint,
    this.rpcEndpoint,
    this.masterId,
  });
}

class MeshDiscovery {
  MeshDiscovery({
    required this.nodeId,
    required this.nodeName,
    required this.controlPort,
    required this.key,
    required this.onPeer,
    this.rpcEndpoint,
    this.masterId,
  }) : groupId = key == null ? '' : MeshSecurity.groupId(key);

  /// UDP port used for announcements. Distinct from the model-sharing and
  /// storage discovery ports (50054 and 50056).
  static const port = 50062;
  static const _type = 'privatelm-mesh-v2';
  static const _maxTsSkew = Duration(minutes: 2);

  final String nodeId;
  final String nodeName;
  final int controlPort;

  /// Passcode-derived HMAC key, or null for an open mesh. Open devices form
  /// the group with the empty id and announce without a signature.
  final List<int>? key;
  final String groupId;
  final void Function(MeshDiscoveryPeer peer) onPeer;
  final String? Function()? rpcEndpoint;
  final String? Function()? masterId;

  RawDatagramSocket? _socket;
  Timer? _announceTimer;
  Timer? _scanTimer;
  final _lastReply = <String, int>{};
  final _seenNonces = MeshReplayCache();
  final _lastSubnetScan = <String, int>{};
  List<String> _localAddresses = const [];

  /// Set by [stop]; a bind that completes afterwards is closed again instead
  /// of resurrecting a stopped discovery (app suspend, network change).
  bool _wantRunning = false;

  bool get running => _socket != null;

  Future<List<String>> _refreshLocalAddresses() async {
    try {
      final interfaces = await NetworkInterface.list(
          type: InternetAddressType.IPv4, includeLoopback: false);
      _localAddresses = [
        for (final i in interfaces)
          for (final a in i.addresses) a.address,
      ];
    } catch (_) {
      _localAddresses = const [];
    }
    return _localAddresses;
  }

  Future<void> start() async {
    if (_socket != null) return;
    _wantRunning = true;
    await _refreshLocalAddresses();
    try {
      final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, port,
          reuseAddress: true,
          // reusePort is missing on Windows and rejected on Android.
          reusePort: PlatformCaps.supportsReusePort(PlatformCaps.current));
      // stop() may have run while bind() was in flight (app suspended, mesh
      // turned off): don't resurrect a stopped discovery.
      if (!_wantRunning) {
        socket.close();
        return;
      }
      socket.broadcastEnabled = true;
      _socket = socket;
      socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        final datagram = socket.receive();
        if (datagram == null) return;
        _handleAnnouncement(datagram.data, datagram.address.address);
      });
      _announceTimer =
          Timer.periodic(const Duration(seconds: 5), (_) => announce());
      _scanTimer = Timer.periodic(
          const Duration(seconds: 60), (_) => _probeSubnet());
      await announce();
      unawaited(_probeSubnet());
    } catch (_) {
      await stop();
    }
  }

  Future<void> stop() async {
    _wantRunning = false;
    _announceTimer?.cancel();
    _announceTimer = null;
    _scanTimer?.cancel();
    _scanTimer = null;
    _socket?.close();
    _socket = null;
  }

  /// Broadcasts this device's announcement (or sends it to [target] only).
  Future<void> announce({InternetAddress? target}) async {
    final socket = _socket;
    if (socket == null) return;
    final payload = utf8.encode(jsonEncode(_payload()));
    if (target != null) {
      try {
        socket.send(payload, target, port);
      } catch (_) {}
      return;
    }
    final targets = <InternetAddress>[InternetAddress('255.255.255.255')];
    for (final address in await _refreshLocalAddresses()) {
      final parts = address.split('.');
      if (parts.length != 4) continue;
      targets.add(InternetAddress('${parts[0]}.${parts[1]}.${parts[2]}.255'));
    }
    for (final t in targets.toSet()) {
      try {
        socket.send(payload, t, port);
      } catch (_) {}
    }
  }

  Map<String, dynamic> _payload() {
    final ts = DateTime.now().millisecondsSinceEpoch;
    final nonce = MeshSecurity.newNonce();
    final rpc = rpcEndpoint?.call();
    final master = masterId?.call();
    final key = this.key;
    final sig = key == null
        ? null
        : MeshSecurity.signDiscovery(
            key: key,
            groupId: groupId,
            nodeId: nodeId,
            controlPort: controlPort,
            rpcEndpoint: rpc,
            masterId: master,
            tsMs: ts,
            nonce: nonce,
          );
    return {
      't': _type,
      'gid': groupId,
      'id': nodeId,
      'name': nodeName,
      'cport': controlPort,
      'rpc': rpc,
      'master': master,
      'ts': ts,
      'nonce': nonce,
      if (sig != null) 'sig': sig,
    };
  }

  void _handleAnnouncement(List<int> data, String host) {
    if (_localAddresses.contains(host)) return;
    final peer = _parsePeer(data, host);
    if (peer == null) return;
    onPeer(peer);
    // Answer a newcomer promptly so it sees us without waiting for its next
    // broadcast. Rate-limited per host to avoid announce storms.
    final now = DateTime.now().millisecondsSinceEpoch;
    final last = _lastReply[host] ?? 0;
    if (now - last > 10000) {
      _lastReply[host] = now;
      unawaited(announce(target: InternetAddress(host)));
    }
  }

  MeshDiscoveryPeer? _parsePeer(List<int> data, String host) {
    try {
      final decoded = jsonDecode(utf8.decode(data));
      if (decoded is! Map) return null;
      final map = Map<String, dynamic>.from(decoded);
      if (map['t'] != _type || map['gid'] != groupId) return null;
      final id = map['id'] as String?;
      final cport = (map['cport'] as num?)?.toInt();
      final ts = (map['ts'] as num?)?.toInt();
      final nonce = map['nonce'] as String?;
      final sig = map['sig'] as String?;
      final rpc = map['rpc'] as String?;
      final master = map['master'] as String?;
      if (id == null ||
          id == nodeId ||
          cport == null ||
          ts == null ||
          nonce == null) {
        return null;
      }
      final now = DateTime.now().millisecondsSinceEpoch;
      if ((now - ts).abs() > _maxTsSkew.inMilliseconds) return null;
      final key = this.key;
      if (key != null) {
        // Closed group: the announcement must be signed with the same
        // passcode-derived key.
        if (sig == null ||
            !MeshSecurity.verifyDiscovery(
              key: key,
              groupId: groupId,
              nodeId: id,
              controlPort: cport,
              rpcEndpoint: rpc,
              masterId: master,
              tsMs: ts,
              nonce: nonce,
              signature: sig,
            )) {
          return null;
        }
      }
      // Open group (no passcode): nothing to verify, but still drop repeated
      // announcements so one device cannot flood us.
      if (!_seenNonces.accept(nodeId: id, nonce: nonce, tsMs: ts)) {
        return null;
      }
      return MeshDiscoveryPeer(
        id: id,
        name: (map['name'] as String?) ?? id,
        controlEndpoint: '$host:$cport',
        rpcEndpoint: rpc,
        masterId: master,
      );
    } catch (_) {
      return null;
    }
  }

  /// Probes the local /24 on the control port. Only devices that answer the
  /// signed /mesh/info request belong to this passcode group.
  Future<void> _probeSubnet() async {
    if (_socket == null) return;
    if (_localAddresses.isEmpty) await _refreshLocalAddresses();
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - (_lastSubnetScan['at'] ?? 0) < 55000) return;
    _lastSubnetScan['at'] = now;
    final candidates = <String>{};
    for (final address in _localAddresses) {
      final parts = address.split('.');
      if (parts.length != 4) continue;
      for (var i = 1; i <= 254; i++) {
        final ip = '${parts[0]}.${parts[1]}.${parts[2]}.$i';
        if (ip == address) continue;
        candidates.add(ip);
      }
    }
    final list = candidates.toList();
    const batchSize = 64;
    for (var i = 0; i < list.length; i += batchSize) {
      if (_socket == null) return;
      await Future.wait(list.skip(i).take(batchSize).map(_probeHost));
    }
  }

  Future<void> _probeHost(String ip) async {
    HttpClient? client;
    try {
      client = HttpClient()
        ..connectionTimeout = const Duration(milliseconds: 700);
      const path = '/mesh/info';
      final request =
          await client.getUrl(Uri.parse('http://$ip:$controlPort$path'));
      final key = this.key;
      if (key != null) {
        final ts = DateTime.now().millisecondsSinceEpoch;
        final nonce = MeshSecurity.newNonce();
        final sig = MeshSecurity.sign(
          key: key,
          nodeId: nodeId,
          tsMs: ts,
          nonce: nonce,
          method: 'GET',
          path: path,
          body: const [],
        );
        request.headers
          ..set('x-plm-node', nodeId)
          ..set('x-plm-ts', '$ts')
          ..set('x-plm-nonce', nonce)
          ..set('x-plm-sig', sig);
      } else {
        // Open group: identify ourselves without a signature.
        request.headers.set('x-plm-node', nodeId);
      }
      final response = await request.close();
      final body = await response.transform(utf8.decoder).join();
      if (response.statusCode != HttpStatus.ok) return;
      final decoded = jsonDecode(body);
      if (decoded is! Map) return;
      final map = Map<String, dynamic>.from(decoded);
      final id = map['id'] as String?;
      if (id == null || id == nodeId) return;
      // The control plane answered, but only trust it when it belongs to the
      // same group: a passcode-protected device ignores open announcements,
      // and an open device must not pull in a protected one.
      final group = (map['groupId'] as String?) ?? '';
      if (key == null
          ? group.isNotEmpty
          : (group.isNotEmpty && group != groupId)) {
        return;
      }
      final controlEndpoint =
          map['controlEndpoint'] as String? ?? '$ip:$controlPort';
      final cport =
          int.tryParse(controlEndpoint.split(':').last) ?? controlPort;
      final peer = MeshDiscoveryPeer(
        id: id,
        name: (map['name'] as String?) ?? id,
        controlEndpoint: '$ip:$cport',
        rpcEndpoint: map['rpcEndpoint'] as String?,
        masterId: map['master'] as String?,
      );
      onPeer(peer);
    } catch (_) {
      // Host without a mesh control plane.
    } finally {
      client?.close(force: true);
    }
  }
}
