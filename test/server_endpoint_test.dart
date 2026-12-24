import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/core/server_endpoint.dart';

void main() {
  test('normalizes LAN and reverse proxy endpoints', () {
    expect(
      normalizeServerEndpoint(' 192.168.1.5:3773/ '),
      'http://192.168.1.5:3773',
    );
    expect(
      normalizeServerEndpoint('https://host.example/t3/'),
      'https://host.example/t3',
    );
    expect(normalizeServerEndpoint('', stripOpenAiSuffix: true), '');
    expect(
      normalizeServerEndpoint(
        'https://host.example/tarkh/v1/',
        stripOpenAiSuffix: true,
      ),
      'https://host.example/tarkh',
    );
  });

  test('rejects invalid endpoints and embedded credentials', () {
    for (final value in [
      'ftp://host.example',
      'http://',
      'http://me:password@host.example',
      'https://host.example?token=bad',
      'https://host.example/#token',
      'https://host.example:70000',
      'https://host example',
    ]) {
      expect(
        () => normalizeServerEndpoint(value),
        throwsFormatException,
        reason: value,
      );
    }
  });
}
