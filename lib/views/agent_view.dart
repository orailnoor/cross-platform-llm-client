import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:get/get.dart';
import 'package:xterm/xterm.dart';

import '../core/haptics.dart';
import '../core/ui.dart';
import '../controllers/agent_controller.dart';
import '../controllers/settings_controller.dart';
import '../services/agent_webview_service.dart';
import '../services/unkernel_shell.dart';
import '../utils/thought_parser.dart';
import '../widgets/chat_bubble.dart';
import '../widgets/thought_disclosure.dart';

/// Agent tab. The top switch chooses Shell (unkernel, desktop), Agent, or
/// Web (the live WebView the agent drives, with its console).
class AgentView extends GetView<AgentController> {
  const AgentView({super.key});

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Obx(() {
      // The shell boots a desktop PTY: on iPad/Android the Shell segment
      // and its pane are not built at all.
      final shellSupported = UnkernelShell.isSupported;
      final segments = <_AgentSegment>[
        if (shellSupported) const _AgentSegment('Shell', 0),
        const _AgentSegment('Agent', 1),
        const _AgentSegment('Web', 2),
      ];
      final mode = controller.modeIndex.value;
      final selected =
          segments.any((segment) => segment.mode == mode) ? mode : segments.first.mode;
      final index = segments.indexWhere((segment) => segment.mode == selected);
      return ColoredBox(
        color: isDark ? Colors.black : Colors.white,
        child: Column(
          children: [
            _AgentHeader(
              segments: segments,
              selected: selected,
              onChanged: controller.setMode,
            ),
            Expanded(
              child: IndexedStack(
                index: index,
                children: [
                  if (shellSupported) const _ShellPane(),
                  const _AgentPane(),
                  // Keep the slot so the index stays valid, but only mount
                  // the platform WebView once it was opened.
                  controller.webShown.value
                      ? const _WebPane()
                      : const SizedBox.shrink(),
                ],
              ),
            ),
          ],
        ),
      );
    });
  }
}

class _AgentSegment {
  final String label;
  final int mode;
  const _AgentSegment(this.label, this.mode);
}

class _AgentHeader extends StatelessWidget {
  final List<_AgentSegment> segments;
  final int selected;
  final ValueChanged<int> onChanged;

  const _AgentHeader(
      {required this.segments, required this.selected, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accent = isDark ? const Color(0xFF0A84FF) : const Color(0xFF007AFF);
    final muted = isDark ? const Color(0xFF8E8E93) : const Color(0xFF8E8E93);
    final track = isDark ? const Color(0xFF1C1C1E) : const Color(0xFFF2F2F7);
    final sep = isDark
        ? Colors.white.withValues(alpha: 0.08)
        : Colors.black.withValues(alpha: 0.08);
    return Material(
      color: isDark ? Colors.black : Colors.white,
      child: SafeArea(
        bottom: false,
        child: Container(
          height: 52,
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: sep, width: 0.5)),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Center(
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: track,
                borderRadius: BorderRadius.circular(9),
              ),
              child: Padding(
                padding: const EdgeInsets.all(2),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final segment in segments)
                      _segment(segment, accent, muted),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _segment(_AgentSegment segment, Color accent, Color muted) {
    final isSelected = selected == segment.mode;
    return Semantics(
      button: true,
      selected: isSelected,
      label: segment.label,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => onChanged(segment.mode),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOut,
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 6),
          decoration: BoxDecoration(
            color: isSelected ? accent : Colors.transparent,
            borderRadius: BorderRadius.circular(7),
          ),
          child: Text(
            segment.label,
            style: GoogleFonts.inter(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: isSelected ? Colors.white : muted,
            ),
          ),
        ),
      ),
    );
  }
}

// ── Terminal theme (shared with the shell pane) ─────────────────────────────

