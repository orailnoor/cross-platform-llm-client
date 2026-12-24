import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:privatelm_sdk/privatelm_sdk.dart';
import 'package:test/test.dart';

void main() {
  group('PrivateLmConfig', () {
    test('normalizes trailing slashes and /v1', () {
      expect(
        PrivateLmConfig(baseUrl: 'http://host:8080/').resolve('/health'),
        Uri.parse('http://host:8080/health'),
      );
      expect(
        PrivateLmConfig(baseUrl: 'http://host:8080/v1').v1Uri,
        Uri.parse('http://host:8080/v1'),
      );
      expect(
        PrivateLmConfig(baseUrl: 'http://host:8080/v1/').v1Uri,
        Uri.parse('http://host:8080/v1'),
      );
    });

    test('rejects empty and relative URLs', () {
      expect(() => PrivateLmConfig(baseUrl: '  '), throwsArgumentError);
      expect(() => PrivateLmConfig(baseUrl: 'localhost:8080'),
          throwsArgumentError);
    });

    test('sends the API key as a bearer header', () {
      expect(PrivateLmConfig(apiKey: ' secret ').headers['Authorization'],
          'Bearer secret');
      expect(PrivateLmConfig().headers, isEmpty);
    });
  });

  group('PrivateLmClient', () {
    test('health returns true on 200', () async {
      final client = PrivateLmClient(
        config: PrivateLmConfig(baseUrl: 'http://test:8080'),
        httpClient: MockClient((request) async {
          expect(request.url.path, '/health');
          return http.Response('{"status":"ok"}', 200);
        }),
      );
      expect(await client.health(), isTrue);
    });

    test('parses the model list', () async {
      final client = PrivateLmClient(
        config: PrivateLmConfig(baseUrl: 'http://test:8080'),
        httpClient: MockClient((request) async {
          expect(request.url.path, '/v1/models');
          return http.Response(
            jsonEncode({
              'object': 'list',
              'data': [
                {'id': 'qwen2.5-3b', 'owned_by': 'local', 'created': 1}
              ],
            }),
            200,
          );
        }),
      );
      final models = await client.models();
      expect(models, hasLength(1));
      expect(models.single.id, 'qwen2.5-3b');
      expect(models.single.ownedBy, 'local');
    });

    test('parses capabilities', () async {
      final client = PrivateLmClient(
        config: PrivateLmConfig(baseUrl: 'http://test:8080'),
        httpClient: MockClient((request) async => http.Response(
              jsonEncode({
                'server': 'AI Chat Local OpenAI API',
                'running': true,
                'model': 'gemma',
                'runtime': 'litert',
                'capabilities': {
                  'text': true,
                  'image': true,
                  'audio': true,
                  'streaming': true,
                  'gguf': false,
                },
              }),
              200,
            )),
      );
      final caps = await client.capabilities();
      expect(caps.running, isTrue);
      expect(caps.model, 'gemma');
      expect(caps.supportsVision, isTrue);
      expect(caps.supportsAudio, isTrue);
      expect(caps.supportsGguf, isFalse);
      expect(caps.supportsLiteRt, isTrue);
    });

    test('chat sends messages and parses the answer', () async {
      late Map<String, dynamic> sent;
      final client = PrivateLmClient(
        config: PrivateLmConfig(baseUrl: 'http://test:8080', apiKey: 'k'),
        httpClient: MockClient((request) async {
          expect(request.url.path, '/v1/chat/completions');
          expect(request.headers['Authorization'], 'Bearer k');
          sent = jsonDecode(request.body) as Map<String, dynamic>;
          return http.Response(
            jsonEncode({
              'id': 'chatcmpl-1',
              'object': 'chat.completion',
              'created': 1,
              'model': 'qwen',
              'choices': [
                {
                  'index': 0,
                  'message': {'role': 'assistant', 'content': 'Hi there'},
                  'finish_reason': 'stop',
                }
              ],
              'usage': {
                'prompt_tokens': 3,
                'completion_tokens': 2,
                'total_tokens': 5,
              },
            }),
            200,
          );
        }),
      );

      final result = await client.chat([
        ChatMessage.system('Be nice'),
        ChatMessage.user('Hello'),
      ], maxTokens: 64);

      expect(result.text, 'Hi there');
      expect(result.model, 'qwen');
      expect(result.finishReason, 'stop');
      expect(result.usage?.totalTokens, 5);
      expect(sent['stream'], isFalse);
      expect(sent['max_tokens'], 64);
      expect((sent['messages'] as List).first, {
        'role': 'system',
        'content': 'Be nice',
      });
    });

    test('multimodal messages become content parts', () {
      final message = ChatMessage(ChatRole.user, [
        const TextPart('What is this?'),
        ImagePart.bytes('image/png', [1, 2, 3]),
      ]);
      final json = message.toJson();
      final content = json['content'] as List;
      expect(content, hasLength(2));
      expect(content[0], {'type': 'text', 'text': 'What is this?'});
      expect((content[1] as Map)['type'], 'image_url');
      expect(
        (content[1] as Map)['image_url']['url'],
        'data:image/png;base64,${base64Encode([1, 2, 3])}',
      );
    });

    test('streams SSE chunks, split across byte chunks', () async {
      final payload = [
        'data: {"id":"c1","model":"qwen","choices":[{"index":0,"delta":{"content":"Hä"}}]}\n\n',
        'data: {"id":"c1","model":"qwen","choices":[{"index":0,"delta":{"content":"llo"},"finish_reason":"stop"}]}\n\n',
        'data: [DONE]\n\n',
      ].join();
      final bytes = utf8.encode(payload);
      // Split in the middle of the two-byte UTF-8 sequence for "ä".
      final cut = bytes.indexOf(0xC3) + 1;

      final client = PrivateLmClient(
        config: PrivateLmConfig(baseUrl: 'http://test:8080'),
        httpClient: MockClient.streaming((request, body) async {
          expect(request.url.path, '/v1/chat/completions');
          final bodyJson = jsonDecode(await body.bytesToString());
          expect(bodyJson['stream'], isTrue);
          final stream = Stream<List<int>>.fromIterable([
            bytes.sublist(0, cut),
            bytes.sublist(cut),
          ]);
          return http.StreamedResponse(stream, 200,
              headers: {'content-type': 'text/event-stream'});
        }),
      );

      final deltas = await client.chatStream([ChatMessage.user('Hi')]).toList();
      expect(deltas.map((delta) => delta.text).join(), 'Hällo');
      expect(deltas.first.model, 'qwen');
      expect(deltas.last.finishReason, 'stop');
      expect(deltas.last.isDone, isTrue);
    });

    test('maps HTTP errors to PrivateLmApiException', () async {
      final client = PrivateLmClient(
        config: PrivateLmConfig(baseUrl: 'http://test:8080'),
        httpClient: MockClient((request) async => http.Response(
              '{"error":"Unauthorized"}',
              401,
            )),
      );
      await expectLater(
        client.models(),
        throwsA(isA<PrivateLmApiException>()
            .having((error) => error.isUnauthorized, 'isUnauthorized', isTrue)
            .having((error) => error.message, 'message', 'Unauthorized')),
      );
    });

    test('reports the busy status', () async {
      final client = PrivateLmClient(
        config: PrivateLmConfig(baseUrl: 'http://test:8080'),
        httpClient: MockClient(
            (request) async => http.Response('{"error":"Model is busy"}', 429)),
      );
      await expectLater(
        client.chatText([ChatMessage.user('Hi')]),
        throwsA(isA<PrivateLmApiException>()
            .having((error) => error.isBusy, 'isBusy', isTrue)),
      );
    });

    test('wraps network failures', () async {
      final client = PrivateLmClient(
        config: PrivateLmConfig(baseUrl: 'http://test:8080'),
        httpClient: MockClient(
          (request) async => throw http.ClientException('refused'),
        ),
      );
      await expectLater(
        client.health(),
        throwsA(isA<PrivateLmConnectionException>()),
      );
    });
  });

  group('PrivateLmChatProvider', () {
    test('implements ChatProvider over the client', () async {
      final provider = PrivateLmChatProvider(
        client: PrivateLmClient(
          config: PrivateLmConfig(baseUrl: 'http://test:8080'),
          httpClient: MockClient((request) async {
            if (request.url.path == '/v1/models') {
              return http.Response(
                '{"data":[{"id":"m1"}]}',
                200,
              );
            }
            return http.Response(
              '{"id":"c","model":"m1","choices":[{"index":0,'
              '"message":{"role":"assistant","content":"ok"},'
              '"finish_reason":"stop"}]}',
              200,
            );
          }),
        ),
      );

      expect(provider, isA<ChatProvider>());
      expect(provider.id, 'privatelm');
      final models = await provider.listModels();
      expect(models.single.id, 'm1');

      final completion = await provider.completeChat(
        ChatRequest(messages: [ChatMessage.user('Hi')]),
      );
      expect(completion.text, 'ok');
    });
  });
}
