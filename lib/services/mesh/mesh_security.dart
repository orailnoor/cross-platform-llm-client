// Passcode-derived shared secrets for the device mesh.
//
// The user's mesh passcode never leaves the device: the app stores an HMAC
// key derived from it, advertises a group id derived from the key, and signs
// every control-plane request with the key. Devices that entered the same
// passcode derive the same key, so they recognise and trust each other;
// everyone else can neither join the group nor call the mesh API.
//
// This authenticates requests and protects their integrity. It is not
// transport encryption: on an untrusted network, run the mesh over
// Tailscale/WireGuard or another encrypted tunnel.
library;

import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

class MeshSecurity {
  static const _keySalt = 'privatelm-mesh-key-v1';
  static const _groupContext = 'privatelm-mesh-group-v1';
  static const _authContext = 'privatelm-mesh-auth-v2';
  static const _discoveryContext = 'privatelm-mesh-discovery-v2';

  /// Derives the stored HMAC key from a user passcode. Only this key is
  /// persisted, never the passcode itself.
  static List<int> deriveKey(String passcode) =>
      _hmac(utf8.encode(passcode), _keySalt);

  /// Short public group id. Safe to broadcast: it is an HMAC of the derived
  /// key, so it reveals no usable information about the passcode.
  static String groupId(List<int> key) =>
      _hex(_hmac(key, _groupContext).sublist(0, 16));

  /// Canonical string signed for one control-plane request.
  static String canonical({
    required String nodeId,
    required int tsMs,
    required String nonce,
    required String method,
    required String path,
    required List<int> body,
  }) =>
      '$_authContext\n$nodeId\n$tsMs\n$nonce\n${method.toUpperCase()}\n'
      '$path\n${sha256.convert(body)}';

  static String sign({
    required List<int> key,
    required String nodeId,
    required int tsMs,
    required String nonce,
    required String method,
    required String path,
    required List<int> body,
  }) =>
      _hex(_hmac(
          key,
          canonical(
            nodeId: nodeId,
            tsMs: tsMs,
            nonce: nonce,
            method: method,
            path: path,
            body: body,
          )));

  static bool verify({
    required List<int> key,
    required String nodeId,
    required int tsMs,
    required String nonce,
    required String method,
    required String path,
    required List<int> body,
    required String signature,
  }) {
    final expected = sign(
      key: key,
      nodeId: nodeId,
      tsMs: tsMs,
      nonce: nonce,
      method: method,
      path: path,
      body: body,
    );
    return constantTimeEquals(expected, signature);
  }

  /// Signs one discovery announcement (the payload fields, without `sig`).
  static String signDiscovery({
    required List<int> key,
    required String groupId,
    required String nodeId,
    required int controlPort,
    required String? rpcEndpoint,
    required String? masterId,
    required int tsMs,
    required String nonce,
  }) =>
      _hex(_hmac(
          key,
          '$_discoveryContext\n$groupId\n$nodeId\n$controlPort\n'
          '${rpcEndpoint ?? ''}\n${masterId ?? ''}\n$tsMs\n$nonce'));

  static bool verifyDiscovery({
    required List<int> key,
    required String groupId,
    required String nodeId,
    required int controlPort,
    required String? rpcEndpoint,
    required String? masterId,
    required int tsMs,
    required String nonce,
    required String signature,
  }) {
    final expected = signDiscovery(
      key: key,
      groupId: groupId,
      nodeId: nodeId,
      controlPort: controlPort,
      rpcEndpoint: rpcEndpoint,
      masterId: masterId,
      tsMs: tsMs,
      nonce: nonce,
    );
    return constantTimeEquals(expected, signature);
  }

  static String newNonce() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  static String hex(List<int> bytes) => _hex(bytes);

  static List<int>? tryHexDecode(String? value) {
    if (value == null || value.isEmpty || value.length.isOdd) return null;
    try {
      return [
        for (var i = 0; i < value.length; i += 2)
          int.parse(value.substring(i, i + 2), radix: 16),
      ];
    } catch (_) {
      return null;
    }
  }

  /// Compares two strings without leaking where they first differ.
  static bool constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  static List<int> _hmac(List<int> key, String message) =>
      Hmac(sha256, key).convert(utf8.encode(message)).bytes;

  static String _hex(List<int> bytes) =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

/// Remembers recently seen request nonces so a captured request cannot be
/// replayed. Expired entries are pruned on insert.
class MeshReplayCache {
  MeshReplayCache({
    this.window = const Duration(minutes: 2),
    this.maxEntries = 512,
  });

  final Duration window;
  final int maxEntries;
  final _seen = <String, int>{};

  /// Returns true the first time a (node, nonce) pair is seen inside the
  /// time window, false for stale or replayed requests.
  bool accept({
    required String nodeId,
    required String nonce,
    required int tsMs,
    int? nowMs,
  }) {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    if ((now - tsMs).abs() > window.inMilliseconds) return false;
    final id = '$nodeId:$nonce';
    if (_seen.containsKey(id)) return false;
    _seen[id] = tsMs;
    if (_seen.length > maxEntries) {
      final cutoff = now - window.inMilliseconds;
      _seen.removeWhere((_, ts) => ts < cutoff);
      while (_seen.length > maxEntries) {
        _seen.remove(_seen.keys.first);
      }
    }
    return true;
  }
}
