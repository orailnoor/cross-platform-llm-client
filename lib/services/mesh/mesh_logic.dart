// Pure mesh decision logic — no Flutter, no GetX, no I/O. Everything here is
// driven by plain values so it can be unit-tested with fakes and reused by the
// MeshClusterService and the headless test driver.
library;

/// How a device is attached to the network.
enum LinkType { unknown, ethernet, wifi, tailscale, tailscaleMobile, cellular }

/// Health of a node as seen from this device.
enum NodeState { unknown, online, offline }

/// Why a node is or isn't allowed to contribute compute to the cluster.
enum Contribution {
  /// Lends memory/GPU like any other node.
  full,

  /// Connected over a slow/expensive link (e.g. Tailscale over mobile data):
  /// consumes model streams but lends nothing, as long as the model still
  /// fits on the remaining devices.
  none,
}

/// Everything the mesh knows about one device, including this one.
class MeshNodeInfo {
  final String id;

  /// Live-updated by probing and announcements; mutable so the heartbeat can
  /// refresh in place.
  String name;
  String? rpcEndpoint; // host:port of the llama.cpp RPC worker
  String? controlEndpoint; // host:port of the mesh control plane
  final bool isMaster;

  /// Live-updated by probing; mutable so the heartbeat can refresh in place.
  bool modelLoaded;
  String? modelName;

  /// System AI models this node offers (e.g. "Gemini Nano" on Android,
  /// "Apple Intelligence" on Apple devices). Advertised over /mesh/info.
  List<String> systemModels;

  /// Where this node's selected model file lives (used after a master
  /// failover so another node can reload the model).
  String? modelPath;

  /// How the loaded model is spread across devices right now, as reported
  /// by the node that runs the split ("Pixel 8 72% · PC 28%"). Null when the
  /// model isn't split, and kept from the last answer when an older peer
  /// doesn't advertise the field at all.
  String? splitSummary;

  /// Image generation (Stable Diffusion) state, independent of the text
  /// model above: one device can host both, and an image-only host must
  /// never be mistaken for a chat host.
  bool imageModelLoaded;
  String? imageModelName;
  String? imageModelPath;
  bool imageTaesdAvailable;
  bool imageGenerating;

  /// Backend that can run image generation on this node (e.g. "vulkan"),
  /// or null when the platform cannot host image models at all.
  String? imageBackend;

  /// Whether this node's platform can host a model split (the master role).
  /// iPads/iPhones can only be workers. Older peers don't advertise it, so it
  /// defaults to true and the election keeps its old behaviour for them.
  bool canMaster;

  NodeState state;
  LinkType linkType;
  int? latencyMs;
  final int? freeRamMb;
  final int sinceMs; // when this node first joined a mesh (deterministic election tie-break)
  final int pairedAtMs; // when this node was paired with the observer

  MeshNodeInfo({
    required this.id,
    required this.name,
    this.rpcEndpoint,
    this.controlEndpoint,
    this.isMaster = false,
    this.modelLoaded = false,
    this.modelName,
    this.modelPath,
    this.splitSummary,
    this.imageModelLoaded = false,
    this.imageModelName,
    this.imageModelPath,
    this.imageTaesdAvailable = false,
    this.imageGenerating = false,
    this.imageBackend,
    this.canMaster = true,
    this.systemModels = const [],
    this.state = NodeState.unknown,
    this.linkType = LinkType.unknown,
    this.latencyMs,
    this.freeRamMb,
    required this.sinceMs,
    required this.pairedAtMs,
  });

  bool get online => state == NodeState.online;

  /// Whether this node's platform can run Stable Diffusion at all.
  bool get canHostImages => imageBackend != null;

