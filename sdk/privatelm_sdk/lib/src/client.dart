import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'config.dart';
import 'errors.dart';
import 'models.dart';
import 'sse.dart';

/// Talks to a running PrivateLM instance over its OpenAI-compatible API.
///
/// Start the server in the app (Server screen), then:
///
/// ```dart
/// final client = PrivateLmClient(
///   config: PrivateLmConfig(baseUrl: 'http://127.0.0.1:8080'),
/// );
/// final reply = await client.chatText([
///   ChatMessage.user('Hello!'),
/// ]);
/// ```
class PrivateLmClient {
  PrivateLmClient({PrivateLmConfig? config, http.Client? httpClient})
      : config = config ?? PrivateLmConfig(),
        _http = httpClient ?? http.Client(),
        _ownsHttpClient = httpClient == null;

  final PrivateLmConfig config;
  final http.Client _http;
  final bool _ownsHttpClient;

  /// True when the server is reachable and reports healthy.
  Future<bool> health() async {
    final response = await _send(() => _http.get(config.resolve('/health')));
    return response.statusCode >= 200 && response.statusCode < 300;
  }

  /// The model currently loaded in the app (empty when none is loaded).
  Future<List<ChatModel>> models() async {
    final json = await _getJson('/v1/models');
    final data = json['data'];
    if (data is! List) return const [];
    return data
        .whereType<Map>()
        .map((item) => ChatModel.fromJson(item.cast<String, dynamic>()))
        .where((model) => model.id.isNotEmpty)
        .toList(growable: false);
  }

  /// Capabilities of the running server (text, vision, audio, streaming).
  Future<ServerCapabilities> capabilities() async =>
      ServerCapabilities.fromJson(await _getJson('/v1/server/capabilities'));

  /// Sends a chat request and returns the complete answer.
  ///
  /// [model] is optional: the server always uses the loaded model, but some
  /// clients require a name to be present.
  Future<ChatCompletion> chat(
    List<ChatMessage> messages, {
    String? model,
    int? maxTokens,
    List<String>? stop,
    double? temperature,
  }) async {
    final body = _chatBody(messages, model, maxTokens, stop, temperature)
      ..['stream'] = false;
    final json = await _postJson('/v1/chat/completions', body);
    final choice = _firstChoice(json);
    final message = choice['message'];
    return ChatCompletion(
      id: '${json['id'] ?? ''}',
      model: '${json['model'] ?? model ?? ''}',
      created: (json['created'] as num?)?.toInt(),
      text: message is Map ? '${message['content'] ?? ''}' : '',
      finishReason: choice['finish_reason'] as String?,
      usage: _usage(json),
    );
  }

  /// Convenience wrapper around [chat] that only returns the text.
  Future<String> chatText(
    List<ChatMessage> messages, {
    String? model,
    int? maxTokens,
    List<String>? stop,
    double? temperature,
  }) async =>
      (await chat(
        messages,
        model: model,
        maxTokens: maxTokens,
        stop: stop,
        temperature: temperature,
      ))
          .text;

  /// Streams a chat answer token by token.
  Stream<ChatDelta> chatStream(
    List<ChatMessage> messages, {
    String? model,
    int? maxTokens,
    List<String>? stop,
    double? temperature,
  }) =>
      _stream(
        '/v1/chat/completions',
        _chatBody(messages, model, maxTokens, stop, temperature),
      );

  /// Convenience wrapper around [chatStream] that only emits text.
  Stream<String> chatTextStream(
    List<ChatMessage> messages, {
    String? model,
    int? maxTokens,
    List<String>? stop,
    double? temperature,
  }) =>
      chatStream(
        messages,
        model: model,
        maxTokens: maxTokens,
        stop: stop,
        temperature: temperature,
      ).map((delta) => delta.text).where((text) => text.isNotEmpty);

  /// Raw text completion (the `/v1/completions` endpoint).
  Future<String> complete(
    String prompt, {
    String? model,
    int? maxTokens,
    List<String>? stop,
  }) async {
    final json = await _postJson('/v1/completions', {
      'prompt': prompt,
      'stream': false,
      if (model != null) 'model': model,
      if (maxTokens != null) 'max_tokens': maxTokens,
      if (stop != null && stop.isNotEmpty) 'stop': stop,
    });
    final choice = _firstChoice(json);
    return '${choice['text'] ?? ''}';
  }

  /// Streams a raw text completion.
  Stream<String> completeStream(
    String prompt, {
    String? model,
    int? maxTokens,
    List<String>? stop,
  }) async* {
    final body = {
      'prompt': prompt,
      'stream': true,
      if (model != null) 'model': model,
      if (maxTokens != null) 'max_tokens': maxTokens,
      if (stop != null && stop.isNotEmpty) 'stop': stop,
    };
    await for (final delta in _stream('/v1/completions', body)) {
      if (delta.text.isNotEmpty) yield delta.text;
    }
  }

  /// Releases the underlying HTTP client (only if this SDK created it).
  void close() {
    if (_ownsHttpClient) _http.close();
  }

  // ── internals ──────────────────────────────────────────────────────────

