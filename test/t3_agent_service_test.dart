import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:hive/hive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:privatelm/core/constants.dart';
import 'package:privatelm/services/app_log_service.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/t3_agent_service.dart';

/// In-memory [T3WsChannel]: records what the client sends and lets the test
/// push frames back as if the server had sent them.
class FakeT3WsChannel implements T3WsChannel {
  final _messages = StreamController<String>.broadcast();
  final sent = <String>[];
  bool _closed = false;

  @override
  Future<void> get ready => Future<void>.value();

  @override
  Stream<String> get messages => _messages.stream;

  @override
  void send(String message) {
    if (!_closed) sent.add(message);
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _messages.close();
  }

  void receive(String message) {
    if (!_closed) _messages.add(message);
  }

  List<Map<String, dynamic>> requests() {
    final result = <Map<String, dynamic>>[];
    for (final message in sent) {
      final frame = jsonDecode(message);
      if (frame is Map<String, dynamic> && frame['_tag'] == 'Request') {
        result.add(frame);
      }
    }
    return result;
  }
}

http.Client _ticketClient() => MockClient((request) async {
      if (request.url.path.contains('/api/auth/websocket-ticket')) {
        return http.Response(jsonEncode({'ticket': 'test-ticket'}), 200);
      }
      return http.Response('{}', 404);
    });