  MeshNodeInfo copyWith({
    String? rpcEndpoint,
    String? controlEndpoint,
    bool? isMaster,
    bool? modelLoaded,
    String? modelName,
    String? splitSummary,
    bool? imageModelLoaded,
    String? imageModelName,
    String? imageModelPath,
    bool? imageTaesdAvailable,
    bool? imageGenerating,
    String? imageBackend,
    bool? canMaster,
    List<String>? systemModels,
    NodeState? state,
    LinkType? linkType,
    int? latencyMs,
    int? freeRamMb,
  }) =>
      MeshNodeInfo(
        id: id,
        name: name,
        rpcEndpoint: rpcEndpoint ?? this.rpcEndpoint,
        controlEndpoint: controlEndpoint ?? this.controlEndpoint,
        isMaster: isMaster ?? this.isMaster,
        modelLoaded: modelLoaded ?? this.modelLoaded,
        modelName: modelName ?? this.modelName,
        modelPath: modelPath ?? this.modelPath,
        splitSummary: splitSummary ?? this.splitSummary,
        imageModelLoaded: imageModelLoaded ?? this.imageModelLoaded,
        imageModelName: imageModelName ?? this.imageModelName,
        imageModelPath: imageModelPath ?? this.imageModelPath,
        imageTaesdAvailable:
            imageTaesdAvailable ?? this.imageTaesdAvailable,
        imageGenerating: imageGenerating ?? this.imageGenerating,
        imageBackend: imageBackend ?? this.imageBackend,
        canMaster: canMaster ?? this.canMaster,
        systemModels: systemModels ?? this.systemModels,
        state: state ?? this.state,
        linkType: linkType ?? this.linkType,
        latencyMs: latencyMs ?? this.latencyMs,
        freeRamMb: freeRamMb ?? this.freeRamMb,
        sinceMs: sinceMs,
        pairedAtMs: pairedAtMs,
      );
}

/// One device a chat request can be sent to, with the model it should answer
/// with. Resolved from the live node view so a retry can pick another host.
class MeshChatTarget {
  final String nodeId;
  final String endpoint;
  final String? modelName;
  final bool systemMode;

  const MeshChatTarget({
    required this.nodeId,
    required this.endpoint,
    this.modelName,
    this.systemMode = false,
  });

  /// A peer can offer both a GGUF and its own system model. A failed
  /// attempt in one mode must not consume the other mode's attempt.
  String get attemptKey => '${systemMode ? 'system' : 'gguf'}|$endpoint';

  @override
  String toString() =>
      '$nodeId@$endpoint (${systemMode ? 'system' : 'gguf'}:${modelName ?? 'any'})';
}

/// One model currently served by a mesh node: a loaded GGUF, a platform
/// system model (Gemini Nano, Apple Intelligence) the node offers, or a
/// loaded Stable Diffusion image model.
class MeshHostedModel {
  final String nodeId;
  final String nodeName;
  final String modelName;
  final bool isSystem;
  final bool isImage;
  final bool isLocal;
  final String? controlEndpoint;

  const MeshHostedModel({
    required this.nodeId,
    required this.nodeName,
    required this.modelName,
    this.isSystem = false,
    this.isImage = false,
    this.isLocal = false,
    this.controlEndpoint,
  });

  /// Stable identity for selection in the UI: one entry per model, however
  /// many devices host it. The kind is part of the key so a text model and
  /// an image model that happen to share a filename stay separate entries.
  String get key =>
      '${isSystem ? 'system' : isImage ? 'image' : 'gguf'}|$modelName';

  @override
  bool operator ==(Object other) => other is MeshHostedModel && other.key == key;

  @override
  int get hashCode => key.hashCode;
}

/// What the local device contributes, decided from its own link.
class LocalPolicy {
  final Contribution contribution;
  final String reason;

  const LocalPolicy({required this.contribution, required this.reason});

  bool get contributes => contribution == Contribution.full;
}

/// The kind of value a remotely controllable setting accepts.
enum MeshSettingType { number, integer, boolean, text, textList, choice }

/// One entry of the remote-settings whitelist: what a paired mesh device may
/// read and change on this device. Anything not listed is rejected, so API
/// keys, model paths and other secrets can never be read or written remotely.
class MeshSettingSpec {
  final MeshSettingType type;
  final double? min;
  final double? max;
  final List<String> choices;
  final List<int> allowedInts;
  final int maxLength;
  final int maxItems;

  const MeshSettingSpec._({
    required this.type,
    this.min,
    this.max,
    this.choices = const [],
    this.allowedInts = const [],
    this.maxLength = 0,
    this.maxItems = 0,
  });

  const MeshSettingSpec.number({double? min, double? max})
      : this._(type: MeshSettingType.number, min: min, max: max);

  const MeshSettingSpec.integer({double? min, double? max})
      : this._(type: MeshSettingType.integer, min: min, max: max);

  const MeshSettingSpec.intChoice(List<int> values)
      : this._(type: MeshSettingType.integer, allowedInts: values);

  const MeshSettingSpec.boolean() : this._(type: MeshSettingType.boolean);

  const MeshSettingSpec.text({int maxLength = 4096})
      : this._(type: MeshSettingType.text, maxLength: maxLength);

