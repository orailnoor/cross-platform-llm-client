import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/runtimes/engines/tarkh_engine.dart';

void main() {
  late HttpServer server;
  late String baseUrl;
  final requests = <String>[];

  setUp(() async {
    requests.clear();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      requests.add('${req.method} ${req.uri.path}');
      final response = req.response;
      response.headers.contentType = ContentType.json;
      switch (req.uri.path) {
        case '/health':
          response.write(jsonEncode({
            'status': 'ok',
            'loaded': true,
            'model': 'test-model',
          }));
        case '/v1/models':
          response.write(jsonEncode({
            'object': 'list',
            'data': [
              {'id': 'm1'},
              {'id': 'm2'},
            ],
          }));
        case '/v1/chat/completions':
          final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map;
          if (body['stream'] == true) {
            response.headers.contentType =
                ContentType.parse('text/event-stream');
            for (final piece in ['Hal', 'lo', '!']) {
              response.write('data: ${jsonEncode({
                    'choices': [
                      {
                        'delta': {'content': piece},
                      },
                    ],
                  })}\n\n');
            }
            response.write('data: [DONE]\n\n');
          } else {
            response.write(jsonEncode({
              'choices': [
                {
                  'message': {'role': 'assistant', 'content': 'Hallo!'},
                },
              ],
              'usage': {'prompt_tokens': 3, 'completion_tokens': 8},
            }));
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

  test('benchmark uses chat completions and reports tokens per second',
      () async {
    final engine = TarkhEngine(baseUrl: baseUrl);
    final result = await engine.benchmark(prompt: 'Hallo', maxTokens: 8);
    expect(result.success, isTrue);
    expect(result.outputTokens, 8);
    expect(result.tokensPerSecond, greaterThan(0));
    expect(requests, contains('POST /v1/chat/completions'));
  });

  test('chat streams SSE tokens', () async {
    final engine = TarkhEngine(baseUrl: baseUrl);
    final tokens = <String>[];
    final reply = await engine.chat(
      prompt: 'Hallo',
      systemPrompt: 'Sei kurz.',
      maxTokens: 8,
      onToken: tokens.add,
    );
    expect(reply, 'Hallo!');
    expect(tokens, ['Hal', 'lo', '!']);
  });

  test('unreachable server is unavailable and reported as crashed host',
      () async {
    final engine = TarkhEngine(baseUrl: 'http://127.0.0.1:1');
    final availability = await engine.checkAvailability();
    expect(availability.available, isFalse);
    final hosts = await engine.getCrashedHosts();
    expect(hosts, isNotEmpty);
    expect(hosts.first.name, 'Tarkh');
  });
}
