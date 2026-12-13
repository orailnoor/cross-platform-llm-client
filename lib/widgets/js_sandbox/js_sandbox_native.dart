import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../core/ui.dart';

/// Native implementation: an embedded WebView with JavaScript enabled.
///
/// Linux and Windows have no supported WebView here, so the artifact falls
/// back to a card that opens the generated HTML in the system browser.
class JsSandboxView extends StatefulWidget {
  final String html;
  final String sandboxId;
  final ValueChanged<String>? onConsole;

  const JsSandboxView({
    super.key,
    required this.html,
    required this.sandboxId,
    this.onConsole,
  });

  static bool get webViewSupported =>
      Platform.isAndroid || Platform.isIOS || Platform.isMacOS;

  @override
  State<JsSandboxView> createState() => _JsSandboxViewState();
}

class _JsSandboxViewState extends State<JsSandboxView> {
  WebViewController? _controller;

  @override
  void initState() {
    super.initState();
    if (!JsSandboxView.webViewSupported) return;
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..addJavaScriptChannel(
        'SandboxConsole',
        onMessageReceived: (message) => widget.onConsole?.call(message.message),
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (request) {
            final scheme = Uri.tryParse(request.url)?.scheme ?? '';
            return scheme.isEmpty || scheme == 'about' || scheme == 'data'
                ? NavigationDecision.navigate
                : NavigationDecision.prevent;
          },
        ),
      )
      ..loadHtmlString(widget.html);
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    if (controller == null) return _BrowserFallback(html: widget.html);
    return WebViewWidget(controller: controller);
  }
}

class _BrowserFallback extends StatelessWidget {
  final String html;
  const _BrowserFallback({required this.html});

  Future<void> _open() async {
    try {
      final dir = await getTemporaryDirectory();
      final file = File(
        '${dir.path}/artifact_preview_${DateTime.now().millisecondsSinceEpoch}.html',
      );
      await file.writeAsString(html);
      final command = Platform.isMacOS
          ? 'open'
          : Platform.isWindows
              ? 'explorer'
              : 'xdg-open';
      await Process.run(command, [file.path]);
    } catch (e) {
      showToast('Preview failed', '$e', tone: ToastTone.error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final muted = Theme.of(context).hintColor;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.open_in_browser_rounded, size: 26, color: muted),
            const SizedBox(height: 8),
            Text(
              'Inline preview is not available on this platform.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: muted),
            ),
            const SizedBox(height: 8),
            TextButton(onPressed: _open, child: const Text('Open in browser')),
          ],
        ),
      ),
    );
  }
}