  const MeshSettingSpec.textList({int maxItems = 8, int maxLength = 64})
      : this._(
            type: MeshSettingType.textList,
            maxItems: maxItems,
            maxLength: maxLength);

  const MeshSettingSpec.choice(List<String> values)
      : this._(type: MeshSettingType.choice, choices: values);
}

/// Result of validating one settings patch: the normalized values to apply
/// plus one human-readable error per rejected key.
class MeshSettingsResult {
  final Map<String, dynamic> values;
  final Map<String, String> errors;

  const MeshSettingsResult({required this.values, required this.errors});

  bool get ok => errors.isEmpty;
  bool get isEmpty => values.isEmpty;
}

class MeshLogic {
  /// Delay before the next autoconnect round.
  ///
  /// Right after activity (a peer was discovered, joined or left) the loop
  /// retries quickly so a returning device is re-attached in seconds. While
  /// nothing happens it backs off (5s -> 10s -> 20s -> 40s -> max 60s) so
  /// phones don't scan and broadcast forever on battery.
  static Duration autoconnectDelay({
    required int idleTicks,
    required bool hadActivity,
  }) {
    if (hadActivity || idleTicks <= 0) return const Duration(seconds: 5);
    final seconds = 5 * (1 << (idleTicks - 1).clamp(0, 4));
    return Duration(seconds: seconds.clamp(5, 60));
  }

  /// Endpoints worth a unicast rejoin hello, in priority order.
  ///
  /// The mesh remembers control endpoints (master first, then peers) across
  /// restarts. Broadcasts are often filtered, so these direct hellos are what
  /// re-attaches a device. Empty and own endpoints are dropped, duplicates
  /// collapsed, and the list capped at [max] so a round stays short.
  static List<String> rejoinTargets({
    required List<String> endpoints,
    required String? selfEndpoint,
    int max = 8,
  }) {
    final out = <String>[];
    final seen = <String>{};
    for (final raw in endpoints) {
      final endpoint = raw.trim();
      if (endpoint.isEmpty || endpoint == selfEndpoint) continue;
      if (!seen.add(endpoint)) continue;
      out.add(endpoint);
      if (out.length >= max) break;
    }
    return out;
  }

  /// A model name as the mesh should store it: trimmed, empty becomes null.
  /// Peers send "" for "nothing loaded", which must not erase a known name.
  static String? normalizeModelName(Object? value) {
    if (value is! String) return null;
    final name = value.trim();
    return name.isEmpty ? null : name;
  }

  /// The split summary after a peer answer.
  ///
  /// [hasField] is false for older peers that don't advertise the field at
  /// all: keep [known] then, so one short answer doesn't erase what an
  /// announcement taught us. A peer that sends the field is authoritative,
  /// including a null/empty value (the split ended, e.g. the model unloaded).
  static String? mergeSplitSummary({
    required bool hasField,
    required Object? value,
    String? known,
  }) {
    if (!hasField) return known;
    return normalizeModelName(value);
  }

  /// System models advertised by a `/mesh/info` or announce payload.
  ///
  /// Only a device that reports the platform model as *available* offers it;
  /// an unavailable model (not downloaded / not supported) must not show up
  /// in the mesh list, or chats are routed into a guaranteed 503.
  static List<String> systemModelsFrom(Object? systemAi) {
    if (systemAi is! Map || systemAi['available'] != true) return const [];
    final models = systemAi['models'];
    if (models is! List) return const [];
    final out = <String>[];
    for (final m in models) {
      final name = normalizeModelName(m);
      if (name != null && !out.contains(name)) out.add(name);
    }
    return out;
  }

  /// Every node that currently serves [modelName] (online or not), in node
  /// order. The UI marks offline hosts instead of hiding the model entirely.
  /// Duplicate views of one device (worker + announcement) collapse, keeping
  /// the online one.
  static List<MeshNodeInfo> modelHosts({
    required List<MeshNodeInfo> nodes,
    required String modelName,
    bool isSystem = false,
    bool isImage = false,
  }) {
    final name = normalizeModelName(modelName);
    if (name == null) return const [];
    final out = <MeshNodeInfo>[];
    final index = <String, int>{};
    for (final n in nodes) {
      final serves = isSystem
          ? n.systemModels.contains(name)
          : isImage
              ? n.imageModelLoaded && n.imageModelName == name
              : n.modelLoaded && n.modelName == name;
      if (!serves) continue;
      final key = (n.controlEndpoint ?? '').isNotEmpty
          ? n.controlEndpoint!
          : n.id;
      final i = index[key];
      if (i == null) {
        index[key] = out.length;
        out.add(n);
      } else if (out[i].state != NodeState.online && n.online) {
        out[i] = n;
      }
    }
    return out;
  }

