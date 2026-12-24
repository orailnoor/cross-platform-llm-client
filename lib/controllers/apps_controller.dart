import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

import '../core/ui.dart';
import '../services/apps_service.dart';

/// Drives the Apps tab: selection, the HTML editor and CRUD against
/// [AppsService].
class AppsController extends GetxController {
  final AppsService service = AppsService.ensure();

  /// Explicitly selected app. Null means "the first app in the list".
  final selected = Rxn<AppEntry>();
  final codeMode = false.obs;

  final editorController = TextEditingController();
  final editorFocus = FocusNode();

  /// The app whose HTML the editor currently holds (null: nothing loaded).
  /// Entering code mode only reloads from disk when this is not the selected
  /// app, so unsaved edits survive a Preview/Code toggle.
  String? loadedDraftName;

  int _draftLoad = 0;

  @override
  void onInit() {
    super.onInit();
    service.load();
  }

  @override
  void onClose() {
    editorController.dispose();
    editorFocus.dispose();
    super.onClose();
  }

  /// The app the UI acts on: the selection, or the newest app.
  AppEntry? get current {
    final entry = selected.value;
    if (entry != null) return service.byName(entry.name) ?? entry;
    return service.apps.isEmpty ? null : service.apps.first;
  }

  Future<void> select(AppEntry app) async {
    final entry = service.byName(app.name) ?? app;
    selected.value = entry;
    codeMode.value = false;
    await loadDraft(entry);
  }

  Future<void> loadDraft(AppEntry app) async {
    final request = ++_draftLoad;
    final html = await service.read(app.name) ?? '';
    // A slower read for an older selection must not overwrite a newer one.
    if (request != _draftLoad) return;
    loadedDraftName = app.name;
    editorController.text = html;
  }

  Future<void> createApp(String name) async {
    final normalized = AppsService.normalizeName(name);
    final error = await service.save(
      normalized,
      _starterHtml(normalized),
      overwrite: false,
    );
    if (error != null) {
      _error(error);
      return;
    }
    final entry = service.byName(normalized);
    if (entry != null) await select(entry);
  }

  Future<void> saveDraft() async {
    final app = current;
    if (app == null) return;
    final error = await service.save(app.name, editorController.text);
    if (error != null) {
      _error(error);
      return;
    }
    selected.value = service.byName(app.name) ?? app;
    showToast('App saved', '"${app.name}" was updated.',
        tone: ToastTone.success);
  }

  Future<void> renameCurrent(String newName) async {
    final app = current;
    if (app == null) return;
    final error = await service.rename(app, newName);
    if (error != null) {
      _error(error);
      return;
    }
    final entry = service.byName(newName);
    if (entry != null) await select(entry);
  }

  Future<void> deleteCurrent() async {
    final app = current;
    if (app == null) return;
    final error = await service.delete(app);
    if (error != null) {
      _error(error);
      return;
    }
    selected.value = null;
    loadedDraftName = null;
    editorController.clear();
    showToast('App deleted', '"${app.name}" was removed.',
        tone: ToastTone.success);
  }

  void _error(String message) =>
      showToast('Apps', message, tone: ToastTone.error);

  String _starterHtml(String name) => '''<!doctype html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>$name</title>
<style>
  body { font-family: system-ui, sans-serif; margin: 24px; }
  h1 { font-size: 22px; }
</style>
</head>
<body>
<h1>$name</h1>
<p>Edit this app in the Apps tab (Code) or ask the agent to change it.</p>
</body>
</html>
''';
}
