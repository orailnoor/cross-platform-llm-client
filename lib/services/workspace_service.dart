import 'package:file_picker/file_picker.dart';
import 'package:get/get.dart';
import '../models/workspace.dart';
import 'app_log_service.dart';
import 'document_extractor_service.dart';
import 'hive_service.dart';

/// Owns the workspace library: shared instructions + files that any chat can
/// carry along. Persisted in Hive; every change is written through.
class WorkspaceService extends GetxService {
  final HiveService _hive = Get.find<HiveService>();

  final workspaces = <Workspace>[].obs;
  final isImporting = false.obs;

  /// Extensions a workspace can hold: anything we can turn into text.
  static const supportedExtensions = [
    'pdf',
    'docx',
    'txt',
    'md',
    'json',
    'csv',
    'log',
    'yaml',
    'yml',
    'xml',
    'dart',
    'kt',
    'java',
    'js',
    'ts',
    'py',
  ];

  /// Per-file cap so one huge document can't swallow the whole context.
  static const int maxFileChars = 20000;

  /// Total cap for the workspace block injected into a prompt.
  static const int maxContextChars = 24000;

  @override
  void onInit() {
    super.onInit();
    load();
  }

  void load() {
    try {
      workspaces.value = _hive
          .getAllWorkspaces()
          .map(Workspace.fromMap)
          .where((w) => w.id.isNotEmpty)
          .toList()
        ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    } catch (_) {
      // Hive may not be ready (e.g. init timed out on a broken filesystem).
      workspaces.value = [];
    }
  }

  Workspace? byId(String? id) {
    if (id == null || id.isEmpty) return null;
    for (final w in workspaces) {
      if (w.id == id) return w;
    }
    return null;
  }

  Future<Workspace> create({String name = 'New workspace'}) async {
    final ws = Workspace.create(name);
    await save(ws);
    return ws;
  }

  Future<void> save(Workspace workspace) async {
    final ws = workspace.copyWith();
    await _hive.saveWorkspace(ws.id, ws.toMap());
    final idx = workspaces.indexWhere((w) => w.id == ws.id);
    if (idx >= 0) {
      workspaces[idx] = ws;
    } else {
      workspaces.insert(0, ws);
    }
    workspaces.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
  }

  Future<void> delete(String id) async {
    await _hive.deleteWorkspace(id);
    workspaces.removeWhere((w) => w.id == id);
  }

  /// Opens the file picker and adds every supported file to [workspace].
  /// Returns how many files were added.
  Future<int> pickAndAddFiles(Workspace workspace) async {
    if (isImporting.value) return 0;
    isImporting.value = true;
    try {
      final result = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: supportedExtensions,
        allowMultiple: true,
        withData: true,
      );
      if (result == null || result.files.isEmpty) return 0;

      final files = List<WorkspaceFile>.of(workspace.files);
      var added = 0;
      for (final picked in result.files) {
        final ext = picked.extension?.toLowerCase() ?? '';
        if (!supportedExtensions.contains(ext)) continue;
        final bytes = picked.bytes;
        if (bytes == null) continue;
        try {
          final text = await DocumentExtractorService.extractTextFromBytes(
            bytes,
            ext,
          );
          final content = text.length > maxFileChars
              ? '${text.substring(0, maxFileChars)}\n\n'
                  '[File truncated to fit the workspace context]'
              : text;
          files.removeWhere((f) => f.name == picked.name);
          files.add(WorkspaceFile.create(
            name: picked.name,
            extension: ext,
            size: picked.size > 0 ? picked.size : bytes.length,
            content: content,
            path: picked.path,
          ));
          added++;
        } catch (e) {
          Get.find<AppLogService>().warning(
            'Workspace file extraction failed: ${picked.name}',
            details: e,
          );
        }
      }
      if (added > 0) {
        await save(workspace.copyWith(files: files));
      }
      return added;
    } finally {
      isImporting.value = false;
    }
  }

  Future<void> removeFile(Workspace workspace, String fileId) async {
    final files =
        workspace.files.where((f) => f.id != fileId).toList(growable: false);
    await save(workspace.copyWith(files: files));
  }

  /// Prompt block with the workspace instructions and file contents.
  String contextBlock(Workspace workspace, {int maxChars = maxContextChars}) {
    final buffer = StringBuffer();
    buffer.writeln('## Workspace: ${workspace.name}');
    final instructions = workspace.instructions.trim();
    if (instructions.isNotEmpty) {
      buffer.writeln('Workspace instructions:');
      buffer.writeln(instructions);
    }
    if (workspace.files.isNotEmpty) {
      buffer.writeln();
      buffer.writeln('Shared workspace files:');
      for (final file in workspace.files) {
        final remaining = maxChars - buffer.length;
        if (remaining <= 200) {
          buffer.writeln('\n[Workspace context truncated]');
          break;
        }
        final truncated = file.content.length > remaining;
        final content = truncated
            ? file.content.substring(0, remaining)
            : file.content;
        buffer.writeln('\n### ${file.name}');
        buffer.writeln('```${file.extension}');
        buffer.writeln(content);
        buffer.writeln('```');
        if (truncated) {
          buffer.writeln('\n[Workspace context truncated]');
          break;
        }
      }
    }
    return buffer.toString().trim();
  }
}