  /// Devices a chat request may go to, best first: [preferredNodeId] (the
  /// device the user picked, or the current model host), then every other
  /// online device that serves the same model. This is re-evaluated after a
  /// failed attempt, so failover follows the *current* node view instead of a
  /// stale endpoint list.
  ///
  /// [modelName] null means "any loaded GGUF" (automatic routing). With
  /// [systemMode] only system models count, and a null [modelName] accepts
  /// any offered system model. [excludeEndpoints] holds hosts already tried.
  static List<MeshChatTarget> chatTargets({
    required List<MeshNodeInfo> nodes,
    required String selfId,
    String? preferredNodeId,
    String? modelName,
    bool systemMode = false,
    bool requireModel = true,
    Set<String> excludeEndpoints = const {},
  }) {
    final preferred = normalizeModelName(preferredNodeId);
    final wanted = normalizeModelName(modelName);
    final ordered = <MeshNodeInfo>[
      ...nodes.where((n) => n.id == preferred),
      ...nodes.where((n) => n.id != preferred),
    ];
    final out = <MeshChatTarget>[];
    final seen = <String>{};
    for (final n in ordered) {
      if (n.id == selfId || !n.online) continue;
      final endpoint = (n.controlEndpoint ?? '').trim();
      if (endpoint.isEmpty) continue;
      if (excludeEndpoints.contains(endpoint)) continue;
      if (requireModel) {
        final hosts = systemMode
            ? (wanted == null
                ? n.systemModels.isNotEmpty
                : n.systemModels.contains(wanted))
            : n.modelLoaded &&
                (wanted == null || n.modelName == wanted);
        if (!hosts) continue;
      }
      if (!seen.add(endpoint)) continue;
      out.add(MeshChatTarget(
        nodeId: n.id,
        endpoint: endpoint,
        modelName: wanted ??
            (systemMode
                ? (n.systemModels.isEmpty ? null : n.systemModels.first)
                : n.modelName),
        systemMode: systemMode,
      ));
    }
    return out;
  }

  /// Automatic chat fallback: best loaded model first, another device with
  /// the same model, other loaded models and then platform system models.
  /// Deduplication is by endpoint AND model kind, not endpoint alone.
  static List<MeshChatTarget> automaticChatTargets({
    required List<MeshNodeInfo> nodes,
    required String selfId,
    String? preferredNodeId,
    String? preferredModelName,
    String? preferredSystemNodeId,
  }) {
    final ordered = [
      if (preferredModelName != null)
        ...chatTargets(
          nodes: nodes, selfId: selfId, preferredNodeId: preferredNodeId,
          modelName: preferredModelName,
        ),
      ...chatTargets(
        nodes: nodes, selfId: selfId, preferredNodeId: preferredNodeId,
      ),
      ...chatTargets(
        nodes: nodes, selfId: selfId, preferredNodeId: preferredSystemNodeId,
        systemMode: true,
      ),
    ];
    final seen = <String>{};
    return [for (final target in ordered) if (seen.add(target.attemptKey)) target];
  }

  /// Devices an image generation request may go to, best first: the device
  /// the user picked, then every other online device that has an image
  /// (Stable Diffusion) model loaded. Mirrors [chatTargets]; a text model on
  /// the same device never counts as an image host.
  static List<MeshChatTarget> imageTargets({
    required List<MeshNodeInfo> nodes,
    required String selfId,
    String? preferredNodeId,
    String? modelName,
    Set<String> excludeEndpoints = const {},
  }) {
    final preferred = normalizeModelName(preferredNodeId);
    final wanted = normalizeModelName(modelName);
    final ordered = <MeshNodeInfo>[
      ...nodes.where((n) => n.id == preferred),
      ...nodes.where((n) => n.id != preferred),
    ];
    final out = <MeshChatTarget>[];
    final seen = <String>{};
    for (final n in ordered) {
      if (n.id == selfId || !n.online) continue;
      final endpoint = (n.controlEndpoint ?? '').trim();
      if (endpoint.isEmpty) continue;
      if (excludeEndpoints.contains(endpoint)) continue;
      if (!n.imageModelLoaded) continue;
      if (wanted != null && n.imageModelName != wanted) continue;
      if (!seen.add(endpoint)) continue;
      out.add(MeshChatTarget(
        nodeId: n.id,
        endpoint: endpoint,
        modelName: wanted ?? n.imageModelName,
      ));
    }
    return out;
  }

