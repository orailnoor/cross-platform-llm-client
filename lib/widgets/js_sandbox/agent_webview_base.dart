import 'package:flutter/widgets.dart';

/// Platform-independent handle to the agent's embedded WebView.
///
/// Implementations exist for native platforms with a webview_flutter plugin
/// (`agent_webview_native.dart`) and for everything else
/// (`agent_webview_stub.dart`). Where no WebView exists, [isSupported] is
/// false, [buildView] shows a notice and [open] can at most hand the URL to
/// the system browser.
abstract class AgentWebviewHandle {
  /// Whether a live WebView can be embedded on this platform.
  bool get isSupported;

  /// Last known URL (empty while nothing has been loaded).
  String get currentUrl;

  /// Captured console messages, oldest first (bounded).
  List<String> get consoleLines;

  /// The live WebView widget, or an unsupported-platform notice.
  Widget buildView(BuildContext context);

  /// Loads an http(s) URL, a `file://` URL or an absolute local file path.
  Future<String> open(String target);

  /// Loads [html] as a document (used by artifact previews).
  Future<String> openHtml(String html, {String? baseUrl});

  /// Runs [js] in the page and returns its value as text.
  Future<String> eval(String js);

  /// Returns the visible text of the current page (bounded).
  Future<String> readPageText();

  /// Joins the last [recent] console messages.
  String readConsole({int recent = 40});

  /// Drops the console buffer.
  void clearConsole();

  /// Releases the handle. The platform view is owned by the widget tree.
  void dispose();
}
