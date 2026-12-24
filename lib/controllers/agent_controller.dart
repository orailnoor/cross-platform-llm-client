import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:uuid/uuid.dart';

import '../controllers/settings_controller.dart';
import '../models/chat_message.dart';
import '../services/agent_webview_service.dart';
import '../services/apps_service.dart';
import '../services/cloud_service.dart';
import '../services/execution_service.dart';
import '../services/inference_service.dart';
import '../services/system_ai_service.dart';
import '../services/unkernel_shell.dart';

/// Drives the in-app agent: a conversation with the local / cloud model that
/// may drive a WebView (`WEB:`), save apps (`APP:`) or spawn shell commands
/// (`CMD:`) and feeds the results back until the agent answers without one.
class AgentController extends GetxController {
  final _uuid = const Uuid();

  /// The agent persona handed to local and cloud models alike.
  String get agentSystemPrompt {
    final shell = UnkernelShell.isSupported;
    final webview = AgentWebviewService.isSupportedOnThisPlatform;
    return '''You are the agent of PrivateLM, an autonomous assistant that can drive an embedded WebView and, where available, a Linux shell.

Tools
- WebView: open web pages or saved app files, run JavaScript, read the browser console and the visible page text.
- Shell: run commands in a small Alpine Linux sandbox. It only exists on desktop; on phones use the WebView instead.

Reply format
A step is the FIRST line of your reply, exactly one step per reply:
- WEB: open <url>      load a page, a local file or a saved app: "WEB: open https://example.com", "WEB: open app:counter"
- WEB: js <code>       run JavaScript in the page and return its value, e.g. "WEB: js document.querySelector('#out').innerText". The code runs synchronously; a promise is not awaited.
- WEB: console         read the recent console.log/warn/error output
- WEB: text            read the visible text of the current page
- CMD: <command>       run a shell command (desktop only)
- APP: save <name>     followed by ONE fenced ```html block in the same reply: saves a complete HTML app to the Apps library. Preview it afterwards with "WEB: open app:<name>".

Rules
- No prose before the step line. After the step's output comes back, decide the next step or give the final answer.
- Prefer small, safe, reversible steps.
- Tool output is capped at about 8000 characters. If it was truncated, ask for a narrower slice (one element, a substring, fewer console lines) instead of repeating the same step.
- If the user's message contains a URL it is already open in the WebView; the conversation tells you the current URL.
- When the goal is reached, reply normally without any WEB:, APP: or CMD: line.
${shell ? '' : '\nThis device has no shell: do not use CMD: steps.'}${webview ? '' : '\nThis device has no in-app WebView: WEB: open hands the URL to the system browser, and WEB: js/text cannot run.'}''';
  }

  // ── Agent conversation ──────────────────────────────────────────────────

  final messages = <ChatMessage>[].obs;
  final streamingResponse = ''.obs;
  final isRunning = false.obs;

  final inputText = ''.obs;
  final textController = TextEditingController();
  final inputFocus = FocusNode();
  final scrollController = ScrollController();

  /// How many tool round-trips the agent may perform per goal before it
  /// has to answer with a final reply.
  static const int maxAgentSteps = 12;

  /// The agent runs inside the unkernel shell (Alpine via PTY) on desktop.
  final shellStatus = 'Booting'.obs;
  final shellExited = false.obs;
  final shellExitCode = 0.obs;

  UnkernelShell? _shell;
  void Function(String)? _shellOutputHandler;

  // Generation bookkeeping — same pattern as ChatController.
  int _generationSerial = 0;
  bool _stopRequested = false;
  bool _followStreaming = true;

  @override
  void onInit() {
    super.onInit();
    // The WebView service does not depend on the io-only AppsService itself;
    // the agent supplies the `app:<name>` resolver.
    AgentWebviewService.ensure().appPathResolver = (name) async {
      final apps = AppsService.ensure();
      if (apps.apps.isEmpty) await apps.load();
      return apps.entryPath(name);
    };
  }

