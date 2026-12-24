import 'package:get/get.dart';

import 'runtime_engine.dart';
import '../agent_mesh_service.dart';

/// Agent Mesh — sends prompts to a remote tmux agent over SSH and reads its
/// captured output back as the "model" reply.
class AgentMeshEngine extends RuntimeEngine {
  static const List<String> _platforms = [
    'android',
    'ios',
    'linux',
    'macos',
    'windows',
  ];

  AgentMeshService get _mesh => Get.find<AgentMeshService>();

  @override
  String get id => 'agentmesh';

  @override
  String get name => 'Agent Mesh';

  @override
  List<String> get platforms => _platforms;

  @override
  RuntimeType get type => RuntimeType.text;

  @override
  String get version => '1';

  @override
  Future<RuntimeAvailability> checkAvailability() async {
    final mesh = _mesh;
    if (mesh.isConnected.value) {
      return const RuntimeAvailability.available();
    }
    if (mesh.status.value == 'connecting') {
      return const RuntimeAvailability.unavailable('Connecting…');
    }
    final host = mesh.currentHost;
    if (host == null) {
      return const RuntimeAvailability.unavailable('No host configured.');
    }
    return RuntimeAvailability.unavailable(
      'Not connected: ${host.host}:${host.port}',
    );
  }

  @override
  Future<BenchmarkResult> benchmark({
    required String prompt,
    int maxTokens = 64,
  }) async {
    final mesh = _mesh;
    final name = mesh.activeAgentName.value;
    if (name == null || name.isEmpty) {
      return BenchmarkResult(success: false, error: 'No agent selected.');
    }
    final stopwatch = Stopwatch()..start();
    try {
      await mesh.send(name, prompt);
      final text = await mesh.capture(name);
      stopwatch.stop();
      final seconds = stopwatch.elapsedMilliseconds / 1000.0;
      final tokens = (text.length / 4).ceil();
      return BenchmarkResult(
        success: true,
        inputTokens: (prompt.length / 4).ceil(),
        outputTokens: tokens,
        latencyMs: stopwatch.elapsedMilliseconds.toDouble(),
        tokensPerSecond: seconds > 0 && tokens > 0 ? tokens / seconds : 0,
        at: DateTime.now(),
      );
    } catch (e) {
      stopwatch.stop();
      return BenchmarkResult(success: false, error: 'Benchmark failed: $e');
    }
  }

  @override
  Future<TrafficStats> getTraffic() async =>
      TrafficStats(activeConnections: _mesh.isConnected.value ? 1 : 0);

  @override
  Future<List<CrashHost>> getCrashedHosts() async {
    final mesh = _mesh;
    if (mesh.isConnected.value) return const [];
    final host = mesh.currentHost;
    if (host == null) return const [];
    return [
      CrashHost(
        host: host.host,
        name: name,
        lastCrashAt: DateTime.now(),
        message: 'Not connected (status: ${mesh.status.value}).',
      ),
    ];
  }
}