  /// Online devices (other than this one) whose platform can host Stable
  /// Diffusion, in node order. Used by the "load on another device" picker.
  static List<MeshNodeInfo> imageHostCandidates({
    required List<MeshNodeInfo> nodes,
    required String selfId,
  }) =>
      [
        for (final n in nodes)
          if (n.id != selfId && n.online && n.canHostImages) n,
      ];

  /// Helper files that ride along with an image model (TAESD, VAE, …). They
  /// must never be advertised or loaded as a model of their own.
  static bool isAuxiliaryImageFile(String filename) {
    final lower = filename.toLowerCase();
    return lower == 'taesd.safetensors' ||
        lower.startsWith('taesd-') ||
        lower.startsWith('taesd_') ||
        lower == 'diffusion_pytorch_model.safetensors' ||
        lower.endsWith('.vae.safetensors') ||
        lower.startsWith('vae-') ||
        lower.startsWith('vae_');
  }

  /// File extensions the app treats as Stable Diffusion models (mirrors
  /// ModelController.isImageModel). A CoreML model can be a directory.
  static bool isImageModelFile(String filename) {
    final lower = filename.toLowerCase();
    return lower.endsWith('.safetensors') ||
        lower.endsWith('.coreml') ||
        lower.endsWith('.mlpackage') ||
        lower.endsWith('.mlmodelc');
  }

  /// Why [filename] cannot be requested as a remote image model, or null when
  /// it can. The host resolves the name inside its own models directory, so a
  /// path is never accepted; helper files and non-image models are rejected.
  ///
  /// [knownImageModel] is true when this device's catalogue says the file is
  /// an image model (template/runtime `sd`). Such models may be GGUF files,
  /// which [isImageModelFile] cannot recognize from the extension alone.
  static String? imageModelRequestError(String filename,
      {bool knownImageModel = false}) {
    final name = filename.trim();
    if (name.isEmpty) return 'filename required';
    final lower = name.toLowerCase();
    if (lower.contains('/') ||
        lower.contains('\\') ||
        lower.contains('..')) {
      return 'filename must be a plain file name';
    }
    if (isAuxiliaryImageFile(name)) {
      return '$name is a helper file (TAESD/VAE), not a model';
    }
    final ggufImageModel = knownImageModel && lower.endsWith('.gguf');
    if (!isImageModelFile(name) && !ggufImageModel) {
      return '$name is not an image model '
          '(.safetensors, .gguf, .coreml, .mlpackage, .mlmodelc)';
    }
    return null;
  }

  /// Whether this device is connected over a slow/expensive transport. A
  /// Tailscale interface with no Wi-Fi/Ethernet underneath means the mesh
  /// traffic rides mobile data.
  static bool isMobileLink({
    required bool hasWifi,
    required bool hasEthernet,
    required bool hasTailscale,
    required bool hasCellular,
  }) {
    if (hasWifi || hasEthernet) return false;
    return hasTailscale || hasCellular;
  }

  /// Policy for this device's own contribution.
  static LocalPolicy localPolicy({
    required bool mobileLink,
    required bool clusterEnabled,
  }) {
    if (!clusterEnabled) {
      return const LocalPolicy(
          contribution: Contribution.none, reason: 'Cluster is off');
    }
    if (mobileLink) {
      return const LocalPolicy(
        contribution: Contribution.none,
        reason:
            'Connected over mobile data (Tailscale) — streaming only, not '
            'contributing, while the model still fits on the other devices',
      );
    }
    return const LocalPolicy(
        contribution: Contribution.full, reason: 'Local link');
  }

  /// Deterministic master election over the nodes a device knows about.
  ///
  /// 1. An explicitly user-chosen master wins (if online).
  /// 2. Otherwise the node that joined a mesh earliest wins ("the first
  ///    device you pair with is the master").
  /// 3. Ties break on the node id, so every node picks the same winner
  ///    without talking to each other.
  /// 4. Offline nodes are skipped; [preferredId] marks the user's choice;
  ///    [excludedIds] marks nodes that must not host (e.g. mobile links), and
  ///    nodes whose platform cannot host a split (iPad) never win either.
  static String? electMaster({
    required List<MeshNodeInfo> nodes,
    required String selfId,
    String? preferredId,
    Set<String> excludedIds = const {},
  }) {
    final candidates = nodes
        .where((n) =>
            n.id.isNotEmpty &&
            n.online &&
            n.canMaster &&
            !excludedIds.contains(n.id))
        .toList();
    if (candidates.isEmpty) return null;
    MeshNodeInfo? winner;
    if (preferredId != null) {
      winner =
          candidates.firstWhereOrNull((n) => n.id == preferredId);
    }
    winner ??= candidates.reduce((a, b) {
      if (a.sinceMs != b.sinceMs) return a.sinceMs < b.sinceMs ? a : b;
      return a.id.compareTo(b.id) < 0 ? a : b;
    });
    return winner.id;
  }

