import 'agent_webview_base.dart';
import 'agent_webview_stub.dart'
    if (dart.library.io) 'agent_webview_native.dart' as impl;

export 'agent_webview_base.dart';

/// Whether this build can embed a live WebView (Android, iOS, macOS).
bool get agentWebviewSupported => impl.agentWebviewSupported;

/// Creates the WebView handle used by the agent loop and the Apps preview.
AgentWebviewHandle createAgentWebviewHandle({
  required void Function(String line) onConsole,
  required void Function(String url) onUrlChanged,
}) =>
    impl.createAgentWebviewHandle(
      onConsole: onConsole,
      onUrlChanged: onUrlChanged,
    );
