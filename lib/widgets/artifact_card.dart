import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';

import '../core/haptics.dart';
import '../core/ui.dart';
import '../services/apps_service.dart';
import '../utils/artifact_parser.dart';
import 'js_sandbox/agent_webview.dart';
import 'js_sandbox/js_sandbox.dart';
import 'js_sandbox/sandbox_document.dart';

/// An assistant code block that the client can execute: the generated
/// HTML/JS runs sandboxed right inside the chat bubble.
class ArtifactCard extends StatefulWidget {
  final Artifact artifact;
  final String messageId;

  const ArtifactCard({
    super.key,
    required this.artifact,
    required this.messageId,
  });

  @override
  State<ArtifactCard> createState() => _ArtifactCardState();
}

class _ArtifactCardState extends State<ArtifactCard> {
  bool _showCode = false;
  bool _hasRun = false;
  int _runId = 0;
  final List<String> _console = <String>[];

  String get _sandboxId => '${widget.messageId}-$_runId';

  String get _html => buildSandboxDocument(
        code: widget.artifact.code,
        language: widget.artifact.language,
        sandboxId: _sandboxId,
      );

  void _run() {
    Haptics.selectionClick();
    setState(() {
      _hasRun = true;
      _runId++;
      _console.clear();
    });
  }

  void _toggleCode() {
    Haptics.selectionClick();
    setState(() => _showCode = !_showCode);
  }

  void _openInWebview() {
    Haptics.selectionClick();
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => _ArtifactWebviewPage(
        html: _html,
        title: 'Artifact WebView',
      ),
    ));
  }

  Future<void> _saveAsApp() async {
    Haptics.selectionClick();
    final nameController = TextEditingController(
      text: 'artifact-${DateTime.now().millisecondsSinceEpoch % 100000}',
    );
    final name = await showAppSheet<String>(
      context,
      title: 'Save as app',
      subtitle: 'The artifact is stored in the Apps tab as an HTML app.',
      builder: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: nameController,
            autofocus: true,
            onSubmitted: (value) => Navigator.pop(ctx, value),
            decoration: appInputDecoration(ctx, hint: 'App name'),
          ),
          const SizedBox(height: 16),
          PrimaryButton(
            label: 'Save',
            onPressed: () => Navigator.pop(ctx, nameController.text),
          ),
        ],
      ),
    );
    nameController.dispose();
    if (name == null || name.trim().isEmpty) return;
    final error = await AppsService.ensure().save(name, _html);
    if (error == null) {
      showToast('App saved',
          '"${AppsService.normalizeName(name)}" is now in the Apps tab.',
          tone: ToastTone.success);
    } else {
      showToast('Could not save app', error, tone: ToastTone.error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    final lang = widget.artifact.language;
    final label = lang == 'js'
        ? 'JavaScript'
        : lang == 'svg'
            ? 'SVG'
            : 'HTML';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Material(
        color: t.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: t.hairline, width: 0.5),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
              child: Row(children: [
                Icon(Icons.auto_awesome_rounded, size: 15, color: t.accent),
                const SizedBox(width: 6),
                Text('$label artifact',
                    style: GoogleFonts.inter(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: t.muted)),
                const Spacer(),
                _IconAction(
                  icon: _showCode
                      ? Icons.visibility_rounded
                      : Icons.code_rounded,
                  tooltip: _showCode ? 'Preview' : 'Code',
                  onTap: _toggleCode,
                ),
                _IconAction(
                  icon:
                      _hasRun ? Icons.refresh_rounded : Icons.play_arrow_rounded,
                  tooltip: _hasRun ? 'Run again' : 'Run',
                  onTap: _run,
                ),
                _IconAction(
                  icon: Icons.open_in_new_rounded,
                  tooltip: 'Open in WebView',
                  onTap: _openInWebview,
                ),
                _IconAction(
                  icon: Icons.save_alt_rounded,
                  tooltip: 'Save as app',
                  onTap: _saveAsApp,
                ),
              ]),
            ),
            Container(height: 0.5, color: t.hairline),
            if (_showCode)
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 260),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(12),
                  child: SelectableText(
                    widget.artifact.code,
                    style: GoogleFonts.firaCode(
                        fontSize: 12, height: 1.45, color: t.text),
                  ),
                ),
              )
            else if (_hasRun)
              SizedBox(
                height: 320,
                child: JsSandbox(
                  key: ValueKey(_runId),
                  html: _html,
                  sandboxId: _sandboxId,
                  onConsole: (line) {
                    if (!mounted) return;
                    setState(() {
                      _console.add(line);
                      if (_console.length > 20) _console.removeAt(0);
                    });
                  },
                ),
              )
            else
              _RunPlaceholder(onTap: _run, accent: t.accent, muted: t.muted),
            if (_console.isNotEmpty && !_showCode) ...[
              Container(height: 0.5, color: t.hairline),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final line in _console.skip(
                        _console.length > 5 ? _console.length - 5 : 0))
                      Text(
                        line,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: GoogleFonts.firaCode(
                          fontSize: 11,
                          height: 1.4,
                          color: line.startsWith('error') ? t.red : t.muted,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _IconAction extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  const _IconAction({
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkResponse(
        onTap: onTap,
        radius: 18,
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: Icon(icon, size: 18, color: AppTokens.of(context).muted),
        ),
      ),
    );
  }
}

/// Full-screen WebView preview of an artifact, independent from the agent's
/// WebView so both can be mounted at the same time.
class _ArtifactWebviewPage extends StatefulWidget {
  final String html;
  final String title;

  const _ArtifactWebviewPage({required this.html, required this.title});

  @override
  State<_ArtifactWebviewPage> createState() => _ArtifactWebviewPageState();
}

class _ArtifactWebviewPageState extends State<_ArtifactWebviewPage> {
  late final AgentWebviewHandle _handle;

  @override
  void initState() {
    super.initState();
    _handle = createAgentWebviewHandle(
      onConsole: (_) {},
      onUrlChanged: (_) {},
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _handle.openHtml(widget.html);
    });
  }

  @override
  void dispose() {
    _handle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    return Scaffold(
      backgroundColor: t.bg,
      appBar: appScreenBar(context, title: widget.title, showBack: true),
      body: _handle.isSupported
          ? Padding(
              padding: const EdgeInsets.all(12),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(14),
                child: ColoredBox(
                  color: Colors.white,
                  child: _handle.buildView(context),
                ),
              ),
            )
          : Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  'The in-app WebView is not available on this platform. '
                  'Save the artifact as an app and open it in your browser.',
                  textAlign: TextAlign.center,
                  style: t.caption,
                ),
              ),
            ),
    );
  }
}

class _RunPlaceholder extends StatelessWidget {
  final VoidCallback onTap;
  final Color accent;
  final Color muted;

  const _RunPlaceholder({
    required this.onTap,
    required this.accent,
    required this.muted,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: SizedBox(
        height: 112,
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: 0.12),
                  shape: BoxShape.circle,
                ),
                child: Icon(Icons.play_arrow_rounded, color: accent),
              ),
              const SizedBox(height: 8),
              Text('Run artifact',
                  style: GoogleFonts.inter(fontSize: 13, color: muted)),
            ],
          ),
        ),
      ),
    );
  }
}
