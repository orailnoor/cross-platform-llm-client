import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/runtimes/engines/tarkh_engine.dart';

void main() {
  late HttpServer server;
  late String baseUrl;
  final requests = <String>[];
  late bool loaded;
  late bool jsonReply;
  late bool keepOpen;
  late Completer<void> firstChunk;
  late List<String> modelIds;
  Map<String, dynamic>? chatBody;

  setUp(() async {
    requests.clear();
    loaded = true;
    jsonReply = false;
    keepOpen = false;
    firstChunk = Completer<void>();
    modelIds = ['m1', 'm2'];
    chatBody = null;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      requests.add('${req.method} ${req.uri.path}');
      final response = req.response;
      response.headers.contentType = ContentType.json;
      switch (req.uri.path) {
        case '/health':
          response.write(
            jsonEncode({
              'status': 'ok',
              'loaded': loaded,
              'model': 'test-model',
            }),
          );
        case '/v1/models':
          response.write(
            jsonEncode({
              'object': 'list',
              'data': [
                for (final id in modelIds) {'id': id},
              ],
            }),
          );
        case '/v1/chat/completions':
          final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map;
          chatBody = Map<String, dynamic>.from(body);
          if (body['stream'] == true && !jsonReply) {
            response.headers.contentType = ContentType.parse(
              'text/event-stream',
            );
            for (final piece in ['Hal', 'lo', '!']) {
              response.write(
                'data: ${jsonEncode({
                      'choices': [
                        {
                          'delta': {'content': piece},
                        },
                      ],
                    })}\n\n',
              );
            }
            if (keepOpen) {
              await response.flush();
              firstChunk.complete();
              // The client must close this stalled response; do not write
              // again after the test has shut down the server.
              return;
            }
            response.write('data: [DONE]\n\n');
          } else {
            response.write(
              jsonEncode({
                'choices': [
                  {
                    'message': {'role': 'assistant', 'content': 'Hallo!'},
                  },
                ],
                'usage': {'prompt_tokens': 3, 'completion_tokens': 8},
              }),
            );
          }
        default:
          response.statusCode = 404;
          response.write(jsonEncode({'error': 'not found'}));
      }
      await response.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
  });

  test('unconfigured engine is unavailable without a network call', () async {
    final engine = TarkhEngine();
    final availability = await engine.checkAvailability();
    expect(availability.available, isFalse);
    expect(availability.reason, contains('nicht konfiguriert'));
    expect(requests, isEmpty);
  });

  test('health and models are read from the server', () async {
    final engine = TarkhEngine(baseUrl: baseUrl);
    final availability = await engine.checkAvailability();
    expect(availability.available, isTrue);
    expect(await engine.models(), ['m1', 'm2']);
    final traffic = await engine.getTraffic();
    expect(traffic.bytesReceived, greaterThan(0));
  });

  test(
    'benchmark uses chat completions and reports tokens per second',
    () async {
      final engine = TarkhEngine(baseUrl: baseUrl);
      final result = await engine.benchmark(prompt: 'Hallo', maxTokens: 8);
      expect(result.success, isTrue);
      expect(result.outputTokens, 8);
      expect(result.tokensPerSecond, greaterThan(0));
      expect(requests, contains('POST /v1/chat/completions'));
    },
  );

  test('chat streams SSE tokens', () async {
    final engine = TarkhEngine(baseUrl: baseUrl);
    final tokens = <String>[];
    final reply = await engine.chat(
      prompt: 'Hallo',
      modelId: 'm2',
      history: const [
        {'role': 'user', 'content': 'Previous'},
        {'role': 'assistant', 'content': 'Previous answer'},
      ],
      systemPrompt: 'Sei kurz.',
      maxTokens: 8,
      onToken: tokens.add,
    );
    expect(reply, 'Hallo!');
    expect(tokens, ['Hal', 'lo', '!']);
    expect(chatBody?['model'], 'm2');
    final messages = chatBody?['messages'] as List;
    expect(
      messages.where((message) => message['content'] == 'Hallo'),
      hasLength(1),
    );
  });

  test('trailing /v1 and slash do not duplicate API paths', () async {
    final engine = TarkhEngine(baseUrl: '$baseUrl/v1///');
    expect(engine.baseUrl, baseUrl);
    expect((await engine.checkAvailability()).available, isTrue);
    expect(await engine.models(), ['m1', 'm2']);
    expect(requests, contains('GET /health'));
    expect(requests, contains('GET /v1/models'));
  });

  test(
    'explicit loaded:false is not marked available despite status ok',
    () async {
      loaded = false;
      final engine = TarkhEngine(baseUrl: baseUrl);
      expect((await engine.checkAvailability()).available, isFalse);
    },
  );

  test(
    'no arbitrary model selected when server exposes multiple models',
    () async {
      final engine = TarkhEngine(baseUrl: baseUrl);
      await expectLater(engine.chat(prompt: 'Hallo'), throwsStateError);
      expect(requests, isNot(contains('POST /v1/chat/completions')));
    },
  );

  test('a JSON completion works when the server does not stream', () async {
    jsonReply = true;
    final engine = TarkhEngine(baseUrl: baseUrl);
    final tokens = <String>[];
    expect(
      await engine.chat(prompt: 'Hallo', modelId: 'm1', onToken: tokens.add),
      'Hallo!',
    );
    expect(tokens, ['Hallo!']);
  });

  test('cancel closes active SSE request without reporting a crashed host',
      () async {
    keepOpen = true;
    final engine = TarkhEngine(baseUrl: baseUrl);
    final pending = engine.chat(prompt: 'Hallo', modelId: 'm1');
    // Attach the exception handler before closing to avoid an unhandled Future.
    final completion = expectLater(pending, throwsA(anything));
    await firstChunk.future.timeout(const Duration(seconds: 2));
    engine.cancel();
    await completion.timeout(const Duration(seconds: 2));
    expect((await engine.getTraffic()).activeConnections, 0);
    expect(await engine.getCrashedHosts(), isEmpty);
  });

  test(
    'unreachable server is unavailable and reported as crashed host',
    () async {
      final engine = TarkhEngine(baseUrl: 'http://127.0.0.1:1');
      final availability = await engine.checkAvailability();
      expect(availability.available, isFalse);
      final hosts = await engine.getCrashedHosts();
      expect(hosts, isNotEmpty);
      expect(hosts.first.name, 'Tarkh');
    },
  );
}
