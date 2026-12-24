import 'dart:async';
import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';
import 'package:get/get.dart';
import 'package:uuid/uuid.dart';

import '../core/constants.dart';
import '../models/agent_mesh_host.dart';
import '../models/agent_session.dart';
import 'app_log_service.dart';
import 'hive_service.dart';

/// The narrow SSH client the mesh uses. [SshAgentMeshClient] adapts a real
/// [SSHClient]; tests inject a fake instead.
abstract class AgentMeshClient {
  Future<String> run(String command);
  Future<void> close();
}

class _SshAgentMeshClient implements AgentMeshClient {
  _SshAgentMeshClient(this._client);
  final SSHClient _client;

  @override
  Future<String> run(String command) async {
    final result = await _client.runWithResult(command);
    if ((result.exitCode != null && result.exitCode != 0) ||
        result.exitSignal != null) {
      // Do not mistake SSH stderr for successful agent output. Leave the
      // command itself (which may contain private prompts) out of the error.
      throw StateError(
        'Remote agent command failed (exit code ${result.exitCode ?? 'unknown'}).',
      );
    }
    return utf8.decode(result.stdout, allowMalformed: true).trim();
  }

  @override
  Future<void> close() => _client.close();
}

typedef AgentMeshSshConnector = Future<AgentMeshClient> Function(
  AgentMeshHost host,
);

/// Agent Mesh — remote coding agents running as tmux sessions on an SSH host.
/// Commands reach the agents through the guest-side `agentctl` script:
/// `agentctl list`, `agentctl send <name> <base64-text>`,
/// `agentctl capture <name>`, `agentctl create <name> <cmd>`,
/// `agentctl kill <name>`.
class AgentMeshService extends GetxService {
  AgentMeshService({AgentMeshSshConnector? sshConnector})
    : _sshConnector = sshConnector ?? AgentMeshService.defaultSshConnector;

  static Future<AgentMeshClient> defaultSshConnector(AgentMeshHost host) async {
    const timeout = Duration(seconds: 15);
    final socket = await SSHSocket.connect(
      host.host,
      host.port,
      timeout: timeout,
    );
    final client = SSHClient(
      socket,
      username: host.user,
      onPasswordRequest: () => host.password,
    );
    try {
      await client.authenticated.timeout(timeout);
      return _SshAgentMeshClient(client);
    } catch (_) {
      // An authentication timeout/failure must not leave the socket alive.
      socket.destroy();
      rethrow;
    }
  }

  final HiveService _hive = Get.find<HiveService>();
  final AppLogService _log = Get.find<AppLogService>();
  final AgentMeshSshConnector _sshConnector;
  final _uuid = const Uuid();

  AgentMeshClient? _client;
  String? _connectedHostId;
  int _connectionEpoch = 0;

  final isConnected = false.obs; // 'connecting' | 'connected' | ...
  final status = 'disconnected'.obs;
  final currentHostId = Rxn<String>();
  final activeAgentName = Rxn<String>();

  // ─── Hosts ─────────────────────────────────────────

  List<AgentMeshHost> get hosts => _hive.agentMeshHostsBox.values
      .whereType<Map>()
      .map(AgentMeshHost.fromMap)
      .toList();

  AgentMeshHost? get currentHost {
    final id = currentHostId.value;
    if (id == null) return null;
    for (final host in hosts) {
      if (host.id == id) return host;
    }
    return null;
  }

  @override
  void onInit() {
    super.onInit();
    final current = _hive.getSetting<String>(
      AppConstants.keyAgentMeshCurrentHost,
    );
    if (current != null && _hostById(current) != null) {
      currentHostId.value = current;
    }
    final active = _hive.getSetting<String>(
      AppConstants.keyAgentMeshActiveAgent,
    );
    if (currentHostId.value != null && active != null && active.isNotEmpty) {
      activeAgentName.value = active;
    }
  }

  Future<void> addHost({required AgentMeshHost host}) async {
    final id = host.id.trim().isEmpty ? _uuid.v4() : host.id.trim();
    final entry = AgentMeshHost(
      id: id,
      host: host.host,
      port: host.port,
      user: host.user,
      password: host.password,
      createdAt: host.createdAt,
    );
    final old = _hostById(id);
    if (currentHostId.value == id &&
        old != null &&
        (old.host != entry.host ||
            old.port != entry.port ||
            old.user != entry.user ||
            old.password != entry.password)) {
      // Editing connection details invalidates the old connection.
      await disconnect();
      await setActiveAgent(null);
    }
    await _hive.agentMeshHostsBox.put(id, entry.toMap());
    if (currentHostId.value == null) {
      await setCurrentHost(id);
    }
  }

  Future<void> removeHost(String id) async {
    if (currentHostId.value == id) {
      await setCurrentHost(null);
    }
    await _hive.agentMeshHostsBox.delete(id);
  }

  Future<void> setCurrentHost(String? id) async {
    final normalized = id == null || id.trim().isEmpty ? null : id.trim();
    if (normalized != null && _hostById(normalized) == null) {
      throw StateError('Agent Mesh: Unknown host: $normalized');
    }
    if (normalized == currentHostId.value) return;
    // Disconnect synchronously before publishing a different selection.
    final closing = disconnect();
    await _selectHost(normalized);
    await closing;
  }