  Map<String, dynamic> _chatBody(
    List<ChatMessage> messages,
    String? model,
    int? maxTokens,
    List<String>? stop,
    double? temperature,
  ) =>
      {
        'messages': messages.map((message) => message.toJson()).toList(),
        if (model != null && model.isNotEmpty) 'model': model,
        if (maxTokens != null) 'max_tokens': maxTokens,
        if (stop != null && stop.isNotEmpty) 'stop': stop,
        if (temperature != null) 'temperature': temperature,
      };

  Map<String, dynamic> _firstChoice(Map<String, dynamic> json) {
    final choices = json['choices'];
    if (choices is List && choices.isNotEmpty && choices.first is Map) {
      return (choices.first as Map).cast<String, dynamic>();
    }
    return const {};
  }

  ChatUsage? _usage(Map<String, dynamic> json) {
    final usage = json['usage'];
    return usage is Map
        ? ChatUsage.fromJson(usage.cast<String, dynamic>())
        : null;
  }

  Future<Map<String, dynamic>> _getJson(String path) async {
    final response = await _send(() => _http.get(
          config.resolve(path),
          headers: config.headers,
        ));
    return _decode(response);
  }

  Future<Map<String, dynamic>> _postJson(
    String path,
    Map<String, dynamic> body,
  ) async {
    final response = await _send(() => _http.post(
          config.resolve(path),
          headers: {
            ...config.headers,
            'Content-Type': 'application/json',
          },
          body: jsonEncode(body),
        ));
    return _decode(response);
  }

  Future<http.Response> _send(
    Future<http.Response> Function() request,
  ) async {
    try {
      return await request().timeout(config.requestTimeout);
    } on TimeoutException catch (error) {
      throw PrivateLmConnectionException(
        'Request to ${config.baseUri} timed out',
        cause: error,
      );
    } on http.ClientException catch (error) {
      throw PrivateLmConnectionException(
        'Could not reach ${config.baseUri}',
        cause: error,
      );
    }
  }

  Map<String, dynamic> _decode(http.Response response) {
    final text = utf8.decode(response.bodyBytes, allowMalformed: true);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _apiError(response.statusCode, text);
    }
    if (text.trim().isEmpty) return const {};
    final decoded = jsonDecode(text);
    if (decoded is! Map) {
      throw PrivateLmApiException(
        response.statusCode,
        'Expected a JSON object',
        body: text,
      );
    }
    return decoded.cast<String, dynamic>();
  }

  PrivateLmApiException _apiError(int statusCode, String body) {
    String message;
    switch (statusCode) {
      case 401:
      case 403:
        message = 'Unauthorized: check the API key';
      case 404:
        message = 'Not found: is the server running and the URL correct?';
      case 429:
        message = 'The model is busy with another request';
      default:
        message = 'Request failed with HTTP $statusCode';
    }
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map && decoded['error'] is String) {
        message = decoded['error'] as String;
      } else if (decoded is Map &&
          decoded['error'] is Map &&
          decoded['error']['message'] is String) {
        message = decoded['error']['message'] as String;
      }
    } catch (_) {
      // Not JSON: keep the generic message.
    }
    return PrivateLmApiException(statusCode, message, body: body);
  }

  Stream<ChatDelta> _stream(
    String path,
    Map<String, dynamic> body,
  ) async* {
    final request = http.Request('POST', config.resolve(path))
      ..headers.addAll({
        ...config.headers,
        'Content-Type': 'application/json',
        'Accept': 'text/event-stream',
      })
      ..body = jsonEncode({...body, 'stream': true});

    http.StreamedResponse response;
    try {
      response = await _http.send(request).timeout(config.requestTimeout);
    } on TimeoutException catch (error) {
      throw PrivateLmConnectionException(
        'Request to ${config.baseUri} timed out',
        cause: error,
      );
    } on http.ClientException catch (error) {
      throw PrivateLmConnectionException(
        'Could not reach ${config.baseUri}',
        cause: error,
      );
    }

    if (response.statusCode < 200 || response.statusCode >= 300) {
      final text = await response.stream.bytesToString();
      throw _apiError(response.statusCode, text);
    }

    String? id;
    String? model;
    await for (final line in sseLines(response.stream)) {
      if (line.isEmpty || line.startsWith(':')) continue;
      if (!line.startsWith('data:')) continue;
      final data = line.substring(5).trim();
      if (data.isEmpty) continue;
      if (data == '[DONE]') break;

      final decoded = jsonDecode(data);
      if (decoded is! Map) continue;
      final json = decoded.cast<String, dynamic>();

      final error = json['error'];
      if (error != null) {
        final message = error is Map
            ? '${error['message'] ?? 'Generation failed'}'
            : '$error';
        throw PrivateLmApiException(500, message, body: data);
      }

      id = '${json['id'] ?? id ?? ''}';
      model = '${json['model'] ?? model ?? ''}';
      final choice = _firstChoice(json);
      final delta = choice['delta'];
      final text = delta is Map
          ? '${delta['content'] ?? ''}'
          : '${choice['text'] ?? ''}';
      final finishReason = choice['finish_reason'] as String?;
      if (text.isEmpty && finishReason == null) continue;
      yield ChatDelta(
        text: text,
        id: id.isEmpty ? null : id,
        model: model.isEmpty ? null : model,
        finishReason: finishReason,
      );
    }
  }
}
