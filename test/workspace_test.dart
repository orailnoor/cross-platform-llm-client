import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:hive/hive.dart';
import 'package:privatelm/models/chat_session.dart';
import 'package:privatelm/models/workspace.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/workspace_service.dart';

void main() {
  group('Workspace model', () {
    test('round-trips through Hive maps', () {
      final workspace = Workspace.create('Research');
      final withData = workspace.copyWith(
        instructions: 'Always cite sources.',
        files: [
          WorkspaceFile.create(
            name: 'notes.md',
            extension: 'md',
            size: 12,
            content: '# Notes',
          ),
        ],
      );

      final restored = Workspace.fromMap(withData.toMap());
      expect(restored.id, withData.id);
      expect(restored.name, 'Research');
      expect(restored.instructions, 'Always cite sources.');
      expect(restored.files, hasLength(1));
      expect(restored.files.single.name, 'notes.md');
      expect(restored.files.single.content, '# Notes');
    });

    test('fromMap tolerates missing fields', () {
      final restored = Workspace.fromMap({'id': 'abc'});
      expect(restored.id, 'abc');
      expect(restored.name, 'Workspace');
      expect(restored.files, isEmpty);
    });

    test('ChatSession keeps, clears and preserves the workspace id', () {
      final session = ChatSession(id: 'chat-1', workspaceId: 'ws-1');
      expect(ChatSession.fromMap(session.toMap()).workspaceId, 'ws-1');
      // copyWith without the argument keeps the workspace.
      expect(session.copyWith(title: 'Renamed').workspaceId, 'ws-1');
      // An explicit null clears it.
      expect(session.copyWith(workspaceId: null).workspaceId, isNull);
    });
  });

  group('WorkspaceService', () {
    late Directory dir;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('workspace_test');
      Hive.init(dir.path);
    });

    tearDown(() async {
      Get.reset();
      await Hive.deleteFromDisk();
      await dir.delete(recursive: true);
    });

    test('persists workspaces and builds the prompt block', () async {
      final hive = await HiveService().init();
      Get.put(hive);
      final service = WorkspaceService();
      Get.put(service);

      final ws = await service.create(name: 'Project X');
      await service.save(ws.copyWith(
        instructions: 'Answer with file names.',
        files: [
          WorkspaceFile.create(
            name: 'main.dart',
            extension: 'dart',
            size: 20,
            content: 'void main() {}',
          ),
        ],
      ));

      final block = service.contextBlock(service.byId(ws.id)!);
      expect(block, contains('## Workspace: Project X'));
      expect(block, contains('Answer with file names.'));
      expect(block, contains('### main.dart'));
      expect(block, contains('void main() {}'));

      // A fresh service reads the same data back from Hive.
      service.workspaces.clear();
      service.load();
      expect(service.workspaces, hasLength(1));
      expect(service.workspaces.single.files, hasLength(1));

      await service.delete(ws.id);
      expect(service.workspaces, isEmpty);
      expect(hive.getAllWorkspaces(), isEmpty);
    });

    test('context block is truncated at the budget', () async {
      final hive = await HiveService().init();
      Get.put(hive);
      final service = WorkspaceService();
      Get.put(service);

      final ws = await service.create(name: 'Big');
      await service.save(ws.copyWith(files: [
        WorkspaceFile.create(
          name: 'big.txt',
          extension: 'txt',
          size: 5000,
          content: 'x' * 5000,
        ),
      ]));

      final block =
          service.contextBlock(service.byId(ws.id)!, maxChars: 800);
      expect(block.length, lessThan(1400));
      expect(block, contains('[Workspace context truncated]'));
    });
  });
}
