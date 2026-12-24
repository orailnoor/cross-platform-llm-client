import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/mesh/mesh_logic.dart';

MeshNodeInfo node(
  String id, {
  bool online = true,
  int sinceMs = 0,
  LinkType link = LinkType.wifi,
  bool modelLoaded = false,
  bool isMaster = false,
  bool canMaster = true,
  String? modelName,
  bool imageLoaded = false,
  String? imageName,
  String? imageBackend,
  bool imageGenerating = false,
  List<String> systemModels = const [],
  String? splitSummary,
  String? controlEndpoint,
}) =>
    MeshNodeInfo(
      id: id,
      name: id,
      state: online ? NodeState.online : NodeState.offline,
      linkType: link,
      modelLoaded: modelLoaded,
      modelName: modelName,
      splitSummary: splitSummary,
      imageModelLoaded: imageLoaded,
      imageModelName: imageName,
      imageBackend: imageBackend,
      imageGenerating: imageGenerating,
      canMaster: canMaster,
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

    test('nodes that cannot master (iPad) are skipped', () {
      final masterId = MeshLogic.electMaster(
        nodes: [
          node('ipad', sinceMs: 100, canMaster: false),
          node('android', sinceMs: 500),
        ],
        selfId: 'ipad',
      );
      expect(masterId, 'android');
    });

    test('an incapable node never wins, even as the only early joiner', () {
      final masterId = MeshLogic.electMaster(
        nodes: [
          node('ipad', sinceMs: 100, canMaster: false),
          node('linux', sinceMs: 900),
          node('phone', sinceMs: 950),
        ],
        selfId: 'ipad',
      );
      expect(masterId, 'linux');
    });

    test('a preferred master that cannot host falls back to a capable one',
        () {
      final masterId = MeshLogic.electMaster(
        nodes: [
          node('ipad', sinceMs: 100, canMaster: false),
          node('android', sinceMs: 500),
        ],
        selfId: 'android',
        preferredId: 'ipad',
      );
      expect(masterId, 'android');
    });

    test('no candidate at all when every node is incapable', () {
      final masterId = MeshLogic.electMaster(
        nodes: [
          node('ipad-1', sinceMs: 100, canMaster: false),
          node('ipad-2', sinceMs: 200, canMaster: false),
        ],
        selfId: 'ipad-1',
      );
      expect(masterId, isNull);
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

    test('a node that cannot master is never the failover target', () {
      final nodes = [
        node('lost-master', sinceMs: 100, online: false),
        node('ipad', sinceMs: 200, canMaster: false),
      ];
      expect(MeshLogic.failoverTarget(nodes: nodes, selfId: 'ipad'), isNull);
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

    test('chatHostedModels drops image models', () {
      final models = MeshLogic.hostedModels(
        nodes: [
          node('pc',
              modelLoaded: true,
              modelName: 'qwen.gguf',
              imageLoaded: true,
              imageName: 'sd.safetensors'),
        ],
        selfId: 'phone',
      );
      expect(models.map((m) => m.modelName), ['qwen.gguf', 'sd.safetensors']);
      expect(
        MeshLogic.chatHostedModels(models).map((m) => m.modelName),
        ['qwen.gguf'],
      );
    });
  });

  group('model state normalization', () {
    test('normalizeModelName trims and maps empty to null', () {
      expect(MeshLogic.normalizeModelName('  qwen.gguf '), 'qwen.gguf');
      expect(MeshLogic.normalizeModelName(''), isNull);
      expect(MeshLogic.normalizeModelName('   '), isNull);
      expect(MeshLogic.normalizeModelName(null), isNull);
      expect(MeshLogic.normalizeModelName(42), isNull);
    });

    test('systemModelsFrom only lists available models', () {
      expect(
        MeshLogic.systemModelsFrom({
          'available': true,
          'models': ['Gemini Nano', ' ', 'Gemini Nano'],
        }),
        ['Gemini Nano'],
      );
      expect(
        MeshLogic.systemModelsFrom(
            {'available': false, 'models': ['Gemini Nano']}),
        isEmpty,
      );
      expect(MeshLogic.systemModelsFrom(null), isEmpty);
      expect(MeshLogic.systemModelsFrom({'models': ['Gemini Nano']}), isEmpty);
      expect(MeshLogic.systemModelsFrom({'available': true}), isEmpty);
    });

    test('mergeSplitSummary keeps known state for older peers', () {
      const known = 'Pixel 8 72% · PC 28%';
      // Older peers don't advertise the field at all: keep what we know.
      expect(
        MeshLogic.mergeSplitSummary(
            hasField: false, value: null, known: known),
        known,
      );
      // A peer that sends the field is authoritative, including "no split".
      expect(
        MeshLogic.mergeSplitSummary(
            hasField: true, value: null, known: known),
        isNull,
      );
      expect(
        MeshLogic.mergeSplitSummary(hasField: true, value: '', known: known),
        isNull,
      );
      expect(
        MeshLogic.mergeSplitSummary(
            hasField: true, value: ' A 60% · B 40% ', known: known),
        'A 60% · B 40%',
      );
      expect(
        MeshLogic.mergeSplitSummary(hasField: true, value: 7, known: known),
        isNull,
      );
    });

    test('splitSummary survives copyWith and unrelated updates', () {
      const summary = 'Pixel 8 72% · PC 28%';
      final n = node('pc', modelLoaded: true, splitSummary: summary);
      expect(n.splitSummary, summary);
      final offline = n.copyWith(state: NodeState.offline);
      expect(offline.splitSummary, summary);
      expect(offline.state, NodeState.offline);
      expect(node('worker').splitSummary, isNull);
    });
  });

  group('modelHosts', () {
    test('lists every host of a GGUF, including offline ones', () {
      final nodes = [
        node('pc', modelLoaded: true, modelName: 'q.gguf'),
        node('phone', modelLoaded: true, modelName: 'q.gguf', online: false),
        node('other', modelLoaded: true, modelName: 'x.gguf'),
      ];
      final hosts = MeshLogic.modelHosts(nodes: nodes, modelName: 'q.gguf');
      expect(hosts.map((n) => n.id), ['pc', 'phone']);
    });

    test('system models match by name and kind', () {
      final nodes = [
        node('ipad', systemModels: ['Apple Intelligence']),
      ];
      expect(
        MeshLogic.modelHosts(
                nodes: nodes,
                modelName: 'Apple Intelligence',
                isSystem: true)
            .single
            .id,
        'ipad',
      );
      expect(
        MeshLogic.modelHosts(nodes: nodes, modelName: 'Apple Intelligence'),
        isEmpty,
      );
    });

    test('collapses the same device seen twice, preferring the online view',
        () {
      final nodes = [
        node('ipad-worker',
            modelLoaded: true,
            modelName: 'm.gguf',
            online: false,
            controlEndpoint: '10.0.0.3:1'),
        node('ipad-announced',
            modelLoaded: true,
            modelName: 'm.gguf',
            controlEndpoint: '10.0.0.3:1'),
      ];
      final hosts = MeshLogic.modelHosts(nodes: nodes, modelName: 'm.gguf');
      expect(hosts.single.id, 'ipad-announced');
    });
  });

  group('chatTargets', () {
    test('prefers the picked node, then other hosts of the same model', () {
      final nodes = [
        node('a',
            modelLoaded: true,
            modelName: 'm.gguf',
            controlEndpoint: '10.0.0.1:1'),
        node('b',
            modelLoaded: true,
            modelName: 'm.gguf',
            controlEndpoint: '10.0.0.2:1'),
        node('c',
            modelLoaded: true,
            modelName: 'other.gguf',
            controlEndpoint: '10.0.0.3:1'),
      ];
      final targets = MeshLogic.chatTargets(
          nodes: nodes,
          selfId: 'me',
          preferredNodeId: 'b',
          modelName: 'm.gguf');
      expect(targets.map((t) => t.nodeId), ['b', 'a']);
    });

    test('skips self, offline nodes and already tried endpoints', () {
      final nodes = [
        node('me',
            modelLoaded: true,
            modelName: 'm.gguf',
            controlEndpoint: '10.0.0.9:1'),
        node('gone',
            modelLoaded: true,
            modelName: 'm.gguf',
            online: false,
            controlEndpoint: '10.0.0.2:1'),
        node('live',
            modelLoaded: true,
            modelName: 'm.gguf',
            controlEndpoint: '10.0.0.3:1'),
      ];
      final targets = MeshLogic.chatTargets(
        nodes: nodes,
        selfId: 'me',
        modelName: 'm.gguf',
        excludeEndpoints: {'10.0.0.3:1'},
      );
      expect(targets, isEmpty);
    });

    test('system mode matches the offered system models', () {
      final nodes = [
        node('ipad',
            systemModels: ['Apple Intelligence'],
            controlEndpoint: '10.0.0.4:1'),
        node('pc',
            modelLoaded: true,
            modelName: 'm.gguf',
            controlEndpoint: '10.0.0.5:1'),
      ];
      final targets = MeshLogic.chatTargets(
        nodes: nodes,
        selfId: 'me',
        modelName: 'Apple Intelligence',
        systemMode: true,
      );
      expect(targets.single.nodeId, 'ipad');
      expect(targets.single.systemMode, isTrue);
      expect(targets.single.modelName, 'Apple Intelligence');
    });

    test('a system-only host never looks like a GGUF host', () {
      final nodes = [
        node('phone',
            systemModels: ['Gemini Nano'], controlEndpoint: '10.0.0.2:1'),
      ];
      expect(MeshLogic.chatTargets(nodes: nodes, selfId: 'me'), isEmpty);
      final system = MeshLogic.chatTargets(
          nodes: nodes, selfId: 'me', systemMode: true);
      expect(system.single.nodeId, 'phone');
      expect(system.single.systemMode, isTrue);
      expect(system.single.modelName, 'Gemini Nano',
          reason: 'a null model name resolves to the offered system model');
    });

    test('a stale alias cannot shadow a matching model on the same endpoint', () {
      final targets = MeshLogic.chatTargets(
        nodes: [
          node('stale', modelLoaded: true, modelName: 'other.gguf',
            controlEndpoint: '10.0.0.1:1'),
          node('live', modelLoaded: true, modelName: 'm.gguf',
            controlEndpoint: '10.0.0.1:1'),
        ],
        selfId: 'me',
        preferredNodeId: 'stale',
        modelName: 'm.gguf',
      );
      expect(targets.single.nodeId, 'live');
    });

    test('automatic routing allows system fallback on the same endpoint', () {
      final targets = MeshLogic.automaticChatTargets(
        nodes: [
          node('phone', modelLoaded: true, modelName: 'm.gguf',
            systemModels: ['Gemini Nano'], controlEndpoint: '10.0.0.1:1'),
        ],
        selfId: 'me',
        preferredNodeId: 'phone',
        preferredModelName: 'm.gguf',
        preferredSystemNodeId: 'phone',
      );
      expect(targets.map((t) => t.systemMode), [false, true]);
      expect(targets.map((t) => t.attemptKey).toSet(), hasLength(2));
    });

    test('a null model name accepts any loaded model', () {
      final nodes = [
        node('a', controlEndpoint: '10.0.0.1:1'),
        node('b',
            modelLoaded: true,
            modelName: 'x.gguf',
            controlEndpoint: '10.0.0.2:1'),
      ];
      final targets = MeshLogic.chatTargets(nodes: nodes, selfId: 'me');
      expect(targets.map((t) => t.nodeId), ['b']);
      expect(targets.single.modelName, 'x.gguf');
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

  group('rejoinTargets', () {
    test('keeps priority order, drops empty and own endpoints', () {
      final targets = MeshLogic.rejoinTargets(
        endpoints: [
          '10.0.0.5:50061',
          '',
          '10.0.0.5:50061',
          '10.0.0.7:50061',
          '10.0.0.9:50061',
        ],
        selfEndpoint: '10.0.0.9:50061',
      );
      expect(targets, ['10.0.0.5:50061', '10.0.0.7:50061']);
    });

    test('caps a round so a big mesh stays fast', () {
      final targets = MeshLogic.rejoinTargets(
        endpoints: [for (var i = 1; i <= 20; i++) '10.0.0.$i:50061'],
        selfEndpoint: null,
        max: 8,
      );
      expect(targets.length, 8);
      expect(targets.first, '10.0.0.1:50061');
    });

    test('trims whitespace and ignores blank entries', () {
      expect(
        MeshLogic.rejoinTargets(
          endpoints: ['  10.0.0.2:50061 ', '   '],
          selfEndpoint: null,
        ),
        ['10.0.0.2:50061'],
      );
    });
  });

  group('resolveMaster', () {
    test('follows the first announced master when none is known', () {
      expect(
        MeshLogic.resolveMaster(
          selfId: 'me',
          selfSinceMs: 100,
          currentMasterId: null,
          claimedMasterId: 'peer',
          claimedSinceMs: 50,
        ),
        'peer',
      );
    });

    test('a user-chosen master always wins', () {
      expect(
        MeshLogic.resolveMaster(
          selfId: 'me',
          selfSinceMs: 100,
          currentMasterId: 'a',
          claimedMasterId: 'b',
          preferredId: 'b',
          claimedSinceMs: 200,
        ),
        'b',
      );
      expect(
        MeshLogic.resolveMaster(
          selfId: 'me',
          selfSinceMs: 100,
          currentMasterId: 'a',
          claimedMasterId: 'b',
          preferredId: 'a',
          claimedSinceMs: 200,
        ),
        'a',
      );
    });

    test('two masters agree on the earliest-joined one, not on each other', () {
      // a joined first: both sides must pick a, never adopt each other.
      final fromA = MeshLogic.resolveMaster(
        selfId: 'a',
        selfSinceMs: 100,
        currentMasterId: 'a',
        claimedMasterId: 'b',
        claimedSinceMs: 200,
      );
      final fromB = MeshLogic.resolveMaster(
        selfId: 'b',
        selfSinceMs: 200,
        currentMasterId: 'b',
        claimedMasterId: 'a',
        claimedSinceMs: 100,
      );
      expect(fromA, 'a');
      expect(fromB, 'a');
    });

    test('equal join times break on the node id', () {
      final fromA = MeshLogic.resolveMaster(
        selfId: 'a',
        selfSinceMs: 100,
        currentMasterId: 'a',
        claimedMasterId: 'b',
        claimedSinceMs: 100,
      );
      final fromB = MeshLogic.resolveMaster(
        selfId: 'b',
        selfSinceMs: 100,
        currentMasterId: 'b',
        claimedMasterId: 'a',
        claimedSinceMs: 100,
      );
      expect(fromA, 'a');
      expect(fromB, 'a');
    });

    test('without a join time both devices keep their own claim', () {
      // Discovery carries no join time: neither master may adopt the other,
      // the TCP announce that follows resolves it with the real times.
      final fromA = MeshLogic.resolveMaster(
        selfId: 'a',
        selfSinceMs: 100,
        currentMasterId: 'a',
        claimedMasterId: 'b',
      );
      final fromB = MeshLogic.resolveMaster(
        selfId: 'b',
        selfSinceMs: 200,
        currentMasterId: 'b',
        claimedMasterId: 'a',
      );
      expect(fromA, 'a');
      expect(fromB, 'b');
    });

    test('a peer claiming us as master never makes us drop our claim', () {
      expect(
        MeshLogic.resolveMaster(
          selfId: 'me',
          selfSinceMs: 100,
          currentMasterId: 'me',
          claimedMasterId: 'me',
        ),
        'me',
      );
      expect(
        MeshLogic.resolveMaster(
          selfId: 'me',
          selfSinceMs: 100,
          currentMasterId: 'other',
          claimedMasterId: 'me',
        ),
        'other',
      );
    });

    test('a follower follows where its master points (no mutual follow)', () {
      // a follows b and b follows a: b saying "a is master" must make a
      // master again, otherwise both keep following each other forever.
      expect(
        MeshLogic.resolveMaster(
          selfId: 'a',
          selfSinceMs: 100,
          currentMasterId: 'b',
          claimedMasterId: 'a',
          claimedById: 'b',
        ),
        'a',
      );
    });

    test('a known join time beats an unknown one', () {
      expect(
        MeshLogic.resolveMaster(
          selfId: 'me',
          selfSinceMs: 100,
          currentMasterId: 'gone',
          currentSinceMs: 10,
          claimedMasterId: 'live',
          claimedSinceMs: 500,
        ),
        'gone',
        reason: 'both times known: the earlier one wins',
      );
      expect(
        MeshLogic.resolveMaster(
          selfId: 'me',
          selfSinceMs: 100,
          currentMasterId: 'gone',
          claimedMasterId: 'live',
          claimedSinceMs: 500,
        ),
        'live',
        reason: 'unknown join time loses to a known one',
      );
    });
  });

  group('image models', () {
    test('image hosts are listed apart from text models with the same name',
        () {
      final models = MeshLogic.hostedModels(
        nodes: [
          node('phone',
              modelLoaded: true,
              modelName: 'model.safetensors',
              imageLoaded: true,
              imageName: 'model.safetensors'),
        ],
        selfId: 'pc',
      );
      expect(models.length, 2);
      expect(models.map((m) => m.isImage), [false, true]);
      expect(models[0].key, isNot(models[1].key));
    });

    test('an image-only node never offers a chat target', () {
      final nodes = [
        node('phone',
            imageLoaded: true,
            imageName: 'sd.safetensors',
            imageBackend: 'vulkan',
            controlEndpoint: '10.0.0.2:1'),
      ];
      expect(MeshLogic.chatTargets(nodes: nodes, selfId: 'me'), isEmpty);
      expect(
        MeshLogic.imageTargets(nodes: nodes, selfId: 'me').single.modelName,
        'sd.safetensors',
      );
    });

    test('imageTargets matches the model, prefers the picked node and skips self',
        () {
      final nodes = [
        node('me',
            imageLoaded: true,
            imageName: 'sd.safetensors',
            controlEndpoint: '10.0.0.9:1'),
        node('a',
            imageLoaded: true,
            imageName: 'sd.safetensors',
            controlEndpoint: '10.0.0.1:1'),
        node('b',
            imageLoaded: true,
            imageName: 'sd.safetensors',
            controlEndpoint: '10.0.0.2:1'),
        node('c',
            imageLoaded: true,
            imageName: 'other.safetensors',
            controlEndpoint: '10.0.0.3:1'),
        node('offline',
            online: false,
            imageLoaded: true,
            imageName: 'sd.safetensors',
            controlEndpoint: '10.0.0.4:1'),
      ];
      final targets = MeshLogic.imageTargets(
          nodes: nodes,
          selfId: 'me',
          preferredNodeId: 'b',
          modelName: 'sd.safetensors');
      expect(targets.map((t) => t.nodeId), ['b', 'a']);
    });

    test('imageTargets drops already tried endpoints', () {
      final nodes = [
        node('a',
            imageLoaded: true,
            imageName: 'sd.safetensors',
            controlEndpoint: '10.0.0.1:1'),
      ];
      expect(
        MeshLogic.imageTargets(
          nodes: nodes,
          selfId: 'me',
          excludeEndpoints: {'10.0.0.1:1'},
        ),
        isEmpty,
      );
    });

    test('imageHostCandidates lists online devices that can host SD', () {
      final nodes = [
        node('desktop', controlEndpoint: '10.0.0.1:1'),
        node('phone', imageBackend: 'vulkan', controlEndpoint: '10.0.0.2:1'),
        node('offline', online: false, imageBackend: 'cpu'),
        node('me', imageBackend: 'cpu'),
      ];
      final candidates =
          MeshLogic.imageHostCandidates(nodes: nodes, selfId: 'me');
      expect(candidates.map((n) => n.id), ['phone']);
    });

    test('modelHosts finds image hosts by kind', () {
      final nodes = [
        node('phone', imageLoaded: true, imageName: 'sd.safetensors'),
        node('pc', modelLoaded: true, modelName: 'sd.safetensors'),
      ];
      expect(
        MeshLogic.modelHosts(
                nodes: nodes, modelName: 'sd.safetensors', isImage: true)
            .single
            .id,
        'phone',
      );
      expect(
        MeshLogic.modelHosts(nodes: nodes, modelName: 'sd.safetensors')
            .single
            .id,
        'pc',
      );
    });

    test('helper files are never treated as models', () {
      expect(MeshLogic.isAuxiliaryImageFile('taesd.safetensors'), isTrue);
      expect(MeshLogic.isAuxiliaryImageFile('taesd-encoder.safetensors'), isTrue);
      expect(
          MeshLogic.isAuxiliaryImageFile('diffusion_pytorch_model.safetensors'),
          isTrue);
      expect(MeshLogic.isAuxiliaryImageFile('sd.vae.safetensors'), isTrue);
      expect(MeshLogic.isAuxiliaryImageFile('vae-ft-mse.safetensors'), isTrue);
      expect(MeshLogic.isAuxiliaryImageFile('dreamshaper_8.safetensors'),
          isFalse);
      expect(MeshLogic.isAuxiliaryImageFile('qwen.gguf'), isFalse);
    });

    test('remote load requests accept plain image model names only', () {
      expect(MeshLogic.imageModelRequestError('dreamshaper_8.safetensors'),
          isNull);
      expect(MeshLogic.imageModelRequestError('SDXL.coreml'), isNull);
      expect(MeshLogic.imageModelRequestError('Model.mlpackage'), isNull);
      expect(MeshLogic.imageModelRequestError('Model.mlmodelc'), isNull);
      expect(MeshLogic.imageModelRequestError(''), contains('required'));
      expect(MeshLogic.imageModelRequestError('taesd.safetensors'),
          contains('helper'));
      expect(MeshLogic.imageModelRequestError('qwen.gguf'),
          contains('not an image model'));
      // GGUF image models are recognized through the catalogue entry.
      expect(MeshLogic.imageModelRequestError('ideogram4-Q4_0.gguf'), isNotNull);
      expect(
          MeshLogic.imageModelRequestError('ideogram4-Q4_0.gguf',
              knownImageModel: true),
          isNull);
      expect(MeshLogic.imageModelRequestError('../../etc/passwd'),
          contains('plain file name'));
      expect(MeshLogic.imageModelRequestError('sub/model.safetensors'),
          contains('plain file name'));
      expect(MeshLogic.isImageModelFile('sd.safetensors'), isTrue);
      expect(MeshLogic.isImageModelFile('sd.gguf'), isFalse);
    });

    test('copyWith carries image state and canHostImages follows the backend',
        () {
      final base = node('phone');
      final copy = base.copyWith(
        imageModelLoaded: true,
        imageModelName: 'sd.safetensors',
        imageModelPath: '/models/sd.safetensors',
        imageTaesdAvailable: true,
        imageGenerating: true,
        imageBackend: 'opencl',
      );
      expect(copy.imageModelLoaded, isTrue);
      expect(copy.imageModelName, 'sd.safetensors');
      expect(copy.imageModelPath, '/models/sd.safetensors');
      expect(copy.imageTaesdAvailable, isTrue);
      expect(copy.imageGenerating, isTrue);
      expect(copy.canHostImages, isTrue);
      expect(base.canHostImages, isFalse);
    });
  });

  group('remote settings', () {
    MeshSettingsResult validate(
      Map<String, dynamic> patch, {
      List<int> tokens = const [512, 1024, 2048],
      List<int> context = const [512, 1024, 2048],
    }) =>
        MeshLogic.validateSettingsPatch(
          patch,
          maxTokensSteps: tokens,
          contextSizeSteps: context,
        );

    test('accepts and normalizes a full whitelisted patch', () {
      final result = validate({
        'temperature': 0.7,
        'maxTokens': 1024,
        'contextSize': 2048,
        'globalSystemPrompt': '  Be brief.  ',
        'stopSequences': ['User:', ' User:', '', '###'],
        'litertPerformanceMode': 'gpu_fast',
        'imageSteps': 12,
        'imageGenSize': 512,
        'imageGenForceCpu': false,
        'inferenceMode': 'mesh',
        'mesh.autoconnect': true,
        'mesh.preferredMaster': ' node-a ',
      });
      expect(result.ok, isTrue);
      expect(result.errors, isEmpty);
      expect(result.values['temperature'], 0.7);
      expect(result.values['globalSystemPrompt'], 'Be brief.');
      expect(result.values['stopSequences'], ['User:', '###']);
      expect(result.values['mesh.preferredMaster'], 'node-a');
      expect(result.values['imageGenSize'], 512);
    });

    test('rejects unknown keys: secrets and paths are not reachable', () {
      final result = validate({
        'openaiKey': 'sk-123',
        'modelPath': '/models/x.gguf',
        'temperature': 0.5,
      });
      expect(result.ok, isFalse);
      expect(result.errors.keys, containsAll(['openaiKey', 'modelPath']));
      expect(result.values.containsKey('openaiKey'), isFalse);
      expect(result.values['temperature'], 0.5);
    });

    test('rejects wrong types', () {
      final result = validate({
        'temperature': 'hot',
        'maxTokens': 1024.5,
        'imageGenForceCpu': 'yes',
        'stopSequences': 'User:',
        'inferenceMode': true,
      });
      expect(
          result.errors.keys,
          containsAll([
            'temperature',
            'maxTokens',
            'imageGenForceCpu',
            'stopSequences',
            'inferenceMode',
          ]));
      expect(result.values, isEmpty);
    });

    test('rejects out-of-range numbers', () {
      expect(validate({'temperature': -0.1}).errors, contains('temperature'));
      expect(validate({'temperature': 2.1}).errors, contains('temperature'));
      expect(validate({'imageSteps': 0}).errors, contains('imageSteps'));
      expect(validate({'imageSteps': 51}).errors, contains('imageSteps'));
    });

    test('token and context values must be on the peer ladder', () {
      expect(validate({'maxTokens': 1024}).ok, isTrue);
      expect(validate({'maxTokens': 1000}).errors, contains('maxTokens'));
      expect(validate({'contextSize': 1500}).errors, contains('contextSize'));
    });

    test('choices are restricted to the known values', () {
      expect(validate({'inferenceMode': 'cloud'}).ok, isTrue);
      expect(validate({'inferenceMode': 't3code'}).errors,
          contains('inferenceMode'));
      expect(validate({'litertPerformanceMode': 'turbo'}).errors,
          contains('litertPerformanceMode'));
      expect(validate({'imageGenSize': 768}).errors, contains('imageGenSize'));
    });

    test('caps text and list sizes, drops blanks and duplicates', () {
      final longPrompt = 'x' * (MeshLogic.maxSystemPromptLength + 1);
      expect(validate({'globalSystemPrompt': longPrompt}).errors,
          contains('globalSystemPrompt'));
      final tooMany = [
        for (var i = 0; i <= MeshLogic.maxStopSequences; i++) 'stop$i'
      ];
      expect(validate({'stopSequences': tooMany}).errors,
          contains('stopSequences'));
      final tooLong = 'y' * (MeshLogic.maxStopSequenceLength + 1);
      expect(validate({'stopSequences': [tooLong]}).errors,
          contains('stopSequences'));
      final result = validate({
        'stopSequences': [' a ', 'a', '', 'b']
      });
      expect(result.values['stopSequences'], ['a', 'b']);
    });

    test('a non-map or empty patch is reported, never applied', () {
      expect(MeshLogic.validateSettingsPatch('nope').ok, isFalse);
      expect(MeshLogic.validateSettingsPatch(null).errors,
          contains('settings'));
      expect(validate({}).errors, contains('settings'));
    });

    test('the whitelist never includes secrets or paths', () {
      for (final key in MeshLogic.remoteSettings.keys) {
        final lower = key.toLowerCase();
        expect(
            lower.contains('key') ||
                lower.contains('path') ||
                lower.contains('url'),
            isFalse,
            reason: key);
      }
    });

    test('structural changes are refused while the model is busy', () {
      Map<String, String> blocked({
        bool loading = false,
        bool generating = false,
        bool loaded = false,
        bool image = false,
        Iterable<String> keys = const [
          'temperature',
          'maxTokens',
          'contextSize',
          'inferenceMode',
          'imageSteps',
          'globalSystemPrompt',
          'mesh.autoconnect',
        ],
      }) =>
          MeshLogic.blockedSettings(
            keys: keys,
            modelLoading: loading,
            modelGenerating: generating,
            modelLoaded: loaded,
            imageGenerating: image,
          );

      // Idle: everything goes through.
      expect(blocked(), isEmpty);
      // A loaded (but idle) model only pins the context window.
      expect(blocked(loaded: true).keys, ['contextSize']);
      // Generating also pins max tokens and the routing mode.
      final generating = blocked(generating: true);
      expect(generating.keys,
          containsAll(['maxTokens', 'contextSize', 'inferenceMode']));
      expect(generating.keys, isNot(contains('temperature')));
      expect(generating.keys, isNot(contains('globalSystemPrompt')));
      expect(generating.keys, isNot(contains('mesh.autoconnect')));
      // Loading is reported as such.
      expect(blocked(loading: true)['maxTokens'], contains('loading'));
      // Image generation only blocks image settings.
      final image = blocked(image: true);
      expect(image.keys, ['imageSteps']);
    });
  });
}
