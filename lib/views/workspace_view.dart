import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:google_fonts/google_fonts.dart';

import '../controllers/chat_controller.dart';
import '../core/haptics.dart';
import '../core/ui.dart';
import '../models/workspace.dart';
import '../services/workspace_service.dart';

/// Bottom sheet: pick the workspace for the open chat, or manage the library.
Future<void> showWorkspaceSheet(BuildContext context) {
  return showAppSheet(
    context,
    title: 'Workspaces',
    subtitle: 'Share files and instructions across chats.',
    builder: (_) => const _WorkspaceSheetBody(),
  );
}

class _WorkspaceSheetBody extends StatelessWidget {
  const _WorkspaceSheetBody();

  String _summary(Workspace w) {
    final files = w.files.length;
    final parts = <String>[
      files == 1 ? '1 file' : '$files files',
      if (w.instructions.trim().isNotEmpty) 'instructions',
    ];
    return parts.join(' · ');
  }

  Future<void> _delete(
      BuildContext context, WorkspaceService service, Workspace w) async {
    final ok = await confirmSheet(
      context,
      title: 'Delete workspace?',
      message:
          '"${w.name}" and its ${w.files.length} file(s) will be removed. Chats stay, but lose the shared context.',
      confirmLabel: 'Delete',
      destructive: true,
    );
    if (!ok) return;
    final chat = Get.find<ChatController>();
    if (chat.currentWorkspaceId.value == w.id) chat.assignWorkspace(null);
    await service.delete(w.id);
  }

  @override
  Widget build(BuildContext context) {
    final service = Get.find<WorkspaceService>();
    final chat = Get.find<ChatController>();
    return Obx(() {
      final workspaces = service.workspaces;
      final current = chat.currentWorkspaceId.value;
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AppGroup(children: [
            AppRow(
              icon: Icons.chat_bubble_outline_rounded,
              title: 'No workspace',
              subtitle: 'Plain chat without shared context',
              selected: current == null,
              onTap: () {
                chat.assignWorkspace(null);
                Navigator.pop(context);
              },
            ),
            for (final w in workspaces)
              AppRow(
                icon: Icons.workspaces_outline,
                title: w.name,
                subtitle: _summary(w),
                selected: current == w.id,
                onTap: () {
                  Haptics.selectionClick();
                  chat.assignWorkspace(w.id);
                  Navigator.pop(context);
                },
                trailing: PopupMenuButton<String>(
                  icon: Icon(Icons.more_horiz_rounded,
                      size: 20, color: AppTokens.of(context).muted),
                  onSelected: (value) async {
                    if (value == 'edit') {
                      await Get.to(
                          () => WorkspaceEditorView(workspaceId: w.id));
                    } else if (value == 'delete') {
                      await _delete(context, service, w);
                    }
                  },
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: 'edit', child: Text('Edit')),
                    PopupMenuItem(value: 'delete', child: Text('Delete')),
                  ],
                ),
              ),
          ]),
          const SizedBox(height: 14),
          PrimaryButton(
            label: 'New workspace',
            icon: Icons.add_rounded,
            onPressed: () async {
              final ws = await service.create();
              await Get.to(() => WorkspaceEditorView(workspaceId: ws.id));
            },
          ),
          const SectionFootnote(
            'Workspace files and instructions are sent with every message in chats assigned to the workspace.',
          ),
        ],
      );
    });
  }
}

/// Full-page editor for one workspace: name, instructions and files.
class WorkspaceEditorView extends StatefulWidget {
  final String workspaceId;

  const WorkspaceEditorView({super.key, required this.workspaceId});

  @override
  State<WorkspaceEditorView> createState() => _WorkspaceEditorViewState();
}

class _WorkspaceEditorViewState extends State<WorkspaceEditorView> {
  final _name = TextEditingController();
  final _instructions = TextEditingController();

  WorkspaceService get _service => Get.find<WorkspaceService>();
  Workspace? get _workspace => _service.byId(widget.workspaceId);