const TerminalTheme _agentTerminalTheme = TerminalTheme(
  cursor: Color(0xFFE8E8E8),
  selection: Color(0xFF264F78),
  foreground: Color(0xFFE8E8E8),
  background: Colors.black,
  black: Color(0xFF000000),
  white: Color(0xFFE5E5E5),
  red: Color(0xFFFF453A),
  green: Color(0xFF30D158),
  yellow: Color(0xFFFFD60A),
  blue: Color(0xFF0A84FF),
  magenta: Color(0xFFBF5AF2),
  cyan: Color(0xFF64D2FF),
  brightBlack: Color(0xFF8E8E93),
  brightWhite: Color(0xFFFFFFFF),
  brightRed: Color(0xFFFF6961),
  brightGreen: Color(0xFF30D158),
  brightYellow: Color(0xFFFFD60A),
  brightBlue: Color(0xFF64B5FF),
  brightMagenta: Color(0xFFD9A6FF),
  brightCyan: Color(0xFF8EE7FF),
  searchHitBackgroundCurrent: Color(0xFFFFD60A),
  searchHitBackground: Color(0xFF3A3A3C),
  searchHitForeground: Color(0xFF000000),
);

// ── Shell pane ────────────────────────────────────────────────────────────

class _ShellPane extends StatefulWidget {
  const _ShellPane();

  @override
  State<_ShellPane> createState() => _ShellPaneState();
}

class _ShellPaneState extends State<_ShellPane> {
  late final Terminal _terminal;
  late final FocusNode _focus;

  @override
  void initState() {
    super.initState();
    final agent = Get.find<AgentController>();
    _terminal = Terminal(maxLines: 5000);
    _focus = FocusNode();
    agent.setShellOutputHandler(_terminal.write);
    // Never boot unkernel on a platform that can't run it (defensive: this
    // pane is only built when UnkernelShell.isSupported).
    if (UnkernelShell.isSupported) agent.startShell();
  }

