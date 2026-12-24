import 'package:flutter/material.dart';

/// Fallback for targets with no webview support.
class JsSandboxView extends StatelessWidget {
  final String html;
  final String sandboxId;
  final ValueChanged<String>? onConsole;

  const JsSandboxView({
    super.key,
    required this.html,
    required this.sandboxId,
    this.onConsole,
  });

  @override
  Widget build(BuildContext context) {
    return const Center(
      child: Padding(
        padding: EdgeInsets.all(16),
        child: Text(
          'Interactive preview is not available on this platform.',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 13, color: Color(0xFF8E8E93)),
        ),
      ),
    );
  }
}