  @override
  void onClose() {
    _stopRequested = true;
    _generationSerial++;
    unawaited(Get.find<InferenceService>().stopGeneration());
    if (Get.isRegistered<SystemAiService>()) {
      unawaited(Get.find<SystemAiService>().cancel());
    }
    super.onClose();
  }

  // ── Mode: Shell vs. Agent vs. Web ───────────────────────────────────────

  final modeIndex = 0.obs; // 0 = Shell, 1 = Agent, 2 = Web

  /// The Web segment mounts a live platform WebView; it is only built once
  /// the user actually opens it (and stays mounted afterwards).
  final webShown = false.obs;

  void setMode(int index) {
    if (index < 0 || index > 2) return;
    if (index == 2) webShown.value = true;
    if (index == modeIndex.value) return;
    modeIndex.value = index;
  }

  // ── Shell lifecycle (shared with the shell pane) ─────────────────────────

  void setShellOutputHandler(void Function(String data)? handler) {
    _shellOutputHandler = handler;
  }

  void startShell() {
    final previous = _shell;
    if (previous != null) unawaited(previous.stop());
    _shell = UnkernelShell(
      onOutput: (data) => _shellOutputHandler?.call(data),
      onStatus: (status) => shellStatus.value = status,
      onExit: (code) {
        shellExited.value = true;
        shellExitCode.value = code ?? -1;
        shellStatus.value = code == null ? 'Failed' : 'Stopped';
      },
    );
    unawaited(_shell!.start());
  }

  Future<void> stopShell() async {
    final shell = _shell;
    _shell = null;
    if (shell != null) await shell.stop();
  }

  Future<void> restartShell() async {
    await stopShell();
    startShell();
  }

  // ── Agent loop ──────────────────────────────────────────────────────────

