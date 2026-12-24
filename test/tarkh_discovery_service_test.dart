import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/tarkh_discovery_service.dart';

void main() {
  late HttpServer server;
  late bool genericHealth;

  setUp(() async {
    genericHealth = false;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final response = req.response;
      response.headers.contentType = ContentType.json;
      if (req.uri.path == '/health') {
        response.write(
          jsonEncode({
            'status': 'ok',
            if (!genericHealth) 'model': 'test-model',
            if (!genericHealth) 'loaded': true,
          }),
        );
      } else {
        response.statusCode = 404;
        response.write(jsonEncode({'error': 'not found'}));
      }
      await response.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
  });

  test('finds a Tarkh server on the given host and port', () async {
    final peers = await TarkhDiscoveryService().scan(
      hosts: const ['127.0.0.1'],
      port: server.port,
      timeout: const Duration(seconds: 2),
    );
    expect(peers, hasLength(1));
    expect(peers.first.host, '127.0.0.1');
    expect(peers.first.port, server.port);
    expect(peers.first.model, 'test-model');
    expect(peers.first.loaded, isTrue);
    expect(peers.first.url, 'http://127.0.0.1:${server.port}');
  });

  test('generic health endpoint is not a Tarkh server', () async {
    genericHealth = true;
    final peers = await TarkhDiscoveryService().scan(
      hosts: const ['127.0.0.1'],
      port: server.port,
      timeout: const Duration(seconds: 2),
    );
    expect(peers, isEmpty);
  });

  test('ignores hosts where nothing listens', () async {
    final peers = await TarkhDiscoveryService().scan(
      hosts: const ['127.0.0.2'],
      port: server.port,
      timeout: const Duration(milliseconds: 300),
    );
    expect(peers, isEmpty);
  });
}
