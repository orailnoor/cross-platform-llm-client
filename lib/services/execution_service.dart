import 'package:get/get.dart';

import '../core/constants.dart';

/// Parses LLM output for CMD: tags and executes commands.
class ExecutionService extends GetxService {
  Future<String> Function(String command)? _commandRunner;

  /// Registers the executor used for CMD: steps — e.g. the unkernel shell
  /// that turns the agent's command into a real terminal session.
  void setCommandRunner(Future<String> Function(String command)? runner) {
    _commandRunner = runner;
  }

  /// Parse raw LLM output. Returns a result map:
  /// { 'type': 'cmd'|'msg', 'display': String, 'cmdResult': String? }
  Future<Map<String, String>> processOutput(String rawOutput) async {
    final command = extractCommand(rawOutput);

    if (command != null) {
      final result = await executeCommand(command);
      return {
        'type': 'cmd',
        'display': '⚡ Executed: `$command`',
        'cmdResult': result,
      };
    }

    // Otherwise treat as MSG:
    String display = rawOutput.trim();
    if (display.startsWith('MSG:')) {
      display = display.substring(4).trim();
    }

    return {
      'type': 'msg',
      'display': display,
    };
  }

  /// Returns the validated command when the reply starts with `CMD: `, else
  /// null (plain answers / MSG: style replies carry no executable step).
  String? extractCommand(String rawOutput) {
    final trimmed = rawOutput.trim();
    if (trimmed.isEmpty) return null;

    // Extract ONLY the first line for CMD: detection.
    // The model must output CMD: as the very first thing on the first line.
    final firstLine = trimmed.split('\n').first.trim();

    // Strict match: first line must be EXACTLY "CMD: <command>" with nothing else
    final cmdMatch = RegExp(r'^CMD:\s*(.+)$').firstMatch(firstLine);
    if (cmdMatch == null) return null;

    final command = cmdMatch.group(1)!.trim();
    if (command.isEmpty) return null;
    if (!_isValidCommand(command)) return null;

    return command;
  }

  /// Parses a `WEB:` step from the first line of a reply.
  ///
  /// Returns the action (`open`, `js`, `console`, `text`, …) and its
  /// argument. For `js` everything after the prefix is kept, so multi-line
  /// JavaScript survives; `open` keeps the whole argument (app names may
  /// contain spaces) and the other actions only need their first token.
  ({String action, String argument})? extractWebDirective(String rawOutput) {
    final trimmed = rawOutput.trim();
    if (trimmed.isEmpty) return null;

    final firstLine = trimmed.split('\n').first.trim();
    final match = RegExp(r'^WEB:\s*(\S+)(?:\s+([\s\S]*))?$').firstMatch(firstLine);
    if (match == null) return null;

    final action = match.group(1)!.toLowerCase();
    var argument = (match.group(2) ?? '').trim();
    if (action == 'js') {
      final prefix =
          RegExp(r'^WEB:\s*js\b', caseSensitive: false).firstMatch(trimmed);
      if (prefix != null) {
        argument = _extractJsCode(trimmed.substring(prefix.end).trim());
      }
    } else if (action == 'open') {
      // Keep the whole argument: app names may contain spaces
      // ("WEB: open app:My App"); URLs never do.
      argument = _stripWrappingQuotes(argument);
    } else {
      argument = argument.split(RegExp(r'\s+')).firstWhere(
            (part) => part.isNotEmpty,
            orElse: () => '',
          );
    }
    return (action: action, argument: argument);
  }

  /// App name from a first line `APP: save <name>`, else null.
  String? extractAppSave(String rawOutput) {
    final trimmed = rawOutput.trim();
    if (trimmed.isEmpty) return null;
    final firstLine = trimmed.split('\n').first.trim();
    final match = RegExp(r'^APP:\s*save\s+(.+)$', caseSensitive: false)
        .firstMatch(firstLine);
    final name = _stripWrappingQuotes(match?.group(1)?.trim() ?? '');
    return name.isEmpty ? null : name;
  }

  /// First fenced code block in a reply, preferring an `html`-tagged one.
  /// Used for `APP: save <name>` followed by the app's HTML document.
  String? extractHtmlBlock(String rawOutput) {
    final htmlFence =
        RegExp(r'```html[ \t]*\r?\n?([\s\S]*?)```', caseSensitive: false)
            .firstMatch(rawOutput);
    final match = htmlFence ??
        RegExp(r'```[ \t]*\r?\n([\s\S]*?)```').firstMatch(rawOutput);
    final code = match?.group(1)?.trim() ?? '';
    return code.isEmpty ? null : code;
  }

