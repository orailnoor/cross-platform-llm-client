/// One tmux-managed agent session on an Agent Mesh host, as reported by the
/// guest-side `agentctl list`.
class AgentSession {
  final String id;
  final String name;
  final String host;
  final String status;

  const AgentSession({
    required this.id,
    required this.name,
    required this.host,
    required this.status,
  });
}
