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
      startAutomatically: false,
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
      startAutomatically: false,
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
      startAutomatically: false,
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

  group('LAN discovery', () {
    test('normalizeServerUrl assumes http and trims trailing slashes', () {
      expect(
        T3AgentService.normalizeServerUrl(' 192.168.1.5:3773/ '),
        'http://192.168.1.5:3773',
      );
      expect(
        T3AgentService.normalizeServerUrl('https://t3.example/base/'),
        'https://t3.example/base',
      );
      expect(T3AgentService.normalizeServerUrl(''), '');
    });

    test('subnetHostsOf lists the /24 without the own address', () {
      final hosts = T3AgentService.subnetHostsOf('192.168.1.42');
      expect(hosts, hasLength(253));
      expect(hosts.first, '192.168.1.1');
      expect(hosts, isNot(contains('192.168.1.42')));
      expect(T3AgentService.subnetHostsOf('not-an-ip'), isEmpty);
    });

    test('discoveryCandidates puts the saved URL and loopback first', () {
      final candidates = T3AgentService.discoveryCandidates(
        savedUrl: 'http://10.0.0.7:3773/',
        localAddresses: const ['192.168.1.42'],
      );
      expect(candidates.first, 'http://10.0.0.7:3773');
      expect(candidates[1], 'http://127.0.0.1:3773');
      expect(candidates, contains('http://192.168.1.42:3773'));
      expect(candidates, contains('http://192.168.1.1:3773'));
      expect(candidates.toSet().length, candidates.length);
    });

    test(
      'discoverServers probes the subnet and stops at the first hit',
      () async {
        await hive.setSetting(AppConstants.keyT3ServerUrl, '');
        final probed = <String>[];
        final service = T3AgentService(
          connectSocket: (url) async => FakeT3WsChannel(),
          startAutomatically: false,
          httpClient: MockClient((request) async {
            probed.add(request.url.toString());
            return request.url.host == '192.168.1.5'
                ? http.Response('ok', 200)
                : http.Response('no', 404);
          }),
        );
        Get.put(service);

        final found = await service.discoverServers(
          localAddresses: const ['192.168.1.42'],
        );

        expect(found, ['http://192.168.1.5:3773']);
        expect(probed, contains('http://127.0.0.1:3773/'));
        expect(probed, contains('http://192.168.1.5:3773/'));
        expect(probed, isNot(contains('http://192.168.1.254:3773/')));
        expect(service.discoveryState.value, 'found');
        expect(service.discoveredServers, ['http://192.168.1.5:3773']);
      },
    );

    test('the saved URL is probed before the subnet scan', () async {
      await hive.setSetting(
        AppConstants.keyT3ServerUrl,
        'http://10.1.2.3:3773/',
      );
      final probed = <String>[];
      final service = T3AgentService(
        connectSocket: (url) async => FakeT3WsChannel(),
        startAutomatically: false,
        httpClient: MockClient((request) async {
          probed.add(request.url.toString());
          return request.url.host == '10.1.2.3'
              ? http.Response('ok', 200)
              : http.Response('no', 404);
        }),
      );
      Get.put(service);

      final found = await service.discoverServers(
        localAddresses: const ['192.168.1.42'],
      );

      expect(found, ['http://10.1.2.3:3773']);
      expect(probed, ['http://10.1.2.3:3773/']);
    });

    test(
      'discovery never persists an unverified endpoint or sends a token',
      () async {
        await hive.setSetting(AppConstants.keyT3ServerUrl, '');
        final requests = <http.Request>[];
        final service = T3AgentService(
          connectSocket: (url) async => FakeT3WsChannel(),
          startAutomatically: false,
          httpClient: MockClient((request) async {
            requests.add(request);
            return request.url.host == '192.168.1.5'
                ? http.Response('ok', 200)
                : http.Response('no', 404);
          }),
        );
        Get.put(service);

        final found = await service.discoverServers(
          localAddresses: const ['192.168.1.42'],
        );

        expect(found, ['http://192.168.1.5:3773']);
        expect(hive.getSetting<String>(AppConstants.keyT3ServerUrl), '');
        expect(requests, isNotEmpty);
        expect(
          requests.every(
            (request) =>
                !request.headers.containsKey('authorization') &&
                !request.followRedirects,
          ),
          isTrue,
        );
      },
    );
  });

  group('auto-connect', () {
    test('is on by default and persists the switch', () async {
      final service = createService([]);
      expect(service.autoConnectEnabled, isTrue);
      await service.setAutoConnect(false);
      expect(service.autoConnectEnabled, isFalse);
      expect(hive.getSetting<bool>(AppConstants.keyT3AutoConnect), isFalse);
    });

    test('connects when enabled and does nothing when disabled', () async {
      final channels = <FakeT3WsChannel>[];
      final service = createService(channels);

      expect(await service.maybeAutoConnect(), isTrue);
      expect(service.isConnected.value, isTrue);
      expect(channels, hasLength(1));

      await service.disconnect();
      await service.setAutoConnect(false);
      expect(await service.maybeAutoConnect(), isFalse);
      expect(channels, hasLength(1));
    });

    test('starts a connection in the background on startup', () async {
      final channels = <FakeT3WsChannel>[];
      final service = T3AgentService(
        connectSocket: (url) async {
          final channel = FakeT3WsChannel();
          channels.add(channel);
          return channel;
        },
        httpClient: _ticketClient(),
      );
      Get.put(service);

      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(channels, hasLength(1));
      expect(service.isConnected.value, isTrue);
    });

    test(
      'switching inference to an unconfigured T3 only suggests a server',
      () async {
        await hive.setSetting(AppConstants.keyT3ServerUrl, '');
        final channels = <FakeT3WsChannel>[];
        final service = T3AgentService(
          connectSocket: (url) async {
            final channel = FakeT3WsChannel();
            channels.add(channel);
            return channel;
          },
          httpClient: MockClient((request) async {
            expect(request.headers.containsKey('authorization'), isFalse);
            expect(request.followRedirects, isFalse);
            return request.url.host == '127.0.0.1'
                ? http.Response('ok', 200)
                : http.Response('no', 404);
          }),
        );
        Get.put(service);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(channels, isEmpty);

        await hive.setSetting(AppConstants.keyInferenceMode, 't3code');
        await Future<void>.delayed(const Duration(milliseconds: 200));

        expect(channels, isEmpty);
        expect(service.isConnected.value, isFalse);
        expect(service.discoveredServers, ['http://127.0.0.1:3773']);
        expect(hive.getSetting<String>(AppConstants.keyT3ServerUrl), '');
      },
    );

    test(
      'saving another endpoint closes socket and clears the cached thread',
      () async {
        final requests = <http.Request>[];
        final socketUrls = <Uri>[];
        final service = T3AgentService(
          connectSocket: (url) async {
            socketUrls.add(url);
            return FakeT3WsChannel();
          },
          startAutomatically: false,
          httpClient: MockClient((request) async {
            requests.add(request);
            return http.Response(jsonEncode({'ticket': 'test-ticket'}), 200);
          }),
        );
        Get.put(service);
        await hive.setSetting(AppConstants.keyT3ThreadId, 'old-thread');
        await hive.setSetting(AppConstants.keyT3Sequence, 42);
        await service.connect();
        expect(service.isConnected.value, isTrue);

        await service.saveConnectionSettings(
          url: 'https://trusted.example/t3/',
          accessToken: 'replacement',
          project: 'p2',
          provider: 'new-provider',
          model: 'new-model',
          mode: 'approval-required',
        );
        expect(service.isConnected.value, isFalse);
        expect(service.cachedThreadId, isNull);
        expect(service.cachedSequence, 0);
        await service.connect();
        expect(socketUrls.last.host, 'trusted.example');
        expect(socketUrls.last.scheme, 'wss');
        expect(requests.last.headers['authorization'], 'Bearer replacement');
        expect(requests.every((request) => !request.followRedirects), isTrue);
        expect(
          requests
              .where((request) => request.url.host == 'trusted.example')
              .every(
                (request) =>
                    request.headers['authorization'] == 'Bearer replacement',
              ),
          isTrue,
        );
      },
    );

    test(
      'launch defaults to supervised and discards legacy permission cache',
      () async {
        final channels = <FakeT3WsChannel>[];
        final service = createService(channels);
        await service.connect();
        expect(service.runtimeMode, 'approval-required');
        await hive.setSetting(AppConstants.keyT3ThreadId, 'legacy-thread');
        final pending = service.openThread();
        await Future<void>.delayed(Duration.zero);
        final channel = channels.single;
        final projection = channel.requests().single;
        expect(projection['tag'], 'orchestration.getThreadProjection');
        channel.receive(jsonEncode({
          '_tag': 'Exit',
          'requestId': projection['id'],
          'exit': {
            '_tag': 'Success',
            'value': {
              'thread': {
                'id': 'legacy-thread',
                'projectId': 'project-1',
                'runtimeMode': 'full-access',
              },
            },
          },
        }));
        await Future<void>.delayed(Duration.zero);
        final launch = channel.requests().last;
        expect(launch['tag'], 'orchestration.launchThread');
        expect((launch['payload'] as Map)['runtimeMode'], 'approval-required');
        final failed = expectLater(pending, throwsA(isA<StateError>()));
        await service.disconnect();
        await failed;
      },
    );
  });

  group('target changes during a turn', () {
    void succeed(FakeT3WsChannel channel, Map request, Object value) {
      channel.receive(jsonEncode({
        '_tag': 'Exit',
        'requestId': request['id'],
        'exit': {'_tag': 'Success', 'value': value},
      }));
    }

    test('pending full-access launch cannot be cached under supervised mode',
        () async {
      final channels = <FakeT3WsChannel>[];
      final service = createService(channels);
      await hive.setSetting(AppConstants.keyT3RuntimeMode, 'full-access');
      await service.connect();
      final oldChannel = channels.single;
      final pending = service.sendMessage(text: 'do the task');
      final failed = expectLater(pending, throwsA(isA<StateError>()));
      await Future<void>.delayed(Duration.zero);
      final launch = oldChannel.requests().single;
      expect(launch['tag'], 'orchestration.launchThread');
      expect((launch['payload'] as Map)['runtimeMode'], 'full-access');

      final save = service.saveConnectionSettings(
        url: service.serverUrl,
        accessToken: service.token,
        project: 'project-2',
        provider: service.providerInstanceId,
        model: service.modelId,
        mode: 'approval-required',
      );
      succeed(oldChannel, launch, {'threadId': 'stale-full-access-thread'});
      await save;
      await failed;

      expect(service.cachedThreadId, isNull);
      expect(hive.getSetting<String>(AppConstants.keyT3ThreadRuntimeMode), '');
      expect(service.runtimeMode, 'approval-required');
      expect(service.isConnected.value, isFalse);
      expect(oldChannel.requests().where(
        (request) => request['tag'] == 'orchestration.dispatchCommand',
      ), isEmpty);

      await service.connect();
      final newChannel = channels.last;
      final fresh = service.openThread();
      await Future<void>.delayed(Duration.zero);
      final freshLaunch = newChannel.requests().single;
      expect(freshLaunch['tag'], 'orchestration.launchThread');
      expect((freshLaunch['payload'] as Map)['runtimeMode'], 'approval-required');
      expect((freshLaunch['payload'] as Map)['projectId'], 'project-2');
      succeed(newChannel, freshLaunch, {'threadId': 'new-supervised-thread'});
      expect(await fresh, 'new-supervised-thread');
      expect(service.cachedThreadId, 'new-supervised-thread');
      expect(hive.getSetting<String>(AppConstants.keyT3ThreadRuntimeMode),
          'approval-required');
    });

    test('changing settings during subscription prevents stale prompt dispatch',
        () async {
      final channels = <FakeT3WsChannel>[];
      final service = createService(channels);
      await service.connect();
      final old = channels.single;
      final pending = service.sendMessage(text: 'prompt for old project');
      final failed = expectLater(pending, throwsA(isA<StateError>()));
      await Future<void>.delayed(Duration.zero);
      final launch = old.requests().single;
      succeed(old, launch, {'threadId': 'old-project-thread'});
      // Hive persists the thread asynchronously before the subscribe request.
      for (var i = 0; i < 50 && old.requests().length < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      final subscribe = old.requests().last;
      expect(subscribe['tag'], 'orchestration.subscribeThread');

      await service.saveConnectionSettings(
        url: service.serverUrl,
        accessToken: service.token,
        project: 'project-2',
        provider: service.providerInstanceId,
        model: service.modelId,
        mode: service.runtimeMode,
      );
      await failed;
      expect(service.cachedThreadId, isNull);
      expect(old.requests().where(
        (request) => request['tag'] == 'orchestration.dispatchCommand',
      ), isEmpty);
    });

    test('full access requires explicit project selection', () async {
      final service = createService([]);
      await expectLater(
        service.saveConnectionSettings(
          url: service.serverUrl,
          accessToken: service.token,
          project: '',
          provider: service.providerInstanceId,
          model: service.modelId,
          mode: 'full-access',
        ),
        throwsFormatException,
      );
      expect(service.runtimeMode, 'approval-required');
    });
  });

  group('server defaults', () {
    test(
      'ensureLaunchDefaults fills empty launch settings from the server',
      () async {
        for (final key in [
          AppConstants.keyT3ProjectId,
          AppConstants.keyT3ProviderInstanceId,
          AppConstants.keyT3ModelId,
        ]) {
          await hive.setSetting(key, '');
        }
        final service = T3AgentService(
          connectSocket: (url) async => FakeT3WsChannel(),
          startAutomatically: false,
          httpClient: MockClient((request) async {
            switch (request.url.path) {
              case '/api/projects':
                return http.Response(
                  jsonEncode({
                    'projects': [
                      {'id': 'project-1', 'title': 'Project 1'},
                    ],
                  }),
                  200,
                );
              case '/api/provider':
                return http.Response(
                  jsonEncode({
                    'data': [
                      {'id': 'opencode', 'name': 'OpenCode'},
                    ],
                  }),
                  200,
                );
              case '/api/model':
                return http.Response(
                  jsonEncode({
                    'data': [
                      {
                        'id': 'model-1',
                        'providerID': 'opencode',
                        'name': 'Model 1',
                        'enabled': true,
                      },
                    ],
                  }),
                  200,
                );
            }
            return http.Response('{}', 404);
          }),
        );
        Get.put(service);

        final config = await service.ensureLaunchDefaults();

        expect(config, isNotNull);
        expect(
          hive.getSetting<String>(AppConstants.keyT3ProjectId),
          'project-1',
        );
        expect(
          hive.getSetting<String>(AppConstants.keyT3ProviderInstanceId),
          'opencode',
        );
        expect(
          hive.getSetting<String>(AppConstants.keyT3ModelId),
          'opencode/model-1',
        );
      },
    );
  });
}