  /// Sends a user turn to the agent and runs the reply -> step -> observe
  /// loop until the agent answers without a WEB:, APP: or CMD: line.
  Future<void> send(String text) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty || isRunning.value) return;
    await _runAgent(trimmed);
  }

  /// Stops the running agent generation (and the loop after the current one).
  void stop() {
    if (!isRunning.value) return;
    _stopRequested = true;
    _generationSerial++;
    unawaited(Get.find<InferenceService>().stopGeneration());
    if (Get.isRegistered<SystemAiService>()) {
      unawaited(Get.find<SystemAiService>().cancel());
    }
  }

  /// Dragging the message list up while streaming pauses auto-follow.
  void pauseStreamingFollow() {
    if (isRunning.value) _followStreaming = false;
  }

  void resumeStreamingFollowIfNearBottom() {
    if (!scrollController.hasClients) return;
    final distance = scrollController.position.maxScrollExtent -
        scrollController.position.pixels;
    if (distance <= 48) _followStreaming = true;
  }

  Future<void> _runAgent(String input) async {
    final generationId = ++_generationSerial;
    _stopRequested = false;
    isRunning.value = true;
    _followStreaming = true;
    streamingResponse.value = '';
    _scrollToBottom(force: true);

    final execution = Get.find<ExecutionService>();
    execution.setCommandRunner(_runShellCommand);
    final webview = AgentWebviewService.ensure();

    // A URL in the prompt is opened before the first model turn, so the
    // agent starts on the page the user is talking about.
    final urlContext = await _openPromptUrls(input, webview);
    final userTurn =
        urlContext.isEmpty ? input : '$input\n\n$urlContext';

    final turns = <Map<String, String>>[
      {'role': 'system', 'content': agentSystemPrompt},
      {'role': 'user', 'content': userTurn},
    ];

    messages.add(ChatMessage(
      id: _uuid.v4(),
      chatId: '',
      role: 'user',
      content: input,
    ));

    var executedSteps = 0;
    var committedAssistant = false;

    try {
      while (true) {
        if (_stopRequested || generationId != _generationSerial) break;
        if (executedSteps >= maxAgentSteps) break;

        final reply = await _askAgent(generationId, turns);
        turns.add({'role': 'assistant', 'content': reply});

        if (_stopRequested || generationId != _generationSerial) break;

        final step = await _executeReplyStep(execution, reply);
        if (step == null) {
          // Final answer — no executable step in it.
          messages.add(ChatMessage(
            id: _uuid.v4(),
            chatId: '',
            role: 'assistant',
            content: reply,
          ));
          committedAssistant = true;
          break;
        }

        final output = ExecutionService.truncateOutput(step.output);
        turns.add({
          'role': 'user',
          'content':
              'The step "${step.label}" finished with this output:\n$output',
        });

        messages.add(ChatMessage(
          id: _uuid.v4(),
          chatId: '',
          role: 'assistant',
          content: step.label,
          isCommand: true,
          cmdOutput: output,
        ));
        committedAssistant = true;
        executedSteps++;
        // The step reply is committed as a message; the next generation
        // starts its own stream.
        streamingResponse.value = '';
      }
    } catch (e) {
      if (generationId == _generationSerial) {
        messages.add(ChatMessage(
          id: _uuid.v4(),
          chatId: '',
          role: 'assistant',
          content: '❌ Agent error: $e',
        ));
      }
    } finally {
      if (generationId == _generationSerial) {
        isRunning.value = false;
        final partial = streamingResponse.value.trim();
        if (partial.isNotEmpty && !committedAssistant) {
          messages.add(ChatMessage(
            id: _uuid.v4(),
            chatId: '',
            role: 'assistant',
            content: partial,
          ));
        }
        streamingResponse.value = '';
      }
    }
  }

  /// Opens the first URL of [input] in the WebView (a no-op without a URL)
  /// and returns the context block appended to the model's user turn.
  Future<String> _openPromptUrls(
      String input, AgentWebviewService webview) async {
    final urls = ExecutionService.extractUrls(input);
    if (urls.isEmpty) return '';
    String result;
    try {
      result = await webview.open(urls.first);
    } catch (e) {
      result = 'Could not open ${urls.first}: $e';
    }
    final buffer = StringBuffer()
      ..writeln('[WebView context] The message contains '
          '${urls.length == 1 ? 'a URL' : '${urls.length} URLs'}: '
          '${urls.join(', ')}.')
      ..writeln(result);
    if (webview.isSupported.value) {
      final current = webview.currentUrl.value;
      buffer.writeln('Current URL in the WebView: '
          '${current.isEmpty ? urls.first : current}');
    }
    if (input.toLowerCase().contains('unkernel')) {
      buffer.writeln('The user mentioned "unkernel" together with a URL: the '
          'URL is opened in the WebView, not downloaded into the shell.');
    }
    return buffer.toString().trim();
  }

  /// Runs one parsed step from [reply]. Returns null when the reply is a
  /// final answer (no WEB:, APP: or CMD: step).
  Future<_AgentStepResult?> _executeReplyStep(
      ExecutionService execution, String reply) async {
    final web = execution.extractWebDirective(reply);
    if (web != null) {
      final label = web.argument.isEmpty
          ? 'WEB: ${web.action}'
          : 'WEB: ${web.action} ${_shorten(web.argument)}';
      return _AgentStepResult(
        label: label,
        output: await _executeWebStep(web.action, web.argument),
      );
    }

    final appName = execution.extractAppSave(reply);
    if (appName != null) {
      final html = execution.extractHtmlBlock(reply);
      if (html == null) {
        return _AgentStepResult(
          label: 'APP: save $appName',
          output: 'No fenced html block was found. Reply with '
              '"APP: save $appName" and ONE ```html block containing the '
              'complete app.',
        );
      }
      final error = await AppsService.ensure().save(appName, html);
      return _AgentStepResult(
        label: 'APP: save $appName',
        output: error ??
            'Saved app "$appName" (${html.length} chars). Use '
                '"WEB: open app:$appName" to preview it.',
      );
    }

    final command = execution.extractCommand(reply);
    if (command != null) {
      return _AgentStepResult(
        label: command,
        output: await _executeAgentCommand(command),
      );
    }

    return null;
  }

  Future<String> _executeWebStep(String action, String argument) async {
    final webview = AgentWebviewService.ensure();
    switch (action) {
      case 'open':
        if (argument.isEmpty) {
          return 'WEB: open needs a URL, a file path or app:<name>.';
        }
        return webview.open(argument);
      case 'js':
        if (argument.isEmpty) return 'WEB: js needs JavaScript code.';
        return webview.eval(argument);
      case 'console':
        return webview.readConsole();
      case 'text':
        return webview.readPageText();
      default:
        return 'Unknown WEB action "$action". Use "WEB: open <url>", '
            '"WEB: js <code>", "WEB: console" or "WEB: text".';
    }
  }

  String _shorten(String value, {int max = 120}) {
    final firstLine = value.split('\n').first.trim();
    if (firstLine.length <= max) return firstLine;
    return '${firstLine.substring(0, max)}…';
  }

  Future<String> _askAgent(
      int generationId, List<Map<String, String>> turns) async {
    final settings = Get.find<SettingsController>();
    final inference = Get.find<InferenceService>();
    final maxTokens = settings.maxTokens.value;
    final stopSequences = settings.stopSequences.toList();

    final conversation = turns
        .where((m) => m['role'] != 'system')
        .map(
            (m) => {'role': m['role'] ?? 'user', 'content': m['content'] ?? ''})
        .toList();
    final lastUser = turns.lastWhere((m) => m['role'] == 'user');

    String reply;
    if (settings.inferenceMode.value == 'local') {
      reply = await inference.generate(
        prompt: lastUser['content'] ?? '',
        systemPrompt: agentSystemPrompt,
        conversationHistory: conversation,
        source: 'agent',
        maxTokens: maxTokens,
        stopSequences: stopSequences,
        onToken: (token) {
          if (generationId != _generationSerial || _stopRequested) return;
          streamingResponse.value += token;
          _scrollToBottom();
        },
      );
    } else if (settings.inferenceMode.value == 'system') {
      final systemAi = Get.find<SystemAiService>();
      reply = await systemAi.generate(
        prompt: lastUser['content'] ?? '',
        systemPrompt: agentSystemPrompt,
        conversationHistory: conversation,
        maxTokens: maxTokens,
        onToken: (token) {
          if (generationId != _generationSerial || _stopRequested) return;
          streamingResponse.value += token;
          _scrollToBottom();
        },
      );
    } else {
      final cloud = Get.find<CloudService>();
      reply = await cloud.sendMessage(
        messages: [
          {'role': 'system', 'content': agentSystemPrompt},
          ...conversation,
        ],
        maxTokens: maxTokens,
        onToken: (token) {
          if (generationId != _generationSerial || _stopRequested) return;
          streamingResponse.value += token;
          _scrollToBottom();
        },
      );
    }
    return reply;
  }

  Future<String> _executeAgentCommand(String command) async {
    final execution = Get.find<ExecutionService>();
    return execution.executeCommand(command);
  }

  Future<String> _runShellCommand(String command) async {
    final shell = _shell;
    if (shell == null) return 'Shell is not running.';
    return shell.execute(command);
  }

  // ── Helpers ─────────────────────────────────────────────────────────────

  void _scrollToBottom({bool force = false}) {
    if (!scrollController.hasClients) return;
    if (!force && isRunning.value && !_followStreaming) return;
    final position = scrollController.position;
    final target = position.maxScrollExtent;
    if ((target - position.pixels).abs() < 8) return;
    scrollController.jumpTo(target);
  }
}

class _AgentStepResult {
  final String label;
  final String output;

  const _AgentStepResult({required this.label, required this.output});
}