  static String _stripWrappingQuotes(String value) {
    if (value.length < 2) return value;
    const pairs = {'"': '"', "'": "'", '`': '`', '<': '>'};
    final first = value[0];
    final closer = pairs[first];
    if (closer != null && value.endsWith(closer)) {
      return value.substring(1, value.length - 1).trim();
    }
    return value;
  }

  /// Models often wrap JS in a markdown fence even after `WEB: js`. A fenced
  /// block contributes exactly its body; an unfenced answer stops at the
  /// first blank line or the next directive, so trailing prose is never
  /// executed as code.
  static String _extractJsCode(String code) {
    final trimmed = code.trim();
    final fenced = RegExp(r'^```[^\r\n]*\r?\n([\s\S]*?)(?:\r?\n[ \t]*```|$)')
        .firstMatch(trimmed);
    if (fenced != null) {
      var body = fenced.group(1)!.trim();
      if (body.endsWith('```')) {
        body = body.substring(0, body.length - 3).trim();
      }
      return body;
    }
    // One-line fence: ```code```
    final inline = RegExp(r'^```([\s\S]*?)```$').firstMatch(trimmed);
    if (inline != null) return inline.group(1)!.trim();
    final body = <String>[];
    for (final line in trimmed.split('\n')) {
      final text = line.trim();
      if (text.isEmpty) break;
      if (_directivePattern.hasMatch(text)) break;
      body.add(line);
    }
    return body.join('\n').trim();
  }

  static final RegExp _directivePattern =
      RegExp(r'^(CMD|WEB|APP|MSG):', caseSensitive: false);

  static final RegExp _urlPattern = RegExp(r'https?://[^\s<>"\)\]]+');

  /// Every unique http(s) URL mentioned in [text], in order of appearance.
  /// Trailing sentence punctuation is stripped.
  static List<String> extractUrls(String text) {
    final urls = <String>[];
    for (final match in _urlPattern.allMatches(text)) {
      var url = match.group(0)!.trim();
      url = url.replaceFirst(RegExp(r'[.,;:!?]+$'), '');
      if (url.isNotEmpty && !urls.contains(url)) urls.add(url);
    }
    return urls;
  }

  /// Caps a tool output so a huge page or command log cannot swallow the
  /// conversation context. The cut is marked explicitly for the model.
  static String truncateOutput(
    String output, {
    int max = AppConstants.agentMaxToolOutputChars,
  }) {
    if (output.length <= max) return output;
    var cut = max;
    // Never split a UTF-16 surrogate pair (emoji, rare CJK): back off one
    // code unit so the text stays valid.
    if (cut > 0 && _isHighSurrogate(output.codeUnitAt(cut - 1))) cut--;
    final omitted = output.length - cut;
    return '${output.substring(0, cut)}\n\n'
        '[... output truncated: $omitted more characters ...]';
  }

  static bool _isHighSurrogate(int codeUnit) =>
      codeUnit >= 0xD800 && codeUnit <= 0xDBFF;

  /// Validate that a command looks like a real shell command,
  /// not hallucinated garbage from the model.
  bool _isValidCommand(String cmd) {
    if (cmd.isEmpty) return false;
    // Must not contain markdown, code blocks, or multiple lines
    if (cmd.contains('```') || cmd.contains('"""')) return false;
    // Must start with a known command prefix or look like a shell command
    final validPrefixes = [
      'am ',
      'pm ',
      'svc ',
      'cmd ',
      'input ',
      'settings ',
      'monkey ',
      'screencap ',
      'dumpsys ',
      'getprop ',
      'setprop ',
      'wm ',
      'content ',
      'bmgr ',
      'appops ',
      'service ',
      'kill ',
      'ps ',
      'ls ',
      'cat ',
      'echo ',
      'rm ',
      'cp ',
      'mv ',
      'chmod ',
      'chown ',
      'mkdir ',
      'touch ',
      'grep ',
      'find ',
      'reboot',
      'logcat',
      'top',
      'df ',
      'mount ',
    ];
    final lower = cmd.toLowerCase();
    return validPrefixes.any((p) => lower.startsWith(p));
  }

  /// Directly execute a command string (for task steps / the agent loop).
  /// Uses the registered runner; without one execution is unavailable.
  Future<String> executeCommand(String command) async {
    final runner = _commandRunner;
    if (runner == null) {
      return 'Command execution is not available. Command: $command';
    }
    try {
      return await runner(command);
    } catch (e) {
      return 'Command failed: $e';
    }
  }
}
