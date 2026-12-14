import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:google_fonts/google_fonts.dart';

import '../controllers/apps_controller.dart';
import '../core/ui.dart';
import '../services/apps_service.dart';
import '../widgets/js_sandbox/agent_webview.dart';

/// Apps tab: lists the saved HTML apps, previews one in a WebView and lets
/// the user edit its HTML.
class AppsView extends StatefulWidget {
  const AppsView({super.key});

  @override
  State<AppsView> createState() => _AppsViewState();
}

class _AppsViewState extends State<AppsView> {
  late final AppsController _controller;
  AgentWebviewHandle? _preview;
  String? _requestedPreview;

  @override
  void initState() {
    super.initState();
    _controller = Get.isRegistered<AppsController>()
        ? Get.find<AppsController>()
        : Get.put(AppsController());
  }

  @override
  void dispose() {
    _preview?.dispose();
    super.dispose();
  }

  AgentWebviewHandle _ensurePreview() {
    final existing = _preview;
    if (existing != null) return existing;
    final created = createAgentWebviewHandle(
      onConsole: (_) {},
      onUrlChanged: (_) {},
    );
    _preview = created;
    return created;
  }

  Future<void> _select(AppEntry app) async {
    await _controller.select(app);
    if (mounted) setState(() {});
  }

  Future<String?> _askName({required String title, String initial = ''}) async {
    final text = TextEditingController(text: initial);
    final result = await showAppSheet<String>(
      context,
      title: title,
      subtitle: 'Letters, digits, spaces, "-", "_" and "." are allowed.',
      builder: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: text,
            autofocus: true,
            textInputAction: TextInputAction.done,
            onSubmitted: (value) => Navigator.pop(ctx, value),
            decoration: appInputDecoration(ctx, hint: 'App name'),
          ),
          const SizedBox(height: 16),
          PrimaryButton(
            label: 'Continue',
            onPressed: () => Navigator.pop(ctx, text.text),
          ),
        ],
      ),
    );
    text.dispose();
    return result;
  }

  Future<void> _createApp() async {
    final name = await _askName(title: 'New app');
    if (name == null || name.trim().isEmpty) return;
    await _controller.createApp(name);
  }

  Future<void> _rename(AppEntry app) async {
    final name = await _askName(title: 'Rename app', initial: app.name);
    if (name == null || name.trim().isEmpty) return;
    await _controller.renameCurrent(name);
  }

  Future<void> _delete(AppEntry app) async {
    final ok = await confirmSheet(
      context,
      title: 'Delete "${app.name}"?',
      message: 'The saved HTML file is removed from this device.',
      confirmLabel: 'Delete',
      destructive: true,
    );
    if (ok) await _controller.deleteCurrent();
  }

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    return Scaffold(
      backgroundColor: t.bg,
      appBar: appScreenBar(
        context,
        title: 'Apps',
        actions: [
          AppBarIcon(
            icon: Icons.add_rounded,
            tooltip: 'New app',
            onPressed: _createApp,
          ),
        ],
      ),
      body: Obx(() {
        final apps = _controller.service.apps;
        if (apps.isEmpty) {
          if (_controller.service.isLoading.value) {
            return const Center(child: CircularProgressIndicator());
          }
          return EmptyState(
            icon: Icons.widgets_outlined,
            title: 'No apps yet',
            message:
                'Create an app here, or ask the agent to build one. Apps are '
                'plain HTML files stored on this device.',
            action: PrimaryButton(
              label: 'Create app',
              icon: Icons.add_rounded,
              onPressed: _createApp,
              expand: false,
            ),
          );
        }
        final current = _controller.current;
        if (current == null) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              AppChips<String>(
                items: [for (final app in apps) (app.name, app.name)],
                selected: current.name,
                onSelected: (name) {
                  final app = _controller.service.byName(name);
                  if (app != null) _select(app);
                },
              ),
              const SizedBox(height: 10),
              Row(children: [
                Expanded(
                  child: Text(
                    current.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: t.bodyStrong,
                  ),
                ),
                PillButton(
                  label: 'Rename',
                  icon: Icons.edit_outlined,
                  onPressed: () => _rename(current),
                ),
                const SizedBox(width: 8),
                PillButton(
                  label: 'Delete',
                  icon: Icons.delete_outline_rounded,
                  destructive: true,
                  onPressed: () => _delete(current),
                ),
              ]),
              const SizedBox(height: 10),
              AppSegmented<bool>(
                items: const [(false, 'Preview'), (true, 'Code')],
                selected: _controller.codeMode.value,
                onChanged: (code) {
                  _controller.codeMode.value = code;
                  if (code && _controller.loadedDraftName != current.name) {
                    _controller.loadDraft(current);
                  }
                },
              ),
              const SizedBox(height: 10),
              Expanded(
                // Both stay mounted: the WebView keeps its page while the
                // code editor is open.
                child: IndexedStack(
                  index: _controller.codeMode.value ? 1 : 0,
                  children: [
                    _buildPreview(context, current),
                    _buildEditor(context),
                  ],
                ),
              ),
            ],
          ),
        );
      }),
    );
  }

  Widget _buildPreview(BuildContext context, AppEntry app) {
    final handle = _ensurePreview();
    if (handle.isSupported && _requestedPreview != app.entryPath) {
      _requestedPreview = app.entryPath;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) handle.open(app.entryPath);
      });
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(14),
            child: ColoredBox(
              color: Colors.white,
              child: handle.buildView(context),
            ),
          ),
        ),
        if (!handle.isSupported) ...[
          const SizedBox(height: 8),
          const AppNotice(
            'No in-app WebView on this platform, so the preview cannot render '
            'here. You can still edit the HTML.',
          ),
          TextButton(
            onPressed: () => handle.open(app.entryPath),
            child: const Text('Open in browser'),
          ),
        ],
      ],
    );
  }

  Widget _buildEditor(BuildContext context) {
    final t = AppTokens.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: Container(
            decoration: BoxDecoration(
              color: t.surface,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: t.hairline, width: 0.5),
            ),
            padding: const EdgeInsets.all(10),
            child: TextField(
              controller: _controller.editorController,
              focusNode: _controller.editorFocus,
              expands: true,
              maxLines: null,
              minLines: null,
              textAlignVertical: TextAlignVertical.top,
              autocorrect: false,
              enableSuggestions: false,
              keyboardType: TextInputType.multiline,
              style: GoogleFonts.firaCode(
                fontSize: 12.5,
                height: 1.45,
                color: t.text,
              ),
              decoration: const InputDecoration(
                border: InputBorder.none,
                isDense: true,
                hintText: '<!doctype html>…',
              ),
            ),
          ),
        ),
        const SizedBox(height: 10),
        PrimaryButton(
          label: 'Save app',
          icon: Icons.save_outlined,
          onPressed: () async {
            await _controller.saveDraft();
            // Force the preview to reload the edited page next time.
            _requestedPreview = null;
            if (mounted) setState(() {});
          },
        ),
      ],
    );
  }
}