  /// Decides which master to follow after a peer announced [claimedMasterId].
  ///
  /// Two devices that both consider themselves master must not adopt each
  /// other: then neither runs an election any more, because each believes the
  /// other is the master. Claims are therefore compared with the same
  /// deterministic order on every device:
  ///
  /// 1. A user-chosen master wins.
  /// 2. A device follows whatever its current master itself follows (this
  ///    also breaks "A follows B while B follows A").
  /// 3. The earliest known join time wins; a known time beats an unknown one.
  /// 4. Otherwise the smaller node id wins, so both sides pick the same node.
  ///
  /// Pass the sender's join time as [claimedSinceMs] when the sender is the
  /// claimed master, and the known join time of a third device otherwise
  /// (0 when unknown). [claimedById] is the device that announced the claim.
  static String? resolveMaster({
    required String selfId,
    required int selfSinceMs,
    required String? currentMasterId,
    required String? claimedMasterId,
    String? claimedById,
    String? preferredId,
    int claimedSinceMs = 0,
    int currentSinceMs = 0,
  }) {
    final claimed = (claimedMasterId ?? '').trim();
    if (preferredId != null && preferredId.isNotEmpty) return preferredId;
    final current = (currentMasterId ?? '').trim();
    if (claimed.isEmpty) return current.isEmpty ? null : current;
    if (claimed == current) return claimed;
    // Our master moved on (or handed over): follow where it points, even if
    // that is us. Prevents two devices from following each other forever.
    if (claimedById != null &&
        claimedById.isNotEmpty &&
        claimedById == current) {
      return claimed;
    }
    // Somebody thinks we are the master, but we already follow another one:
    // don't drop that master on hearsay.
    if (claimed == selfId) return current.isEmpty ? selfId : current;
    if (current.isEmpty) return claimed;
    final currentSince = current == selfId ? selfSinceMs : currentSinceMs;
    final claimedWins = _claimBetter(
      aId: claimed,
      aSinceMs: claimedSinceMs,
      bId: current,
      bSinceMs: currentSince,
    );
    return claimedWins ? claimed : current;
  }

  /// True when claim a should replace claim b (see [resolveMaster]).
  static bool _claimBetter({
    required String aId,
    required int aSinceMs,
    required String bId,
    required int bSinceMs,
  }) {
    if (aId == bId) return false;
    if (aSinceMs > 0 && bSinceMs > 0 && aSinceMs != bSinceMs) {
      return aSinceMs < bSinceMs;
    }
    if (aSinceMs > 0 && bSinceMs <= 0) return true;
    if (bSinceMs > 0 && aSinceMs <= 0) return false;
    return aId.compareTo(bId) < 0;
  }

  /// The next node that should host the model, given the current view.
  /// Used when the master is lost. Mobile-linked nodes are excluded so the
  /// model doesn't land behind an expensive link, unless nothing else is
  /// left and [allowMobileFallback] is set.
  static String? failoverTarget({
    required List<MeshNodeInfo> nodes,
    required String selfId,
    String? preferredId,
  }) {
    final nonMobile = electMaster(
      nodes: nodes,
      selfId: selfId,
      preferredId: preferredId,
      excludedIds: {
        for (final n in nodes)
          if (n.linkType == LinkType.tailscaleMobile ||
              n.linkType == LinkType.cellular)
            n.id,
      },
    );
    return nonMobile ?? electMaster(nodes: nodes, selfId: selfId, preferredId: preferredId);
  }

