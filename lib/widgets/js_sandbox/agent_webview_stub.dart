import 'package:flutter/material.dart';

import 'agent_webview_base.dart';

/// Web (and any other target without `dart:io`): there is no embedded
/// WebView, and no process to hand a URL to.
bool get agentWebviewSupported => false;

AgentWebviewHandle createAgentWebviewHandle({
  required void Function(String line) onConsole,
  required void Function(String url) onUrlChanged,
}) =>
    _StubAgentWebview();

class _StubAgentWebview implements AgentWebviewHandle {
  @override
  bool get isSupported => false;

  @override
  String get currentUrl => '';

  @override
  final List<String> consoleLines = <String>[];

  @override
  Widget buildView(BuildContext context) {
    final muted = Theme.of(context).hintColor;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.public_off_rounded, size: 26, color: muted),
            const SizedBox(height: 8),
            Text(
              'The in-app WebView is not available in the browser build.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: muted),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Future<String> open(String target) async =>
      'The in-app WebView is not available in the browser build. '
      'Open $target in a browser tab instead.';

  @override
  Future<String> openHtml(String html, {String? baseUrl}) async =>
      'The in-app WebView is not available in the browser build.';

  @override
  Future<String> eval(String js) async =>
      'JavaScript cannot run: the in-app WebView is not available in the '
      'browser build.';

  @override
  Future<String> readPageText() async =>
      'The in-app WebView is not available in the browser build.';

  @override
  String readConsole({int recent = 40}) => '(console is empty)';

  @override
  void clearConsole() {}

  @override
  void dispose() {}
}
