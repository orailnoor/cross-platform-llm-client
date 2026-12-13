import 'dart:js_interop';
import 'dart:ui_web' as ui_web;

import 'package:flutter/widgets.dart';
import 'package:web/web.dart' as web;

/// Web implementation: the artifact runs in a sandboxed iframe
/// (`allow-scripts`, no same-origin) so it can never touch the app.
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

  @override
  State<JsSandboxView> createState() => _JsSandboxViewState();
}

class _JsSandboxViewState extends State<JsSandboxView> {
  static int _serial = 0;
  late final String _viewType;
  late final JSFunction _messageListener;

  @override
  void initState() {
    super.initState();
    _viewType = 'plm-js-sandbox-${_serial++}';
    ui_web.platformViewRegistry.registerViewFactory(_viewType, (int viewId) {
      final iframe =
          web.document.createElement('iframe') as web.HTMLIFrameElement;
      iframe.setAttribute('sandbox', 'allow-scripts');
      iframe.setAttribute('style',
          'border:0;width:100%;height:100%;background:#fff;display:block');
      iframe.srcdoc = widget.html.toJS;
      return iframe;
    });

    _messageListener = ((web.MessageEvent event) {
      final data = event.data?.dartify();
      if (data is! Map) return;
      if (data['__plmSandbox'] != widget.sandboxId) return;
      final kind = data['kind']?.toString() ?? 'log';
      final text = data['text']?.toString() ?? '';
      widget.onConsole?.call(text.isEmpty ? kind : '$kind: $text');
    }).toJS;
    web.window.addEventListener('message', _messageListener);
  }

  @override
  void dispose() {
    web.window.removeEventListener('message', _messageListener);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => HtmlElementView(viewType: _viewType);
}