  /// Every model hosted anywhere in the mesh right now, in node order:
  /// loaded GGUFs first, then loaded image models, then each node's system
  /// models. Duplicates (the same device seen twice) are collapsed by model
  /// key.
  static List<MeshHostedModel> hostedModels({
    required List<MeshNodeInfo> nodes,
    required String selfId,
  }) {
    final out = <MeshHostedModel>[];
    final seen = <String>{};
    for (final n in nodes) {
      if (n.state != NodeState.online) continue;
      final endpoint = n.controlEndpoint;
      if (n.modelLoaded && (n.modelName ?? '').isNotEmpty) {
        final model = MeshHostedModel(
          nodeId: n.id,
          nodeName: n.name,
          modelName: n.modelName!,
          isLocal: n.id == selfId,
          controlEndpoint: endpoint,
        );
        if (seen.add(model.key)) out.add(model);
      }
      final imageName = n.imageModelName;
      if (n.imageModelLoaded && (imageName ?? '').isNotEmpty) {
        final model = MeshHostedModel(
          nodeId: n.id,
          nodeName: n.name,
          modelName: imageName!,
          isImage: true,
          isLocal: n.id == selfId,
          controlEndpoint: endpoint,
        );
        if (seen.add(model.key)) out.add(model);
      }
      for (final name in n.systemModels) {
        final model = MeshHostedModel(
          nodeId: n.id,
          nodeName: n.name,
          modelName: name,
          isSystem: true,
          isLocal: n.id == selfId,
          controlEndpoint: endpoint,
        );
        if (seen.add(model.key)) out.add(model);
      }
    }
    return out;
  }

  /// The hosted models a chat/text endpoint can actually serve. Image models
  /// have no text backend, so they are dropped even though the mesh UI still
  /// lists them as hosted.
  static List<MeshHostedModel> chatHostedModels(List<MeshHostedModel> models) =>
      [
        for (final m in models)
          if (!m.isImage) m,
      ];

  /// Nodes that should carry the model after a device disappears: every
  /// online, contributing node. The caller re-plans the split over these.
  static List<MeshNodeInfo> rebalanceCandidates(
      List<MeshNodeInfo> nodes) {
    return [
      for (final n in nodes)
        if (n.online &&
            n.linkType != LinkType.tailscaleMobile &&
            n.linkType != LinkType.cellular)
          n,
    ];
  }

  // ── Remote settings ────────────────────────────────────────────────────

  /// Caps enforced for the free-text settings a peer may change.
  static const int maxSystemPromptLength = 8192;
  static const int maxStopSequences = 8;
  static const int maxStopSequenceLength = 64;
  static const int maxPreferredMasterLength = 128;

  /// Everything a mesh peer may read and change over /mesh/settings. This map
  /// is the whole whitelist: no API keys, no model paths, no free Hive access.
  static const Map<String, MeshSettingSpec> remoteSettings = {
    'temperature': MeshSettingSpec.number(min: 0, max: 2),
    'maxTokens': MeshSettingSpec.integer(min: 1),
    'contextSize': MeshSettingSpec.integer(min: 1),
    'globalSystemPrompt':
        MeshSettingSpec.text(maxLength: maxSystemPromptLength),
    'stopSequences': MeshSettingSpec.textList(
        maxItems: maxStopSequences, maxLength: maxStopSequenceLength),
    'litertPerformanceMode':
        MeshSettingSpec.choice(['auto_fast', 'gpu_fast', 'cpu_safe']),
    'imageSteps': MeshSettingSpec.integer(min: 1, max: 50),
    'imageGenSize': MeshSettingSpec.intChoice([0, 256, 320, 384, 512]),
    'imageGenForceCpu': MeshSettingSpec.boolean(),
    'inferenceMode':
        MeshSettingSpec.choice(['local', 'mesh', 'system', 'cloud']),
    'mesh.autoconnect': MeshSettingSpec.boolean(),
    'mesh.preferredMaster':
        MeshSettingSpec.text(maxLength: maxPreferredMasterLength),
  };

  /// Validates one /mesh/settings patch against [remoteSettings].
  ///
  /// [maxTokensSteps] and [contextSizeSteps] are the peer's current step
  /// ladders (they shrink for LiteRT models), so a value the peer's own
  /// settings screen could not produce is rejected. Nothing is applied here:
  /// the caller only applies [MeshSettingsResult.values] when [ok] is true.
  static MeshSettingsResult validateSettingsPatch(
    Object? patch, {
    List<int> maxTokensSteps = const [],
    List<int> contextSizeSteps = const [],
  }) {
    if (patch is! Map) {
      return const MeshSettingsResult(
          values: {}, errors: {'settings': 'a settings object is required'});
    }
    final values = <String, dynamic>{};
    final errors = <String, String>{};
    if (patch.isEmpty) errors['settings'] = 'no settings given';
    for (final entry in patch.entries) {
      final key = entry.key.toString();
      final spec = remoteSettings[key];
      if (spec == null) {
        errors[key] = 'unknown setting';
        continue;
      }
      final (value, error) = _normalizeSetting(
        key,
        spec,
        entry.value,
        maxTokensSteps: maxTokensSteps,
        contextSizeSteps: contextSizeSteps,
      );
      if (error != null) {
        errors[key] = error;
      } else {
        values[key] = value;
      }
    }
    return MeshSettingsResult(values: values, errors: errors);
  }

