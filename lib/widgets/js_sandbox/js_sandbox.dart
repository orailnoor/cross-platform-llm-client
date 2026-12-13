import 'package:flutter/widgets.dart';

import 'js_sandbox_stub.dart'
    if (dart.library.js_interop) 'js_sandbox_web.dart'
    if (dart.library.io) 'js_sandbox_native.dart' as impl;

/// Renders a sandboxed HTML document with client-side JavaScript execution.
///
/// - Web: a sandboxed iframe (`allow-scripts`, no same-origin).
/// - Android / iOS / macOS / Windows: an embedded WebView.
/// - Linux and other targets: a fallback card with the code and an
///   "open in browser" action.
class JsSandbox extends StatelessWidget {
  final String html;
  final String sandboxId;
  final ValueChanged<String>? onConsole;

  const JsSandbox({
    super.key,
    required this.html,
    required this.sandboxId,
    this.onConsole,
  });

  @override
  Widget build(BuildContext context) => impl.JsSandboxView(
        html: html,
        sandboxId: sandboxId,
        onConsole: onConsole,
      );
}
