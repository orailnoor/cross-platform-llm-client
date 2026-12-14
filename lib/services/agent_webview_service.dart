import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

import '../core/constants.dart';
import '../widgets/js_sandbox/agent_webview.dart';

/// Owns the WebView the agent drives: opening pages (or saved apps), running
/// JavaScript, and reading the console and the page text.
///
/// The platform glue lives in `lib/widgets/js_sandbox/agent_webview*.dart`;
/// on Linux/Windows/web no WebView exists, so the service reports
/// [isSupported] false and [open] falls back to the system browser where a
/// process can be spawned.
class AgentWebviewService extends GetxService {
  AgentWebviewHandle? _handle;

  final isSupported = false.obs;
  final currentUrl = ''.obs;
  final consoleLines = <String>[].obs;
  final isOpen = false.obs;

  /// Resolves `app:<name>` to a file path. Set by the agent/Apps UI, which
  /// owns the io-only AppsService, so this service stays web-compilable.
  Future<String?> Function(String name)? appPathResolver;

  /// True when this build can embed a live WebView (Android/iOS/macOS).
  static bool get isSupportedOnThisPlatform => agentWebviewSupported;

  /// Registers the service on first use (main.dart does not know about it).
  static AgentWebviewService ensure() => Get.isRegistered<AgentWebviewService>()
      ? Get.find<AgentWebviewService>()
      : Get.put(AgentWebviewService());

  @override
  void onInit() {
    super.onInit();
    isSupported.value = handle.isSupported;
  }

  AgentWebviewHandle get handle {
    final existing = _handle;
    if (existing != null) return existing;
    final created = createAgentWebviewHandle(
      onConsole: _onConsole,
      onUrlChanged: _onUrlChanged,
    );
    _handle = created;
    return created;
  }

  void _onConsole(String line) {
    consoleLines.add(line);
    while (consoleLines.length > AppConstants.agentMaxConsoleEntries) {
      consoleLines.removeAt(0);
    }
  }

  void _onUrlChanged(String url) {
    currentUrl.value = url;
    if (url.isNotEmpty) isOpen.value = true;
  }

  /// Opens an http(s) URL, a local file path, or `app:<name>` (a saved app).
  Future<String> open(String target) async {
    var resolved = target.trim();
    if (resolved.toLowerCase().startsWith('app:')) {
      var name = resolved.substring(4).trim();
      // Tolerate "app:<name>" / 'app:"name"' from the model.
      if (name.length >= 2 &&
          ((name.startsWith('<') && name.endsWith('>')) ||
              (name.startsWith('"') && name.endsWith('"')) ||
              (name.startsWith("'") && name.endsWith("'")))) {
        name = name.substring(1, name.length - 1).trim();
      }
      final resolver = appPathResolver;
      if (resolver == null) {
        return 'Opening saved apps is not available here.';
      }
      final path = await resolver(name);
      if (path == null) {
        return 'App "$name" was not found in the Apps library.';
      }
      resolved = path;
    }
    final result = await handle.open(resolved);
    if (result.startsWith('Opened')) isOpen.value = true;
    return result;
  }

  Future<String> openHtml(String html, {String? baseUrl}) =>
      handle.openHtml(html, baseUrl: baseUrl);

  Future<String> eval(String js) => handle.eval(js);

  Future<String> readPageText() => handle.readPageText();

  String readConsole({int recent = 40}) => handle.readConsole(recent: recent);

  void clearConsole() {
    handle.clearConsole();
    consoleLines.clear();
  }

  Widget buildView(BuildContext context) => handle.buildView(context);

  @override
  void onClose() {
    _handle?.dispose();
    _handle = null;
    super.onClose();
  }
}
