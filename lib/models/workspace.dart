import 'package:uuid/uuid.dart';

const _uuid = Uuid();

/// A file stored inside a [Workspace]: the extracted plain text that is fed
/// to the model, plus enough metadata to show it in the UI.
class WorkspaceFile {
  final String id;
  final String name;
  final String extension;
  final int size;
  final String content;
  final String? path;
  final DateTime addedAt;

  WorkspaceFile({
    required this.id,
    required this.name,
    required this.extension,
    required this.size,
    required this.content,
    this.path,
    DateTime? addedAt,
  }) : addedAt = addedAt ?? DateTime.now();

  factory WorkspaceFile.create({
    required String name,
    required String extension,
    required int size,
    required String content,
    String? path,
  }) =>
      WorkspaceFile(
        id: _uuid.v4(),
        name: name,
        extension: extension,
        size: size,
        content: content,
        path: path,
      );

  Map<String, dynamic> toMap() => {
        'id': id,
        'name': name,
        'extension': extension,
        'size': size,
        'content': content,
        'path': path,
        'addedAt': addedAt.toIso8601String(),
      };

  factory WorkspaceFile.fromMap(Map<dynamic, dynamic> map) => WorkspaceFile(
        id: map['id'] ?? '',
        name: map['name'] ?? 'file',
        extension: map['extension'] ?? 'txt',
        size: map['size'] is num ? (map['size'] as num).toInt() : 0,
        content: map['content'] ?? '',
        path: map['path'],
        addedAt: DateTime.tryParse(map['addedAt'] ?? '') ?? DateTime.now(),
      );
}

/// A shared context container (like a Claude project): instructions and
/// files that every chat assigned to this workspace sends to the model.
class Workspace {
  final String id;
  final String name;
  final String instructions;
  final List<WorkspaceFile> files;
  final DateTime createdAt;
  final DateTime updatedAt;

  Workspace({
    required this.id,
    required this.name,
    this.instructions = '',
    List<WorkspaceFile>? files,
    DateTime? createdAt,
    DateTime? updatedAt,
  })  : files = files ?? <WorkspaceFile>[],
        createdAt = createdAt ?? DateTime.now(),
        updatedAt = updatedAt ?? DateTime.now();

  factory Workspace.create(String name) =>
      Workspace(id: _uuid.v4(), name: name);

  int get totalChars =>
      files.fold(0, (sum, f) => sum + f.content.length);

  Map<String, dynamic> toMap() => {
        'id': id,
        'name': name,
        'instructions': instructions,
        'files': files.map((f) => f.toMap()).toList(),
        'createdAt': createdAt.toIso8601String(),
        'updatedAt': updatedAt.toIso8601String(),
      };

  factory Workspace.fromMap(Map<dynamic, dynamic> map) => Workspace(
        id: map['id'] ?? '',
        name: map['name'] ?? 'Workspace',
        instructions: map['instructions'] ?? '',
        files: (map['files'] is List)
            ? (map['files'] as List)
                .whereType<Map>()
                .map(WorkspaceFile.fromMap)
                .toList()
            : <WorkspaceFile>[],
        createdAt: DateTime.tryParse(map['createdAt'] ?? '') ?? DateTime.now(),
        updatedAt: DateTime.tryParse(map['updatedAt'] ?? '') ?? DateTime.now(),
      );

  Workspace copyWith({
    String? name,
    String? instructions,
    List<WorkspaceFile>? files,
    DateTime? updatedAt,
  }) =>
      Workspace(
        id: id,
        name: name ?? this.name,
        instructions: instructions ?? this.instructions,
        files: files ?? this.files,
        createdAt: createdAt,
        updatedAt: updatedAt ?? DateTime.now(),
      );
}
