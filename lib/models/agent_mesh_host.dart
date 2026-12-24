/// An SSH host the Agent Mesh connects to. Agents run there as tmux sessions
/// on the guest side and are reached through the guest-side `agentctl` script.
class AgentMeshHost {
  final String id;
  final String host;
  final int port;
  final String user;
  final String? password;
  final DateTime createdAt;

  AgentMeshHost({
    required this.id,
    required this.host,
    required this.port,
    required this.user,
    this.password,
    DateTime? createdAt,
  }) : createdAt = createdAt ?? DateTime.now();

  factory AgentMeshHost.fromMap(Map<dynamic, dynamic> map) {
    final created = map['createdAt'];
    return AgentMeshHost(
      id: map['id'] as String? ?? '',
      host: map['host'] as String? ?? '',
      port: map['port'] as int? ?? 22,
      user: map['user'] as String? ?? '',
      password: map['password'] as String?,
      createdAt: created is String ? DateTime.tryParse(created) : null,
    );
  }

  Map<String, dynamic> toMap() => {
    'id': id,
    'host': host,
    'port': port,
    'user': user,
    if (password != null) 'password': password,
    'createdAt': createdAt.toIso8601String(),
  };

  @override
  String toString() => 'AgentMeshHost($host:$port @$user)';
}
