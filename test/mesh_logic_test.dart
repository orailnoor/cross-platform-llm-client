import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/mesh/mesh_logic.dart';

MeshNodeInfo node(
  String id, {
  bool online = true,
  int sinceMs = 0,
  LinkType link = LinkType.wifi,
  bool modelLoaded = false,
  bool isMaster = false,
  String? modelName,
  List<String> systemModels = const [],
  String? controlEndpoint,
}) =>
    MeshNodeInfo(
      id: id,
      name: id,
      state: online ? NodeState.online : NodeState.offline,
      linkType: link,
      modelLoaded: modelLoaded,
      modelName: modelName,
      systemModels: systemModels,
      controlEndpoint: controlEndpoint,
      isMaster: isMaster,
      sinceMs: sinceMs,
      pairedAtMs: 0,
    );

void main() {
  group('master election', () {
    test('earliest-joined node wins (first paired device is master)', () {
      final masterId = MeshLogic.electMaster(
        nodes: [
          node('b', sinceMs: 200),
          node('a', sinceMs: 100),
          node('c', sinceMs: 300),
        ],
        selfId: 'c',
      );
      expect(masterId, 'a');
    });

    test('offline nodes are skipped', () {
      final masterId = MeshLogic.electMaster(
        nodes: [
          node('a', sinceMs: 100, online: false),
          node('b', sinceMs: 500),
        ],
        selfId: 'b',
      );
      expect(masterId, 'b');
    });

    test('user preference wins over join order', () {
      final masterId = MeshLogic.electMaster(
        nodes: [
          node('a', sinceMs: 100),
          node('b', sinceMs: 500),
        ],
        selfId: 'a',
        preferredId: 'b',
      );
      expect(masterId, 'b');
    });

    test('ties break deterministically on id', () {
      final a = MeshLogic.electMaster(
          nodes: [node('b', sinceMs: 100), node('a', sinceMs: 100)],
          selfId: 'a');
      final b = MeshLogic.electMaster(
          nodes: [node('a', sinceMs: 100), node('b', sinceMs: 100)],
          selfId: 'b');
      expect(a, 'a');
      expect(b, 'a');
    });

    test('excluded (mobile) nodes never host while others are online', () {
      final masterId = MeshLogic.electMaster(
        nodes: [
          node('phone', sinceMs: 100, link: LinkType.tailscaleMobile),
          node('pc', sinceMs: 500),
        ],
        selfId: 'phone',
        excludedIds: {'phone'},
      );
      expect(masterId, 'pc');
    });

    test('all nodes agree without talking to each other', () {
      final view = [
        node('n1', sinceMs: 1000),
        node('n2', sinceMs: 2000),
        node('n3', sinceMs: 3000),
      ];
      expect(
        MeshLogic.electMaster(nodes: view, selfId: 'n1'),
        MeshLogic.electMaster(nodes: view, selfId: 'n2'),
      );
    });
  });

  group('failover', () {
    test('mobile-linked nodes are excluded first, used as last resort', () {
      final nodes = [
        node('lost-master', sinceMs: 100, online: false),
        node('mobile', sinceMs: 200, link: LinkType.tailscaleMobile),
        node('desktop', sinceMs: 300),
      ];
      expect(
        MeshLogic.failoverTarget(nodes: nodes, selfId: 'mobile'),
        'desktop',
      );
      // Nothing but the mobile node left → it still takes over so chats keep
      // working.
      final onlyMobile = [
        node('mobile', sinceMs: 200, link: LinkType.tailscaleMobile),
      ];
      expect(
        MeshLogic.failoverTarget(nodes: onlyMobile, selfId: 'mobile'),
        'mobile',
      );
    });
  });

  group('hosted models', () {
    test('lists loaded GGUFs and system models of every online node', () {
      final models = MeshLogic.hostedModels(
        nodes: [
          node('pc',
              modelLoaded: true,
              modelName: 'qwen.gguf',
              controlEndpoint: '10.0.0.2:50061'),
          node('ipad',
              systemModels: ['Apple Intelligence'],
              controlEndpoint: '10.0.0.3:50061'),
          node('android',
              systemModels: ['Gemini Nano'],
              controlEndpoint: '10.0.0.4:50061'),
        ],
        selfId: 'pc',
      );
      expect(models.map((m) => m.modelName),
          ['qwen.gguf', 'Apple Intelligence', 'Gemini Nano']);
      expect(models.first.isLocal, isTrue);
      expect(models.first.isSystem, isFalse);
      expect(models[1].isSystem, isTrue);
      expect(models[1].nodeName, 'ipad');
    });

    test('skips offline nodes and collapses duplicates', () {
      final models = MeshLogic.hostedModels(
        nodes: [
          node('gone',
              online: false,
              modelLoaded: true,
              modelName: 'x.gguf'),
          node('ipad',
              modelLoaded: true,
              modelName: 'm.gguf',
              controlEndpoint: '10.0.0.3:50061'),
          // Same device seen a second time with another id.
          node('ipad-duplicate',
              modelLoaded: true,
              modelName: 'm.gguf',
              controlEndpoint: '10.0.0.3:50061'),
        ],
        selfId: 'pc',
      );
      expect(models.map((m) => m.modelName), ['m.gguf']);
    });

    test('a node can host a GGUF and a system model at once', () {
      final models = MeshLogic.hostedModels(
        nodes: [
          node('ipad',
              modelLoaded: true,
              modelName: 'm.gguf',
              systemModels: ['Apple Intelligence']),
        ],
        selfId: 'pc',
      );
      expect(models.length, 2);
      expect(models.map((m) => m.isSystem), [false, true]);
    });
  });

  group('rebalance', () {
    test('only online, non-mobile nodes carry the model', () {
      final candidates = MeshLogic.rebalanceCandidates([
        node('a'),
        node('b', online: false),
        node('c', link: LinkType.tailscaleMobile),
      ]);
      expect(candidates.map((n) => n.id), ['a']);
    });
  });

  group('mobile-data policy (Tailscale over WAN)', () {
    test('tailscale without wifi/ethernet is mobile data', () {
      expect(
        MeshLogic.isMobileLink(
            hasWifi: false,
            hasEthernet: false,
            hasTailscale: true,
            hasCellular: false),
        isTrue,
      );
      expect(
        MeshLogic.isMobileLink(
            hasWifi: true,
            hasEthernet: false,
            hasTailscale: true,
            hasCellular: false),
        isFalse,
      );
      expect(
        MeshLogic.isMobileLink(
            hasWifi: false,
            hasEthernet: true,
            hasTailscale: true,
            hasCellular: false),
        isFalse,
      );
      expect(
        MeshLogic.isMobileLink(
            hasWifi: false,
            hasEthernet: false,
            hasTailscale: false,
            hasCellular: true),
        isTrue,
      );
    });

    test('cluster on a wifi link contributes fully', () {
      final policy = MeshLogic.localPolicy(
          mobileLink: false, clusterEnabled: true);
      expect(policy.contributes, isTrue);
    });

    test('cluster over mobile data streams only, as long as possible', () {
      final policy = MeshLogic.localPolicy(
          mobileLink: true, clusterEnabled: true);
      expect(policy.contributes, isFalse);
      expect(policy.reason, contains('mobile data'));
    });
  });

  group('autoconnectDelay', () {
    test('retries fast right after activity', () {
      expect(MeshLogic.autoconnectDelay(idleTicks: 4, hadActivity: true),
          const Duration(seconds: 5));
      expect(MeshLogic.autoconnectDelay(idleTicks: 0, hadActivity: false),
          const Duration(seconds: 5));
    });

    test('backs off while the mesh is quiet, capped at 60s', () {
      expect(MeshLogic.autoconnectDelay(idleTicks: 1, hadActivity: false),
          const Duration(seconds: 5));
      expect(MeshLogic.autoconnectDelay(idleTicks: 2, hadActivity: false),
          const Duration(seconds: 10));
      expect(MeshLogic.autoconnectDelay(idleTicks: 3, hadActivity: false),
          const Duration(seconds: 20));
      expect(MeshLogic.autoconnectDelay(idleTicks: 4, hadActivity: false),
          const Duration(seconds: 40));
      expect(MeshLogic.autoconnectDelay(idleTicks: 5, hadActivity: false),
          const Duration(seconds: 60));
      expect(MeshLogic.autoconnectDelay(idleTicks: 99, hadActivity: false),
          const Duration(seconds: 60));
    });
  });
}