  @override
  void dispose() {
    Get.find<AgentController>().stopShell();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _restart() async {
    Haptics.selectionClick();
    await Get.find<AgentController>().restartShell();
    if (mounted) _focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final agent = Get.find<AgentController>();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    const muted = Color(0xFF8E8E93);
    final sep = isDark
        ? Colors.white.withValues(alpha: 0.08)
        : Colors.black.withValues(alpha: 0.08);
    final stopped = agent.shellExited.value;
    return ColoredBox(
      color: Colors.black,
      child: Column(
        children: [
          Container(
            height: 28,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              color: const Color(0xFF1C1C1E),
              border: Border(bottom: BorderSide(color: sep, width: 0.5)),
            ),
            child: Row(
              children: [
                Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(
                    color: agent.shellStatus.value == 'Running'
                        ? const Color(0xFF30D158)
                        : stopped
                            ? const Color(0xFFFF453A)
                            : const Color(0xFFFFD60A),
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    agent.shellExited.value
                        ? 'Stopped (${agent.shellExitCode.value == 0 ? 'exit unknown' : 'exit ${agent.shellExitCode.value}'}) · home is /host'
                        : '${agent.shellStatus.value} · home is /host',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: GoogleFonts.inter(fontSize: 11, color: muted),
                  ),
                ),
                Tooltip(
                  message: 'Restart shell',
                  child: InkWell(
                    onTap: _restart,
                    borderRadius: BorderRadius.circular(6),
                    child: const Padding(
                      padding: EdgeInsets.all(4),
                      child: Icon(Icons.refresh_rounded,
                          size: 16, color: Color(0xFF8E8E93)),
                    ),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: TerminalView(
              _terminal,
              focusNode: _focus,
              autofocus: true,
              backgroundOpacity: 1,
              padding: const EdgeInsets.all(8),
              textStyle: const TerminalStyle(
                fontFamily: 'monospace',
                fontSize: 13,
                height: 1.2,
              ),
              theme: _agentTerminalTheme,
            ),
          ),
        ],
      ),
    );
  }
}

// ── Agent pane ────────────────────────────────────────────────────────────

class _AgentPane extends StatelessWidget {
  const _AgentPane();

  @override
  Widget build(BuildContext context) {
    final controller = Get.find<AgentController>();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Column(
      children: [
        Expanded(
            child: _AgentMessageList(controller: controller, isDark: isDark)),
        _AgentComposer(controller: controller, isDark: isDark),
      ],
    );
  }
}

// ── Web pane: the live WebView + console ──────────────────────────────────

class _WebPane extends StatefulWidget {
  const _WebPane();

  @override
  State<_WebPane> createState() => _WebPaneState();
}

class _WebPaneState extends State<_WebPane> {
  late final AgentWebviewService _service;
  late final Worker _urlWorker;
  final _urlController = TextEditingController();

  @override
  void initState() {
    super.initState();
    _service = AgentWebviewService.ensure();
    _urlController.text = _service.currentUrl.value;
    // Follow navigations the agent triggers while the pane is visible.
    _urlWorker = ever(_service.currentUrl, (url) {
      if (url.isNotEmpty && mounted) _urlController.text = url;
    });
  }

  @override
  void dispose() {
    _urlWorker.dispose();
    _urlController.dispose();
    super.dispose();
  }

  Future<void> _open() async {
    final target = _urlController.text.trim();
    if (target.isEmpty) return;
    FocusManager.instance.primaryFocus?.unfocus();
    await _service.open(target);
    if (mounted && _service.currentUrl.value.isNotEmpty) {
      _urlController.text = _service.currentUrl.value;
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
          child: Row(children: [
            Expanded(
              child: TextField(
                controller: _urlController,
                onSubmitted: (_) => _open(),
                keyboardType: TextInputType.url,
                autocorrect: false,
                enableSuggestions: false,
                style: GoogleFonts.inter(fontSize: 13, color: t.text),
                decoration: appInputDecoration(
                  context,
                  hint: 'https://… or app:name',
                  prefix: Icon(Icons.public_rounded, size: 18, color: t.muted),
                ),
              ),
            ),
            const SizedBox(width: 8),
            PillButton(
              label: 'Open',
              primary: true,
              icon: Icons.arrow_forward_rounded,
              onPressed: _open,
            ),
          ]),
        ),
        Obx(() {
          final url = _service.currentUrl.value;
          if (url.isEmpty) return const SizedBox.shrink();
          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
            child: Row(children: [
              Icon(Icons.link_rounded, size: 13, color: t.faint),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  url,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: t.small,
                ),
              ),
            ]),
          );
        }),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(14),
              child: ColoredBox(
                color: Colors.white,
                child: _service.buildView(context),
              ),
            ),
          ),
        ),
        _ConsolePanel(service: _service),
      ],
    );
  }
}

class _ConsolePanel extends StatelessWidget {
  final AgentWebviewService service;

  const _ConsolePanel({required this.service});

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    return SizedBox(
      height: 148,
      child: Column(children: [
        Container(height: 0.5, color: t.hairline),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 6, 0),
          child: Row(children: [
            Icon(Icons.terminal_rounded, size: 14, color: t.muted),
            const SizedBox(width: 6),
            Text('Console', style: t.label),
            const Spacer(),
            IconButton(
              tooltip: 'Clear console',
              visualDensity: VisualDensity.compact,
              onPressed: service.clearConsole,
              icon: Icon(Icons.delete_outline_rounded,
                  size: 18, color: t.muted),
            ),
          ]),
        ),
        Expanded(
          child: Obx(() {
            final lines = service.consoleLines;
            if (lines.isEmpty) {
              return Center(child: Text('No console output yet.', style: t.small));
            }
            return ListView.builder(
              reverse: true,
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              itemCount: lines.length,
              itemBuilder: (_, i) {
                final line = lines[lines.length - 1 - i];
                final isError = line.startsWith('error');
                return Text(
                  line,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: GoogleFonts.firaCode(
                    fontSize: 11,
                    height: 1.35,
                    color: isError ? t.red : t.muted,
                  ),
                );
              },
            );
          }),
        ),
      ]),
    );
  }
}