  /// Updates the selected host without modifying the connection epoch.
  /// A session name belongs to one host; never carry it to another one.
  Future<void> _selectHost(String? id) async {
    final changed = currentHostId.value != id;
    currentHostId.value = id;
    if (changed) activeAgentName.value = null;
    await Future.wait([
      _hive.setSetting(AppConstants.keyAgentMeshCurrentHost, id ?? ''),
      if (changed) _hive.setSetting(AppConstants.keyAgentMeshActiveAgent, ''),
    ]);
  }

  Future<void> setActiveAgent(String? name) async {
    final normalized = name == null || name.trim().isEmpty ? null : name.trim();
    activeAgentName.value = normalized;
    await _hive.setSetting(
      AppConstants.keyAgentMeshActiveAgent,
      normalized ?? '',
    );
  }

  // ─── Connect / disconnect ──────────────────────────

  Future<void> connect(String hostId) async {
    final id = hostId.trim();
    final host = _hostById(id);
    if (host == null) {
      throw StateError('Agent Mesh: Unknown host: $hostId');
    }
    final epoch = ++_connectionEpoch;
    final oldClient = _client;
    _client = null;
    _connectedHostId = null;
    isConnected.value = false;
    status.value = 'connecting';
    try {
      await Future.wait([_selectHost(id), _closeClient(oldClient)]);
      if (epoch != _connectionEpoch) return;
      final client = await _sshConnector(host);
      if (epoch != _connectionEpoch) {
        // A later connect/disconnect owns the service now. Never publish a
        // stale SSH client or allow commands to reach the superseded host.
        if (!identical(_client, client)) await _closeClient(client);
        return;
      }
      _client = client;
      _connectedHostId = id;
      isConnected.value = true;
      status.value = 'connected';
    } catch (e) {
      if (epoch != _connectionEpoch) return;
      _client = null;
      _connectedHostId = null;
      isConnected.value = false;
      status.value = 'error';
      _log.error('Agent Mesh connect failed', details: e);
      rethrow;
    }
  }

  Future<void> _closeClient(AgentMeshClient? client) async {
    if (client == null) return;
    try {
      await client.close().timeout(const Duration(seconds: 5));
    } catch (_) {}
  }

  Future<void> disconnect() async {
    ++_connectionEpoch;
    final client = _client;
    _client = null;
    _connectedHostId = null;
    isConnected.value = false;
    status.value = 'disconnected';
    await _closeClient(client);
  }

  /// Reconnects to the current host, resuming it if it is configured.
  Future<void> reconnect() async {
    final hostId = currentHostId.value;
    if (hostId == null) {
      throw StateError('Agent Mesh: No host configured.');
    }
    for (var attempt = 0; attempt < 3; attempt++) {
      final epoch = _connectionEpoch + 1;
      try {
        await connect(hostId);
        return;
      } catch (_) {
        if (epoch != _connectionEpoch) return;
        if (attempt == 2) rethrow;
        await Future.delayed(const Duration(seconds: 2));
        if (epoch != _connectionEpoch || currentHostId.value != hostId) return;
      }
    }
  }

  @override
  void onClose() {
    unawaited(disconnect());
    super.onClose();
  }

  AgentMeshHost? _hostById(String id) {
    for (final host in hosts) {
      if (host.id == id) return host;
    }
    return null;
  }

  // ─── Guest commands (agentctl) ─────────────────────

  Future<String> _run(String command) async {
    final client = _client;
    final epoch = _connectionEpoch;
    if (client == null || _connectedHostId != currentHostId.value) {
      throw StateError('Agent Mesh: Not connected to the selected host.');
    }
    final result = await client.run(command);
    if (epoch != _connectionEpoch || !identical(client, _client)) {
      throw StateError('Agent Mesh: Connection changed during the command.');
    }
    return result;
  }

  /// Lists the tmux agents on the host as [AgentSession] entries
  /// (`agentctl list` output: one `<name>\t<status>` line per agent).
  Future<List<AgentSession>> list() async {
    final hostId = _connectedHostId;
    final output = await _run('agentctl list');
    final sessions = <AgentSession>[];
    for (final raw in output.split('\n')) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      final tab = line.indexOf('\t');
      final name = tab >= 0 ? line.substring(0, tab).trim() : line;
      final status = tab >= 0 ? line.substring(tab + 1).trim() : 'idle';
      if (name.isEmpty) continue;
      sessions.add(
        AgentSession(
          id: name,
          name: name,
          host: hostId ?? '',
          status: status.isEmpty ? 'idle' : status,
        ),
      );
    }
    return sessions;
  }

  /// Sends [text] to the agent [name] via `agentctl send`.
  Future<void> send(String name, String text) async {
    final encoded = base64Encode(utf8.encode(text));
    await _run('agentctl send ${_shellQuote(name)} ${_shellQuote(encoded)}');
  }

  /// Captures the current output of the agent [name] via `agentctl capture`.
  Future<String> capture(String name) async {
    return _run('agentctl capture ${_shellQuote(name)}');
  }

  /// Creates a new agent session [name] running [cmd] via `agentctl create`.
  Future<void> create(String name, String cmd) async {
    await _run('agentctl create ${_shellQuote(name)} ${_shellQuote(cmd)}');
  }

  /// Kills the agent session [name] via `agentctl kill`.
  Future<void> kill(String name) async {
    await _run('agentctl kill ${_shellQuote(name)}');
  }

  static String _shellQuote(String value) =>
      "'${value.replaceAll("'", "'\\''")}'";
}
