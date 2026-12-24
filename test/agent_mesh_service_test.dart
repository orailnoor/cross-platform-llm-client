import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:hive/hive.dart';
import 'package:privatelm/models/agent_mesh_host.dart';
import 'package:privatelm/services/agent_mesh_service.dart';
import 'package:privatelm/services/app_log_service.dart';
import 'package:privatelm/services/hive_service.dart';

class FakeAgentMeshClient implements AgentMeshClient {
  final Map<String, String> responses;
  final List<String> commands = [];
  int closeCount = 0;

  FakeAgentMeshClient({Map<String, String> responses = const {}})
    : responses = Map.of(responses);

  @override
  Future<String> run(String command) async {
    commands.add(command);
    for (final entry in responses.entries) {
      if (command.contains(entry.key)) return entry.value;
    }
    return '';
  }

  @override
  Future<void> close() async {
    closeCount++;
  }
}

void main() {
  late Directory dir;
  late AgentMeshService mesh;
  late FakeAgentMeshClient fake;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('agent_mesh_test');
    Hive.init(dir.path);
    final hive = await HiveService().init();
    Get.put(hive);
    Get.put(AppLogService());

    fake = FakeAgentMeshClient();
    mesh = AgentMeshService(sshConnector: (host) async => fake);
    Get.put(mesh);
    await mesh.addHost(
      host: AgentMeshHost(id: 'host-1', host: 'vm.lan', port: 22, user: 'root'),
    );
    await mesh.connect('host-1');
  });

  tearDown(() async {
    Get.reset();
    await Hive.deleteFromDisk();
    await dir.delete(recursive: true);
  });

  test(
    'connect marks the host connected and sets it as current host',
    () async {
      await mesh.connect('host-1');
      expect(mesh.isConnected.value, isTrue);
      expect(mesh.status.value, 'connected');
      expect(mesh.currentHostId.value, 'host-1');
      expect(mesh.currentHost?.host, 'vm.lan');
    },
  );

  test(
    'disconnect clears isConnected and reconnect resumes the current host',
    () async {
      await mesh.connect('host-1');
      expect(mesh.isConnected.value, isTrue);

      await mesh.disconnect();
      expect(mesh.isConnected.value, isFalse);
      expect(mesh.status.value, 'disconnected');
      expect(mesh.currentHostId.value, 'host-1');

      await mesh.reconnect();
      expect(mesh.isConnected.value, isTrue);
      expect(mesh.status.value, 'connected');
    },
  );

  test('list parses the agentctl output', () async {
    fake.responses['agentctl list'] = 'web\tidle\nbrain\trunning';
    final sessions = await mesh.list();
    expect(sessions.map((s) => s.id), ['web', 'brain']);
    expect(sessions.map((s) => s.name), ['web', 'brain']);
    expect(sessions.map((s) => s.status), ['idle', 'running']);
    expect(sessions.map((s) => s.host), ['host-1', 'host-1']);
  });

  test('send runs agentctl send with the base64 message', () async {
    await mesh.send('web', 'hello there');
    expect(fake.commands, hasLength(1));
    expect(fake.commands.single, startsWith("agentctl send 'web' "));
    expect(
      fake.commands.single,
      contains(base64Encode(utf8.encode('hello there'))),
    );
  });

  test('capture returns the agentctl output', () async {
    fake.responses['agentctl capture'] = 'agent says hi';
    expect(await mesh.capture('web'), 'agent says hi');
    expect(fake.commands.single, "agentctl capture 'web'");
  });

  test('send + capture is the chat dispatch path', () async {
    await mesh.send('brain', 'question');
    expect(fake.commands.single, startsWith("agentctl send 'brain' "));
    fake.responses['agentctl capture'] = 'the answer';
    expect(await mesh.capture('brain'), 'the answer');
  });

  test('create and kill run the guest commands', () async {
    await mesh.create('new-agent', 'claude --all');
    expect(fake.commands.single, "agentctl create 'new-agent' 'claude --all'");
    await mesh.kill('new-agent');
    expect(fake.commands[1], "agentctl kill 'new-agent'");
  });

  test('addHost auto-selects the first host', () async {
    expect(mesh.currentHostId.value, 'host-1');
    expect(mesh.hosts, hasLength(1));
    expect(mesh.hosts.first.id, 'host-1');
  });

  test('hosts survive a new service instance', () async {
    final mesh2 = AgentMeshService(sshConnector: (host) async => fake);
    expect(mesh2.hosts, hasLength(1));
    expect(mesh2.hosts.first.id, 'host-1');
    expect(mesh2.hosts.first.host, 'vm.lan');
  });
  test(
    'changing selected host closes the old SSH client and clears its agent',
    () async {
      await mesh.setActiveAgent('brain');
      await mesh.addHost(
        host: AgentMeshHost(
          id: 'host-2',
          host: 'other.lan',
          port: 22,
          user: 'user',
        ),
      );
      final before = fake.closeCount;
      await mesh.setCurrentHost('host-2');
      expect(mesh.currentHostId.value, 'host-2');
      expect(mesh.activeAgentName.value, isNull);
      expect(mesh.isConnected.value, isFalse);
      expect(fake.closeCount, before + 1);
      await expectLater(mesh.send('brain', 'wrong host'), throwsStateError);
      expect(fake.commands, isEmpty);
    },
  );

  test(
    'removing the connected host disconnects and clears selection',
    () async {
      await mesh.setActiveAgent('brain');
      final before = fake.closeCount;
      await mesh.removeHost('host-1');
      expect(mesh.currentHostId.value, isNull);
      expect(mesh.activeAgentName.value, isNull);
      expect(mesh.isConnected.value, isFalse);
      expect(fake.closeCount, before + 1);
      await expectLater(mesh.capture('brain'), throwsStateError);
    },
  );

  test(
    'editing the connected host invalidates its old SSH connection',
    () async {
      await mesh.addHost(
        host: AgentMeshHost(
          id: 'host-1',
          host: 'new-host.lan',
          port: 22,
          user: 'root',
        ),
      );
      expect(mesh.currentHost?.host, 'new-host.lan');
      expect(mesh.isConnected.value, isFalse);
      await expectLater(mesh.send('brain', 'wrong host'), throwsStateError);
    },
  );

  test(
    'late connection cannot override a newer selected and connected host',
    () async {
      await mesh.addHost(
        host: AgentMeshHost(
          id: 'host-2',
          host: 'other.lan',
          port: 22,
          user: 'user',
        ),
      );
      final started = Completer<void>();
      final first = Completer<AgentMeshClient>();
      final old = FakeAgentMeshClient();
      final newer = FakeAgentMeshClient();
      final service = AgentMeshService(
        sshConnector: (host) {
          if (host.id == 'host-1') {
            started.complete();
            return first.future;
          }
          return Future.value(newer);
        },
      );
      final one = service.connect('host-1');
      await started.future;
      await service.connect('host-2');
      first.complete(old);
      await one;
      expect(old.closeCount, 1);
      expect(service.currentHostId.value, 'host-2');
      expect(service.isConnected.value, isTrue);
      await service.send('brain', 'right host');
      expect(newer.commands, hasLength(1));
      expect(old.commands, isEmpty);
      await service.disconnect();
    },
  );

  test('disconnect while connecting closes a late SSH client', () async {
    final started = Completer<void>();
    final pending = Completer<AgentMeshClient>();
    final lateClient = FakeAgentMeshClient();
    final service = AgentMeshService(
      sshConnector: (_) {
        started.complete();
        return pending.future;
      },
    );
    final connection = service.connect('host-1');
    await started.future;
    await service.disconnect();
    pending.complete(lateClient);
    await connection;
    expect(lateClient.closeCount, 1);
    expect(service.isConnected.value, isFalse);
    expect(service.status.value, 'disconnected');
  });

  test('empty agent input retains its explicit shell argument', () async {
    await mesh.send('brain', '');
    expect(fake.commands.single, "agentctl send 'brain' ''");
  });
}