class _AgentMessageList extends StatelessWidget {
  final AgentController controller;
  final bool isDark;

  const _AgentMessageList({required this.controller, required this.isDark});

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      final messages = controller.messages;
      final streaming = controller.isRunning.value;
      final text = controller.streamingResponse.value;
      final showStream = streaming && text.trim().isNotEmpty;
      if (messages.isEmpty) {
        return _AgentEmptyState(context: context, isDark: isDark);
      }
      return NotificationListener<ScrollUpdateNotification>(
        onNotification: (note) {
          if (note.dragDetails != null && streaming) {
            // Dragging up pauses follow; dragging down resumes.
            if ((note.scrollDelta ?? 0) < 0) {
              controller.pauseStreamingFollow();
            } else {
              controller.resumeStreamingFollowIfNearBottom();
            }
          }
          return false;
        },
        child: ListView.builder(
          controller: controller.scrollController,
          padding: const EdgeInsets.only(top: 8, bottom: 8),
          itemCount: messages.length + (showStream ? 1 : 0),
          itemBuilder: (_, i) {
            if (showStream && i == messages.length) {
              return _AgentStreamBubble(text: text, isDark: isDark);
            }
            return ChatBubble(message: messages[i]);
          },
        ),
      );
    });
  }
}

class _AgentEmptyState extends StatelessWidget {
  final BuildContext context;
  final bool isDark;

  const _AgentEmptyState({required this.context, required this.isDark});

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    return Center(
      child: SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.smart_toy_outlined, size: 36, color: t.faint),
              const SizedBox(height: 14),
              Text(
                'Agent',
                style: GoogleFonts.inter(
                  fontSize: 20,
                  fontWeight: FontWeight.w600,
                  color: isDark ? Colors.white : Colors.black,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                'Describe a goal. The agent can drive the WebView, save apps '
                'and, on desktop, run shell commands.',
                textAlign: TextAlign.center,
                style: GoogleFonts.inter(
                  fontSize: 14,
                  height: 1.4,
                  color: t.muted,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _AgentStreamBubble extends StatelessWidget {
  final String text;
  final bool isDark;

  const _AgentStreamBubble({required this.text, required this.isDark});

  String _cleanStream(String t) => t
      .replaceAll(
          RegExp(r'[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F-\u009F]'), '')
      .replaceAll(RegExp(r'[\u200B-\u200D\uFEFF]'), '')
      .replaceAll('\uFFFD', '')
      .replaceAll('<|endoftext|>', '')
      .replaceAll('<|im_end|>', '')
      .replaceAll('<|end|>', '');

  bool _hasPrintable(String t) {
    for (final r in t.runes) {
      if (r > 32 &&
          r != 0x7F &&
          r != 0x200B &&
          r != 0x200C &&
          r != 0x200D &&
          r != 0xFEFF &&
          r != 0xFFFD) {
        return true;
      }
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final clean = _cleanStream(text).trimLeft();
    final parts = splitThoughtTags(clean);
    final answer = parts.answer.trimLeft();
    final hasText = parts.hasThought || _hasPrintable(answer);
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 10, 20, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (parts.hasThought)
            ThoughtDisclosure(
              thought: parts.thought,
              isThinking: parts.isThinking,
              styleSheet: ChatBubble.answerStyle(context),
            ),
          if (hasText)
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Expanded(
                  child: MarkdownBody(
                    data: answer,
                    selectable: true,
                    styleSheet: ChatBubble.answerStyle(context),
                  ),
                ),
                _BlinkingCursor(color: Theme.of(context).hintColor),
              ],
            ),
        ],
      ),
    );
  }
}

class _AgentComposer extends StatelessWidget {
  final AgentController controller;
  final bool isDark;

