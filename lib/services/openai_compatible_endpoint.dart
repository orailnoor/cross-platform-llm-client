import 'dart:convert';

import 'package:http/http.dart' as http;

/// The shared URL contract for custom OpenAI-compatible servers and model lists.
/// Accept a base URL or the pasted full /chat/completions or /models endpoint.
class OpenAICompatibleEndpoint {
  final Uri base;

  const OpenAICompatibleEndpoint._(this.base);

  factory OpenAICompatibleEndpoint.parse(String input) {
    final uri = Uri.tryParse(input.trim());
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw const FormatException('Enter a valid HTTP(S) API base URL.');
    }
    final path = uri.path
        .replaceFirst(RegExp(r'/+$'), '')
        .replaceFirst(RegExp(r'/(?:chat/completions|models)$'), '');
    return OpenAICompatibleEndpoint._(uri.replace(path: path));
  }

  Uri get chatCompletions =>
      base.replace(path: '${base.path}/chat/completions');
  Uri get models => base.replace(path: '${base.path}/models');

  /// List models without making a generation request (no tokens billed).
  Future<List<String>> discoverModels({
    String apiKey = '',
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final client = http.Client();
    try {
      final request = http.Request('GET', models)..followRedirects = false;
      request.headers['Accept'] = 'application/json';
      if (apiKey.trim().isNotEmpty) {
        request.headers['Authorization'] = 'Bearer ${apiKey.trim()}';
      }
      final response = await client.send(request).timeout(timeout);
      if (response.statusCode != 200) {
        throw StateError('Model list returned HTTP ${response.statusCode}.');
      }
      final body = await response.stream.bytesToString().timeout(timeout);
      final data = jsonDecode(body);
      if (data is! Map || data['data'] is! List) {
        throw const FormatException(
          'Server did not return an OpenAI model list.',
        );
      }
      final ids = (data['data'] as List)
          .whereType<Map>()
          .map((model) => model['id'])
          .whereType<String>()
          .map((id) => id.trim())
          .where((id) => id.isNotEmpty)
          .toSet()
          .toList()
        ..sort();
      return ids;
    } finally {
      client.close();
    }
  }
}