  @override
  void initState() {
    super.initState();
    final ws = _workspace;
    _name.text = ws?.name ?? '';
    _instructions.text = ws?.instructions ?? '';
  }

  @override
  void dispose() {
    _name.dispose();
    _instructions.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final ws = _workspace;
    if (ws == null) return;
    await _service.save(ws.copyWith(
      name: _name.text.trim().isEmpty ? 'Workspace' : _name.text.trim(),
      instructions: _instructions.text.trim(),
    ));
  }

  Future<void> _addFiles() async {
    if (_workspace == null) return;
    await _save();
    final added = await _service.pickAndAddFiles(_workspace!);
    if (!mounted || added == 0) return;
    showToast(
      'Files added',
      '$added file(s) are now part of the workspace.',
      tone: ToastTone.success,
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    return Scaffold(
      backgroundColor: t.bg,
      appBar: appScreenBar(
        context,
        title: 'Workspace',
        showBack: true,
        actions: [
          TextButton(
            onPressed: () async {
              await _save();
              Get.back();
            },
            child: Text('Done',
                style: GoogleFonts.inter(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: t.accent)),
          ),
        ],
      ),
      body: ListView(
        padding: kPagePadding,
        children: [
          AppField(
            label: 'Name',
            child: TextField(
              controller: _name,
              decoration: appInputDecoration(context, hint: 'Workspace name'),
              style: GoogleFonts.inter(fontSize: 15, color: t.text),
            ),
          ),
          const SizedBox(height: 16),
          AppField(
            label: 'Instructions',
            helper: 'Context the model should keep in mind for every chat '
                'in this workspace.',
            child: TextField(
              controller: _instructions,
              maxLines: 6,
              minLines: 3,
              decoration: appInputDecoration(
                context,
                hint: 'e.g. You are reviewing our Flutter app. '
                    'Prefer concise answers and cite file names.',
              ),
              style: GoogleFonts.inter(fontSize: 15, color: t.text),
            ),
          ),
          const SectionHeader('Files'),
          Obx(() {
            final ws = _workspace;
            if (ws == null) {
              return const AppNotice('This workspace no longer exists.');
            }
            return AppGroup(children: [
              for (final file in ws.files)
                AppRow(
                  icon: Icons.description_outlined,
                  title: file.name,
                  subtitle:
                      '${file.extension.toUpperCase()} · ${file.content.length} chars',
                  trailing: IconButton(
                    tooltip: 'Remove',
                    icon: Icon(Icons.close_rounded,
                        size: 18, color: t.muted),
                    onPressed: () => _service.removeFile(ws, file.id),
                  ),
                ),
              AppRow(
                icon: Icons.add_rounded,
                title: _service.isImporting.value
                    ? 'Importing…'
                    : 'Add files',
                subtitle: 'PDF, DOCX, text and code files',
                onTap: _service.isImporting.value ? null : _addFiles,
              ),
            ]);
          }),
          const SectionFootnote(
            'File text is capped per file and in total so it fits the '
            'model context. Images can still be attached per message.',
          ),
          const SizedBox(height: 28),
          TextButton.icon(
            onPressed: () async {
              final ws = _workspace;
              if (ws == null) return;
              final ok = await confirmSheet(
                context,
                title: 'Delete workspace?',
                message: 'The workspace and its files will be removed.',
                confirmLabel: 'Delete',
                destructive: true,
              );
              if (!ok) return;
              final chat = Get.find<ChatController>();
              if (chat.currentWorkspaceId.value == ws.id) {
                chat.assignWorkspace(null);
              }
              await _service.delete(ws.id);
              Get.back();
            },
            icon: Icon(Icons.delete_outline_rounded, size: 18, color: t.red),
            label: Text('Delete workspace',
                style: GoogleFonts.inter(
                    fontSize: 14, fontWeight: FontWeight.w500, color: t.red)),
          ),
        ],
      ),
    );
  }
}
