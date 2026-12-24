import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/openai_compatible_endpoint.dart';

void main() {
  test('preserves reverse proxy base path and handles full endpoint', () {
    final endpoint = OpenAICompatibleEndpoint.parse(
      ' https://example.com/router/v1/chat/completions/// ',
    );
    expect(endpoint.chatCompletions.path, '/router/v1/chat/completions');
    expect(endpoint.models.path, '/router/v1/models');
  });

  test('rejects credentials and query parameters in endpoint URL', () {
    expect(
      () => OpenAICompatibleEndpoint.parse('https://user:pass@example.com/v1'),
      throwsFormatException,
    );
    expect(
      () => OpenAICompatibleEndpoint.parse('https://example.com/v1?key=x'),
      throwsFormatException,
    );
  });

  test('discovers deduplicated IDs from a no-auth local endpoint', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    String? method;
    String? path;
    String? authorization;
    server.listen((request) async {
      method = request.method;
      path = request.uri.path;
      authorization = request.headers.value(HttpHeaders.authorizationHeader);
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode({
          'data': [
            {'id': 'beta'},
            {'id': 'alpha'},
            {'id': 'beta'},
            {'id': ''},
          ],
        }),
      );
      await request.response.close();
    });
    final endpoint = OpenAICompatibleEndpoint.parse(
      'http://127.0.0.1:${server.port}/v1',
    );
    expect(await endpoint.discoverModels(), ['alpha', 'beta']);
    expect(method, 'GET');
    expect(path, '/v1/models');
    expect(authorization, isNull);
  });
}