  /// Why each requested key may not change right now (missing keys are
  /// allowed). Structural changes are refused while a model is loading or
  /// generating; the context window cannot change under a loaded model either,
  /// and image settings wait for a running image generation.
  static Map<String, String> blockedSettings({
    required Iterable<String> keys,
    required bool modelLoading,
    required bool modelGenerating,
    required bool modelLoaded,
    required bool imageGenerating,
  }) {
    final out = <String, String>{};
    for (final key in keys) {
      if (key == 'contextSize' &&
          (modelLoading || modelGenerating || modelLoaded)) {
        out[key] = modelLoaded
            ? 'unload the model before changing the context size'
            : 'the model is busy';
      } else if ((key == 'maxTokens' ||
              key == 'litertPerformanceMode' ||
              key == 'imageSteps' ||
              key == 'imageGenSize' ||
              key == 'inferenceMode') &&
          (modelLoading || modelGenerating)) {
        out[key] =
            modelLoading ? 'a model is loading' : 'the model is generating';
      } else if ((key == 'imageSteps' ||
              key == 'imageGenSize' ||
              key == 'imageGenForceCpu') &&
          imageGenerating) {
        out[key] = 'an image is still generating';
      }
    }
    return out;
  }

  static (Object?, String?) _normalizeSetting(
    String key,
    MeshSettingSpec spec,
    Object? value, {
    required List<int> maxTokensSteps,
    required List<int> contextSizeSteps,
  }) {
    switch (spec.type) {
      case MeshSettingType.number:
        if (value is! num || !value.isFinite) {
          return (null, 'a number is required');
        }
        final number = value.toDouble();
        if ((spec.min != null && number < spec.min!) ||
            (spec.max != null && number > spec.max!)) {
          return (null, 'must be between ${spec.min} and ${spec.max}');
        }
        return (number, null);
      case MeshSettingType.integer:
        if (value is! num ||
            !value.isFinite ||
            value != value.roundToDouble()) {
          return (null, 'a whole number is required');
        }
        final number = value.toInt();
        if ((spec.min != null && number < spec.min!) ||
            (spec.max != null && number > spec.max!)) {
          return (null, 'must be between ${spec.min} and ${spec.max}');
        }
        if (spec.allowedInts.isNotEmpty &&
            !spec.allowedInts.contains(number)) {
          return (null, 'allowed: ${spec.allowedInts.join(', ')}');
        }
        final steps = key == 'maxTokens'
            ? maxTokensSteps
            : key == 'contextSize'
                ? contextSizeSteps
                : const <int>[];
        if (steps.isNotEmpty && !steps.contains(number)) {
          return (null, 'not an allowed step (${steps.join(', ')})');
        }
        return (number, null);
      case MeshSettingType.boolean:
        if (value is! bool) return (null, 'true or false is required');
        return (value, null);
      case MeshSettingType.text:
        if (value is! String) return (null, 'text is required');
        final text = value.trim();
        if (text.length > spec.maxLength) {
          return (null, 'too long (max ${spec.maxLength} characters)');
        }
        return (text, null);
      case MeshSettingType.textList:
        if (value is! List) return (null, 'a list of strings is required');
        final list = <String>[];
        for (final item in value) {
          if (item is! String) return (null, 'a list of strings is required');
          final text = item.trim();
          if (text.isEmpty) continue;
          if (text.length > spec.maxLength) {
            return (
              null,
              'each entry may have at most ${spec.maxLength} characters'
            );
          }
          if (!list.contains(text)) list.add(text);
        }
        if (list.length > spec.maxItems) {
          return (null, 'at most ${spec.maxItems} entries');
        }
        return (list, null);
      case MeshSettingType.choice:
        if (value is! String || !spec.choices.contains(value)) {
          return (null, 'allowed: ${spec.choices.join(', ')}');
        }
        return (value, null);
    }
  }
}

extension _FirstWhereOrNull<T> on Iterable<T> {
  T? firstWhereOrNull(bool Function(T) test) {
    for (final e in this) {
      if (test(e)) return e;
    }
    return null;
  }
}
