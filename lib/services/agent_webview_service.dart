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

  /// Whether some widget currently owns the WebView mount. A platform view
  /// can only live in one widget at a time: mounting the same handle twice
  /// corrupts the element tree (Flutter asserts `_dependents.isEmpty`).
  bool _viewOwner = false;

  bool acquireView() {
    if (_viewOwner) return false;
    _viewOwner = true;
    return true;
  }

  void releaseView() => _viewOwner = false;

  Widget buildView(BuildContext context) => AgentWebviewHost(service: this);

  @override
  void onClose() {
    _handle?.dispose();
    _handle = null;
    super.onClose();
  }
}

/// Renders the agent's WebView exactly once. A second host (another tab that
/// stays alive in an IndexedStack) gets a note instead of a second mount.
class AgentWebviewHost extends StatefulWidget {
  final AgentWebviewService service;
  const AgentWebviewHost({super.key, required this.service});

  @override
  State<AgentWebviewHost> createState() => _AgentWebviewHostState();
}

class _AgentWebviewHostState extends State<AgentWebviewHost> {
  late final bool _owns = widget.service.acquireView();

  @override
  void dispose() {
    if (_owns) widget.service.releaseView();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_owns) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(16),
          child: Text(
            'The agent WebView is already open in another tab.',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13),
          ),
        ),
      );
    }
    return widget.service.handle.buildView(context);
  }
}
