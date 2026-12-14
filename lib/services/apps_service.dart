import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:get/get.dart';
import 'package:path_provider/path_provider.dart';

import '../core/constants.dart';

/// One saved HTML app: `<root>/<name>/index.html`.
class AppEntry {
  final String name;
  final String directoryPath;
  final DateTime updatedAt;

  const AppEntry({
    required this.name,
    required this.directoryPath,
    required this.updatedAt,
  });

  String get entryPath => '$directoryPath/index.html';
}

/// The Apps library: small self-contained HTML apps stored as files, so they
/// survive restarts and can be opened in the agent's WebView (`app:<name>`).
///
/// The directory itself is the persisted list; [load] re-reads it.
class AppsService extends GetxService {
  AppsService({Directory? rootDirectory}) : _rootOverride = rootDirectory;

  final Directory? _rootOverride;
  final apps = <AppEntry>[].obs;
  final isLoading = false.obs;

  Directory? _root;

  static const int maxNameLength = 64;

  /// Registers the service on first use (main.dart does not know about it).
  static AppsService ensure() => Get.isRegistered<AppsService>()
      ? Get.find<AppsService>()
      : Get.put(AppsService());

  @override
  void onInit() {
    super.onInit();
    load();
  }

  /// Validates an app name: letters, digits, spaces, `-`, `_` and `.` only,
  /// so the name is a safe directory on every platform (no slashes, no `..`).
  static final RegExp _validNamePattern =
      RegExp(r'^[\p{L}\p{N} ._-]+$', unicode: true);

  static bool isValidName(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty || trimmed.length > maxNameLength) return false;
    if (trimmed == '.' || trimmed == '..') return false;
    if (trimmed.contains('..')) return false;
    // Windows strips trailing dots from directory names.
    if (trimmed.endsWith('.')) return false;
    return _validNamePattern.hasMatch(trimmed);
  }

  /// Collapses whitespace so "My  App " and "My App" are the same app.
  static String normalizeName(String name) =>
      name.trim().replaceAll(RegExp(r'\s+'), ' ');

  Future<Directory> _appsDirectory() async {
    final existing = _root;
    if (existing != null) return existing;
    final root = _rootOverride ??
        Directory(
          '${(await getApplicationDocumentsDirectory()).path}/'
          '${AppConstants.appsDirName}',
        );
    if (!root.existsSync()) await root.create(recursive: true);
    _root = root;
    return root;
  }

  static String _basename(String path) =>
      path.split(RegExp(r'[\\/]')).where((part) => part.isNotEmpty).last;

  /// Re-reads the app directory into [apps], newest first.
  Future<void> load() async {
    isLoading.value = true;
    try {
      final root = await _appsDirectory();
      final entries = <AppEntry>[];
      await for (final entity in root.list(followLinks: false)) {
        if (entity is! Directory) continue;
        final file = File('${entity.path}/index.html');
        if (!file.existsSync()) continue;
        entries.add(AppEntry(
          name: _basename(entity.path),
          directoryPath: entity.path,
          updatedAt: file.statSync().modified,
        ));
      }
      entries.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      apps.value = entries;
    } catch (e) {
      debugPrint('[AppsService] load failed: $e');
      apps.value = [];
    } finally {
      isLoading.value = false;
    }
  }

  AppEntry? byName(String name) {
    final normalized = normalizeName(name);
    for (final app in apps) {
      if (app.name == normalized) return app;
    }
    return null;
  }

  /// Absolute path of an app's entry file, or null when it does not exist.
  String? entryPath(String name) => byName(name)?.entryPath;

  /// Reads an app's HTML, or null when it is missing.
  Future<String?> read(String name) async {
    final entry = byName(name);
    if (entry == null) return null;
    try {
      return await File(entry.entryPath).readAsString();
    } catch (e) {
      debugPrint('[AppsService] read failed: $e');
      return null;
    }
  }

  /// Creates or overwrites an app. Returns null on success, else a message.
  /// With [overwrite] false an existing app is left untouched (the "New app"
  /// flow); the artifact preview keeps overwriting by default.
  Future<String?> save(String name, String html,
      {bool overwrite = true}) async {
    final normalized = normalizeName(name);
    if (!isValidName(normalized)) {
      return 'Invalid app name. Use letters, digits, spaces, "-", "_" or "." '
          '(no slashes, no "..").';
    }
    if (html.trim().isEmpty) return 'The app HTML is empty.';
    try {
      final root = await _appsDirectory();
      final dir = Directory('${root.path}/$normalized');
      if (!overwrite && dir.existsSync()) {
        return 'An app named "$normalized" already exists. Pick another name '
            'or edit the existing app.';
      }
      if (!dir.existsSync()) await dir.create(recursive: true);
      await File('${dir.path}/index.html').writeAsString(html, flush: true);
      await load();
      return null;
    } catch (e) {
      return 'Could not save app "$normalized": $e';
    }
  }

  /// Renames an app directory. Returns null on success, else a message.
  Future<String?> rename(AppEntry app, String newName) async {
    final normalized = normalizeName(newName);
    if (!isValidName(normalized)) {
      return 'Invalid app name. Use letters, digits, spaces, "-", "_" or "." '
          '(no slashes, no "..").';
    }
    if (normalized == app.name) return null;
    try {
      final root = await _appsDirectory();
      final target = Directory('${root.path}/$normalized');
      if (target.existsSync()) {
        return 'An app named "$normalized" already exists.';
      }
      await Directory(app.directoryPath).rename(target.path);
      await load();
      return null;
    } catch (e) {
      return 'Could not rename "${app.name}": $e';
    }
  }

  /// Deletes an app. Returns null on success, else a message.
  Future<String?> delete(AppEntry app) async {
    try {
      final dir = Directory(app.directoryPath);
      if (dir.existsSync()) await dir.delete(recursive: true);
      await load();
      return null;
    } catch (e) {
      return 'Could not delete "${app.name}": $e';
    }
  }
}
