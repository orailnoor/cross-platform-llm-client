import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/mesh/mesh_security.dart';

void main() {
  group('mesh passcode derivation', () {
    test('same passcode gives the same key and group id', () {
      final a = MeshSecurity.deriveKey('correct horse battery staple');
      final b = MeshSecurity.deriveKey('correct horse battery staple');
      expect(a, b);
      expect(MeshSecurity.groupId(a), MeshSecurity.groupId(b));
    });

    test('different passcodes never share a group id', () {
      final a = MeshSecurity.groupId(MeshSecurity.deriveKey('hunter2'));
      final b = MeshSecurity.groupId(MeshSecurity.deriveKey('hunter3'));
      expect(a, isNot(b));
    });

    test('group id is public-looking, not the passcode', () {
      final gid = MeshSecurity.groupId(MeshSecurity.deriveKey('secret'));
      expect(gid, matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(gid.contains('secret'), isFalse);
    });

    test('key survives hex storage', () {
      final key = MeshSecurity.deriveKey('round trip');
      final restored = MeshSecurity.tryHexDecode(MeshSecurity.hex(key));
      expect(restored, key);
    });
  });

  group('control-plane request signatures', () {
    final key = MeshSecurity.deriveKey('mesh-pass');
    final body = utf8.encode('{"prompt":"hello"}');

    String sign({List<int>? signedBody, List<int>? signedKey}) =>
        MeshSecurity.sign(
          key: signedKey ?? key,
          nodeId: 'node-a',
          tsMs: 1700000000000,
          nonce: 'nonce-1',
          method: 'POST',
          path: '/mesh/chat',
          body: signedBody ?? body,
        );

    test('round trip verifies', () {
      expect(
          MeshSecurity.verify(
            key: key,
            nodeId: 'node-a',
            tsMs: 1700000000000,
            nonce: 'nonce-1',
            method: 'POST',
            path: '/mesh/chat',
            body: body,
            signature: sign(),
          ),
          isTrue);
    });

    test('a changed body invalidates the signature', () {
      expect(
          MeshSecurity.verify(
            key: key,
            nodeId: 'node-a',
            tsMs: 1700000000000,
            nonce: 'nonce-1',
            method: 'POST',
            path: '/mesh/chat',
            body: utf8.encode('{"prompt":"evil"}'),
            signature: sign(),
          ),
          isFalse);
    });

    test('a wrong passcode invalidates the signature', () {
      expect(
          MeshSecurity.verify(
            key: MeshSecurity.deriveKey('other-pass'),
            nodeId: 'node-a',
            tsMs: 1700000000000,
            nonce: 'nonce-1',
            method: 'POST',
            path: '/mesh/chat',
            body: body,
            signature: sign(),
          ),
          isFalse);
    });

    test('a changed path or method invalidates the signature', () {
      final signature = sign();
      expect(
          MeshSecurity.verify(
            key: key,
            nodeId: 'node-a',
            tsMs: 1700000000000,
            nonce: 'nonce-1',
            method: 'GET',
            path: '/mesh/chat',
            body: body,
            signature: signature,
          ),
          isFalse);
      expect(
          MeshSecurity.verify(
            key: key,
            nodeId: 'node-a',
            tsMs: 1700000000000,
            nonce: 'nonce-1',
            method: 'POST',
            path: '/mesh/load',
            body: body,
            signature: signature,
          ),
          isFalse);
    });

    test('constant-time compare rejects different lengths', () {
      expect(MeshSecurity.constantTimeEquals('abc', 'abcd'), isFalse);
      expect(MeshSecurity.constantTimeEquals('abc', 'abc'), isTrue);
      expect(MeshSecurity.constantTimeEquals('abc', 'abd'), isFalse);
    });
  });

  group('discovery signatures', () {
    final key = MeshSecurity.deriveKey('group-pass');
    final gid = MeshSecurity.groupId(key);

    String sign() => MeshSecurity.signDiscovery(
          key: key,
          groupId: gid,
          nodeId: 'node-a',
          controlPort: 50061,
          rpcEndpoint: '192.168.1.20:50052',
          masterId: 'node-a',
          tsMs: 1700000000000,
          nonce: 'n-1',
        );

    test('round trip verifies', () {
      expect(
          MeshSecurity.verifyDiscovery(
            key: key,
            groupId: gid,
            nodeId: 'node-a',
            controlPort: 50061,
            rpcEndpoint: '192.168.1.20:50052',
            masterId: 'node-a',
            tsMs: 1700000000000,
            nonce: 'n-1',
            signature: sign(),
          ),
          isTrue);
    });

    test('a tampered endpoint or group is rejected', () {
      expect(
          MeshSecurity.verifyDiscovery(
            key: key,
            groupId: gid,
            nodeId: 'node-a',
            controlPort: 50061,
            rpcEndpoint: '192.168.1.66:50052',
            masterId: 'node-a',
            tsMs: 1700000000000,
            nonce: 'n-1',
            signature: sign(),
          ),
          isFalse);
      expect(
          MeshSecurity.verifyDiscovery(
            key: key,
            groupId: 'ffffffffffffffffffffffffffffffff',
            nodeId: 'node-a',
            controlPort: 50061,
            rpcEndpoint: '192.168.1.20:50052',
            masterId: 'node-a',
            tsMs: 1700000000000,
            nonce: 'n-1',
            signature: sign(),
          ),
          isFalse);
    });
  });

  group('replay cache', () {
    test('accepts once inside the window', () {
      final cache = MeshReplayCache();
      expect(
          cache.accept(
              nodeId: 'a', nonce: 'n', tsMs: 1000000, nowMs: 1000000),
          isTrue);
      expect(
          cache.accept(
              nodeId: 'a', nonce: 'n', tsMs: 1000000, nowMs: 1000001),
          isFalse);
      expect(
          cache.accept(
              nodeId: 'a', nonce: 'n2', tsMs: 1000000, nowMs: 1000002),
          isTrue);
    });

    test('rejects requests outside the time window', () {
      final cache = MeshReplayCache();
      expect(
          cache.accept(
              nodeId: 'a', nonce: 'old', tsMs: 0, nowMs: 10 * 60 * 1000),
          isFalse);
    });
  });
}