  const _AgentComposer({required this.controller, required this.isDark});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
      color: isDark ? Colors.black : Colors.white,
      child: SafeArea(
        top: false,
        child: Container(
          padding: const EdgeInsets.all(5),
          decoration: BoxDecoration(
            color: isDark ? const Color(0xFF141416) : const Color(0xFFF5F5F7),
            borderRadius: BorderRadius.circular(24),
            border: Border.all(
              color: isDark
                  ? Colors.white.withValues(alpha: 0.09)
                  : Colors.black.withValues(alpha: 0.07),
              width: 0.5,
            ),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: Obx(() {
                  final mode =
                      Get.find<SettingsController>().inferenceMode.value;
                  final noModel = mode != 'local' && mode != 'system';
                  return TextField(
                    controller: controller.textController,
                    focusNode: controller.inputFocus,
                    onChanged: (v) => controller.inputText.value = v,
                    onSubmitted: (_) => _send(),
                    textCapitalization: TextCapitalization.sentences,
                    enabled: !noModel,
                    maxLines: 5,
                    minLines: 1,
                    style: GoogleFonts.inter(
                      fontSize: 15,
                      color: isDark ? Colors.white : Colors.black,
                    ),
                    decoration: InputDecoration(
                      hintText: controller.isRunning.value
                          ? 'Agent is working…'
                          : 'Describe a goal or ask the agent…',
                      hintStyle: GoogleFonts.inter(
                        fontSize: 15,
                        color: Theme.of(context).hintColor,
                      ),
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      disabledBorder: InputBorder.none,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      isDense: true,
                      filled: false,
                    ),
                  );
                }),
              ),
              const SizedBox(width: 6),
              Obx(() {
                final running = controller.isRunning.value;
                return GestureDetector(
                  onTap: running ? () => controller.stop() : () => _send(),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 200),
                    curve: Curves.easeInOut,
                    margin: const EdgeInsets.symmetric(vertical: 3),
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      color: running
                          ? isDark
                              ? Colors.white
                              : Colors.black
                          : controller.inputText.value.trim().isNotEmpty
                              ? (isDark
                                  ? const Color(0xFF0A84FF)
                                  : const Color(0xFF007AFF))
                              : Colors.transparent,
                      shape: BoxShape.circle,
                    ),
                    child: AnimatedSwitcher(
                      duration: const Duration(milliseconds: 180),
                      transitionBuilder: (child, anim) =>
                          ScaleTransition(scale: anim, child: child),
                      child: Icon(
                        running
                            ? Icons.stop_rounded
                            : Icons.arrow_upward_rounded,
                        key: ValueKey(running),
                        color: running ||
                                controller.inputText.value.trim().isNotEmpty
                            ? (isDark ? Colors.black : Colors.white)
                            : Theme.of(context).hintColor,
                        size: 20,
                      ),
                    ),
                  ),
                );
              }),
            ],
          ),
        ),
      ),
    );
  }

  void _send() {
    final text = controller.textController.text.trim();
    if (text.isEmpty) return;
    controller.textController.clear();
    controller.inputText.value = '';
    controller.send(text);
  }
}

// ── Blinking cursor ────────────────────────────────────────────────────────

class _BlinkingCursor extends StatefulWidget {
  final Color color;
  const _BlinkingCursor({required this.color});

  @override
  State<_BlinkingCursor> createState() => _BlinkingCursorState();
}

class _BlinkingCursorState extends State<_BlinkingCursor>
    with SingleTickerProviderStateMixin {
  late AnimationController _c;

  @override
  void initState() {
    super.initState();
    _c = AnimationController(
        vsync: this, duration: const Duration(milliseconds: 600))
      ..repeat(reverse: true);
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
        animation: _c,
        builder: (_, __) => Opacity(
            opacity: _c.value,
            child: Container(
                width: 2,
                height: 16,
                margin: const EdgeInsets.only(left: 2, bottom: 2),
                decoration: BoxDecoration(
                    color: widget.color,
                    borderRadius: BorderRadius.circular(1)))));
  }
}