void main() {
  late Directory dir;
  late HiveService hive;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('t3_agent_service_test');
    Hive.init(dir.path);
    hive = await HiveService().init();
    Get.put(hive);
    Get.put(AppLogService());
    await hive.setSetting(AppConstants.keyT3ServerUrl, 'http://127.0.0.1:3773');
    await hive.setSetting(AppConstants.keyT3Token, 'test-token');
    await hive.setSetting(AppConstants.keyT3ProjectId, 'project-1');
    await hive.setSetting(AppConstants.keyT3ProviderInstanceId, 'opencode');
    await hive.setSetting(AppConstants.keyT3ModelId, 'opencode/test-model');
  });

  tearDown(() async {
    if (Get.isRegistered<T3AgentService>()) {
      await Get.find<T3AgentService>().disconnect();
      Get.delete<T3AgentService>(force: true);
    }
    Get.reset();
    await Hive.deleteFromDisk();
    await dir.delete(recursive: true);
  });

  T3AgentService createService(List<FakeT3WsChannel> channels) {
    final service = T3AgentService(
      connectSocket: (url) async {
        final channel = FakeT3WsChannel();
        channels.add(channel);
        return channel;
      },
      httpClient: _ticketClient(),
    );
    Get.put(service);
    return service;
  }

  void sendEvent(FakeT3WsChannel channel, Map<String, dynamic> event,
      {int sequence = 1, int requestId = 999}) {
    channel.receive(jsonEncode({
      '_tag': 'Chunk',
      'requestId': requestId,
      'values': [
        {'kind': 'event', 'sequence': sequence, 'event': event},
      ],
    }));
  }

  test('events only reach the session of their own thread', () async {
    final channels = <FakeT3WsChannel>[];
    final service = createService(channels);
    await service.connect();
    final channel = channels.single;

    final t1Tokens = <String>[];
    final t2Tokens = <String>[];
    final t1Done = Completer<void>();
    final t2Done = Completer<void>();
    service
        .subscribe(threadId: 't1')
        .listen(t1Tokens.add, onDone: t1Done.complete);
    service
        .subscribe(threadId: 't2')
        .listen(t2Tokens.add, onDone: t2Done.complete);

    // A growing message must not complete the chat.
    sendEvent(
        channel,
        {
          'threadId': 't1',
          'type': 'message.updated',
          'payload': {'role': 'assistant', 'text': 'Hel', 'streaming': true},
        },
        sequence: 1);
    await Future<void>.delayed(Duration.zero);
    expect(t1Done.isCompleted, isFalse);

    // Tokens from turn items are applied per thread.
    sendEvent(
        channel,
        {
          'threadId': 't1',
          'type': 'turn-item.updated',
          'payload': {
            'id': 'item-1',
            'type': 'assistant_message',
            'text': 'Hello',
          },
        },
        sequence: 2);
    await Future<void>.delayed(Duration.zero);
    expect(t1Tokens, ['Hello']);
    expect(t2Tokens, isEmpty);

    // The same turn-item id on another thread starts from empty text there.
    sendEvent(
        channel,
        {
          'threadId': 't2',
          'type': 'turn-item.updated',
          'payload': {
            'id': 'item-1',
            'type': 'assistant_message',
            'text': 'Hello',
          },
        },
        sequence: 2);
    await Future<void>.delayed(Duration.zero);
    expect(t2Tokens, ['Hello']);

    // The final message completes t1 only.
    sendEvent(
        channel,
        {
          'threadId': 't1',
          'type': 'message.updated',
          'payload': {
            'role': 'assistant',
            'text': 'Hello world',
            'streaming': false,
          },
        },
        sequence: 3);
    await t1Done.future;
    expect(t2Done.isCompleted, isFalse);
  });

  test('a final message does not cut off an active run', () async {
    final channels = <FakeT3WsChannel>[];
    final service = createService(channels);
    await service.connect();
    final channel = channels.single;

    final done = Completer<void>();
    service.subscribe(threadId: 't1').listen((_) {}, onDone: done.complete);
    sendEvent(
        channel,
        {
          'threadId': 't1',
          'type': 'run.created',
          'payload': {'id': 'run-1', 'status': 'running'},
        },
        sequence: 1);
    sendEvent(
        channel,
        {
          'threadId': 't1',
          'type': 'message.updated',
          'payload': {
            'role': 'assistant',
            'text': 'intermediate step',
            'streaming': false,
          },
        },
        sequence: 2);
    await Future<void>.delayed(Duration.zero);
    expect(done.isCompleted, isFalse);

    sendEvent(
        channel,
        {
          'threadId': 't1',
          'type': 'run.updated',
          'payload': {'id': 'run-1', 'status': 'completed'},
        },
        sequence: 3);
    await done.future;
  });

  test('a failed subscribeThread surfaces as an error instead of hanging',
      () async {
    final channels = <FakeT3WsChannel>[];
    final service = createService(channels);
    await service.connect();
    final channel = channels.single;

    final errors = <Object>[];
    final done = Completer<void>();
    service
        .subscribe(threadId: 't1')
        .listen((_) {}, onError: errors.add, onDone: done.complete);
    final request = channel.requests().single;
    channel.receive(jsonEncode({
      '_tag': 'Exit',
      'requestId': request['id'],
      'exit': {
        '_tag': 'Failure',
        'cause': [
          {
            '_tag': 'Fail',
            'error': {'message': 'thread not found'},
          },
        ],
      },
    }));
    await done.future;
    expect(errors, isNotEmpty);
  });

  test('disconnect fails pending requests instead of leaving them hanging',
      () async {
    final channels = <FakeT3WsChannel>[];
    final service = createService(channels);
    await service.connect();
    final channel = channels.single;

    final pending = service.sendMessage(text: 'hi');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(
      channel.requests().any((r) => r['tag'] == 'orchestration.launchThread'),
      isTrue,
    );

    final expectation = expectLater(pending, throwsA(isA<StateError>()));
    await service.disconnect();
    await expectation;
  });

  test('reconnect delay grows and a closed socket schedules an attempt',
      () async {
    expect(T3AgentService.reconnectDelayFor(0), const Duration(seconds: 2));
    expect(T3AgentService.reconnectDelayFor(1), const Duration(seconds: 4));
    expect(T3AgentService.reconnectDelayFor(2), const Duration(seconds: 8));
    expect(T3AgentService.reconnectDelayFor(4), const Duration(seconds: 30));

    final channels = <FakeT3WsChannel>[];
    final service = createService(channels);
    await service.connect();
    await channels.single.close();
    await Future<void>.delayed(Duration.zero);
    expect(service.reconnectAttempts, 1);
  });

  test('wsUrlFor keeps the base path and the secure scheme', () {
    final plain =
        T3AgentService.wsUrlFor('http://192.168.1.149:3773/base/', 'abc');
    expect(plain.scheme, 'ws');
    expect(plain.host, '192.168.1.149');
    expect(plain.port, 3773);
    expect(plain.path, '/base/ws');
    expect(plain.queryParameters['wsTicket'], 'abc');
    expect(plain.queryParameters['orchestrationProtocol'], '2');

    final secure = T3AgentService.wsUrlFor('https://example.com', 'abc');
    expect(secure.scheme, 'wss');
    expect(secure.path, '/ws');

    final explicit = T3AgentService.wsUrlFor('wss://example.com/prefix', 'abc');
    expect(explicit.scheme, 'wss');
    expect(explicit.path, '/prefix/ws');
  });

  test('server config parses wrapped and bare list shapes', () async {
    final service = T3AgentService(
      connectSocket: (url) async => FakeT3WsChannel(),
      httpClient: MockClient((request) async {
        switch (request.url.path) {
          case '/api/projects':
            return http.Response(
                jsonEncode({
                  'projects': [
                    {
                      'id': 'project-1',
                      'title': 'Project 1',
                      'workspaceRoot': '/work',
                    },
                  ],
                  'updatedAt': 0,
                }),
                200);
          case '/api/provider':
            return http.Response(
                jsonEncode({
                  'location': <String, dynamic>{},
                  'data': [
                    {'id': 'opencode', 'name': 'OpenCode'},
                  ],
                }),
                200);
          case '/api/model':
            return http.Response(
                jsonEncode({
                  'location': <String, dynamic>{},
                  'data': [
                    {
                      'id': 'opencode/model-1',
                      'modelID': 'opencode/model-1',
                      'providerID': 'opencode',
                      'name': 'Model 1',
                      'enabled': true,
                    },
                  ],
                }),
                200);
        }
        return http.Response('{}', 404);
      }),
    );
    Get.put(service);
    final config = await service.fetchServerConfig();
    expect(config.projects.single.id, 'project-1');
    expect(config.projects.single.title, 'Project 1');
    expect(config.providers.single.id, 'opencode');
    expect(config.models.single.selectionId, 'opencode/model-1');
  });

  test('missing provider/model routes only disable the pickers', () async {
    final service = T3AgentService(
      connectSocket: (url) async => FakeT3WsChannel(),
      httpClient: MockClient((request) async {
        if (request.url.path == '/api/projects') {
          return http.Response(
              jsonEncode({
                'projects': [
                  {'id': 'project-1', 'title': 'Project 1'},
                ],
              }),
              200);
        }
        // Older servers answer unknown routes with the SPA HTML.
        return http.Response('<!doctype html><html></html>', 200);
      }),
    );
    Get.put(service);
    final config = await service.fetchServerConfig();
    expect(config.projects.single.id, 'project-1');
    expect(config.providers, isEmpty);
    expect(config.models, isEmpty);
  });

  test('a bare model id is provider-prefixed for the launch selection', () {
    const model =
        T3ModelOption(id: 'model-1', providerId: 'opencode', name: 'Model');
    expect(model.selectionId, 'opencode/model-1');
    const prefixed = T3ModelOption(
        id: 'opencode/model-1', providerId: 'opencode', name: 'Model');
    expect(prefixed.selectionId, 'opencode/model-1');
  });

  test('sequence is cached per thread and mirrors the cached thread', () async {
    await hive.setSetting(AppConstants.keyT3ThreadId, 't1');
    await hive.setSetting(AppConstants.keyT3Sequence, 42);
    final channels = <FakeT3WsChannel>[];
    final service = createService(channels);
    await service.connect();
    final channel = channels.single;

    sendEvent(channel, {'threadId': 't1', 'type': 'unknown', 'payload': {}},
        sequence: 50);
    sendEvent(channel, {'threadId': 't2', 'type': 'unknown', 'payload': {}},
        sequence: 3);
    // Let the broadcast stream deliver the frames before cancelling.
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await service.disconnect();

    expect(hive.getSetting<int>('${AppConstants.keyT3Sequence}:t1'), 50);
    expect(hive.getSetting<int>('${AppConstants.keyT3Sequence}:t2'), 3);
    expect(hive.getSetting<int>(AppConstants.keyT3Sequence), 50);
  });

  test('disconnect never clobbers a cached sequence with 0', () async {
    await hive.setSetting(AppConstants.keyT3ThreadId, 't1');
    await hive.setSetting(AppConstants.keyT3Sequence, 42);
    final channels = <FakeT3WsChannel>[];
    final service = createService(channels);
    await service.connect();
    await service.disconnect();
    expect(hive.getSetting<int>(AppConstants.keyT3Sequence), 42);
  });
}
