import 'dart:convert';
import 'dart:io';

import 'package:get/get.dart';

import '../../../core/constants.dart';
import '../../hive_service.dart';
import '../../tarkh_discovery_service.dart';
import '../runtime_engine.dart';

/// Runtime-Engine für einen Tarkh-Server (`quanta_core --server`).
///
/// Tarkh selbst läuft auf dem Gerät, das das Modell besitzt (Linux, Android,
/// iPad, Raspberry Pi, …) und stellt dort eine OpenAI-kompatible HTTP-API
/// bereit. Diese Engine ist der Client: sie prüft den Server, listet dessen
/// Modelle und benchmarkt sie. Dadurch können iPad und Android dasselbe
/// Modell nutzen, ohne es jeweils herunterzuladen – das Modell liegt nur
/// einmal auf dem Host-Gerät.
class TarkhEngine extends RuntimeEngine {
  TarkhEngine({String? baseUrl, String? apiKey})
      : _baseUrlOverride = baseUrl,
        _apiKeyOverride = apiKey;

  final String? _baseUrlOverride;
  final String? _apiKeyOverride;

  static const String defaultBaseUrl = 'http://127.0.0.1:8080';
  static const Duration _timeout = Duration(seconds: 5);

  /// Wird erhöht, wenn die Tarkh-Server-Einstellungen gespeichert wurden,
  /// damit abhängige UI-Bereiche (z. B. die Settings-Zeile) neu bauen.
  static final RxInt settingsRevision = 0.obs;

  /// Das Modell, das zuletzt über Tarkh geladen wurde (für die Modellliste).
  static final RxString loadedModelName = ''.obs;

  /// Gemessene Geschwindigkeit der letzten Tarkh-Generierung.
  static final RxDouble lastTokensPerSecond = 0.0.obs;
  static const Duration _generationTimeout = Duration(minutes: 3);

  int _bytesSent = 0;
  int _bytesReceived = 0;
  double _lastSpeed = 0;
  DateTime? _lastActivityAt;
  String? _lastError;
  DateTime? _lastErrorAt;
  int _activeConnections = 0;

  HiveService? get _hive =>
      Get.isRegistered<HiveService>() ? Get.find<HiveService>() : null;

  String get baseUrl {
    final override = _baseUrlOverride?.trim();
    if (override != null && override.isNotEmpty) {
      return _stripTrailingSlash(override);
    }
    final stored =
        _hive?.getSetting<String>(AppConstants.keyTarkhServerUrl)?.trim();
    if (stored != null && stored.isNotEmpty) {
      return _stripTrailingSlash(stored);
    }
    return '';
  }

  String get apiKey {
    final override = _apiKeyOverride?.trim();
    if (override != null && override.isNotEmpty) return override;
    return _hive?.getSetting<String>(AppConstants.keyTarkhServerKey)?.trim() ??
        '';
  }

  static String _stripTrailingSlash(String url) =>
      url.endsWith('/') ? url.substring(0, url.length - 1) : url;

  @override
  String get id => 'tarkh';

  @override
  String get name => 'Tarkh';

  @override
  List<String> get platforms => const [
        'android',
        'ipados',
        'ios',
        'linux',
        'macos',
        'windows',
      ];

  @override
  RuntimeType get type => RuntimeType.text;

  @override
  String get version => 'quanta_core';

  Uri _uri(String path) => Uri.parse('$baseUrl$path');

  Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    Map<String, dynamic>? body,
    Duration timeout = _timeout,
  }) async {
    if (baseUrl.isEmpty) {
      throw StateError('Tarkh-Server nicht konfiguriert.');
    }
    final uri = _uri(path);
    final client = HttpClient()..connectionTimeout = timeout;
    _activeConnections++;
    try {
      final request = await client.openUrl(method, uri).timeout(timeout);
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      if (apiKey.isNotEmpty) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $apiKey');
      }
      if (body != null) {
        final payload = utf8.encode(jsonEncode(body));
        request.headers.contentType = ContentType.json;
        request.contentLength = payload.length;
        request.add(payload);
        _bytesSent += payload.length;
      }
      final response = await request.close().timeout(timeout);
      final bytes = <int>[];
      await for (final chunk in response.timeout(timeout)) {
        bytes.addAll(chunk);
      }
      _bytesReceived += bytes.length;
      _lastActivityAt = DateTime.now();
      final text = utf8.decode(bytes, allowMalformed: true);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        _recordError('HTTP ${response.statusCode}: $text');
        throw HttpException('HTTP ${response.statusCode}: $text', uri: uri);
      }
      _lastError = null;
      _lastErrorAt = null;
      if (text.trim().isEmpty) return const <String, dynamic>{};
      final decoded = jsonDecode(text);
      return decoded is Map<String, dynamic>
          ? decoded
          : <String, dynamic>{'data': decoded};
    } catch (e) {
      _recordError('$e');
      rethrow;
    } finally {
      _activeConnections--;
      client.close(force: true);
    }
  }

  void _recordError(String message) {
    _lastError = message;
    _lastErrorAt = DateTime.now();
  }

  /// `/health` des Tarkh-Servers (Status, Modell, geladene Worker).
  Future<Map<String, dynamic>> health() => _request('GET', '/health');

  /// Stellt sicher, dass ein Tarkh-Server bekannt ist: erst die gespeicherte
  /// Adresse, sonst automatische Suche im lokalen Netz. Gibt die Basis-URL
  /// zurück oder null, wenn kein Server erreichbar ist.
  Future<String?> ensureServer() async {
    final current = baseUrl;
    if (current.isNotEmpty) {
      try {
        await health();
        return current;
      } catch (e) {
        // Antwortet der Server überhaupt? Dann Adresse behalten (z. B. 401,
        // damit der API-Key nachgefragt werden kann).
        if ('$e'.contains('HTTP ')) return current;
      }
    }
    final peers = await TarkhDiscoveryService().scan();
    if (peers.isEmpty) return null;
    final url = peers.first.url;
    await _hive?.setSetting(AppConstants.keyTarkhServerUrl, url);
    settingsRevision.value++;
    return url;
  }

  /// Alle Modelle, die der Tarkh-Host anbietet, inkl. solcher, die auf diesem
  /// Gerät gar nicht heruntergeladen sind.
  Future<List<String>> models() async {
    final json = await _request('GET', '/v1/models');
    final data = json['data'];
    if (data is! List) return const <String>[];
    return data
        .whereType<Map>()
        .map((entry) => '${entry['id'] ?? ''}')
        .where((id) => id.isNotEmpty)
        .toList();
  }

  @override
  Future<RuntimeAvailability> checkAvailability() async {
    if (baseUrl.isEmpty) {
      return const RuntimeAvailability.unavailable(
        'Tarkh-Server nicht konfiguriert (Einstellungen → Tarkh server).',
      );
    }
    try {
      final json = await _request('GET', '/health');
      final status = '${json['status'] ?? ''}'.toLowerCase();
      if (json['loaded'] == true || status == 'ok') {
        return const RuntimeAvailability.available();
      }
      if (status.isNotEmpty) {
        return RuntimeAvailability.unavailable(
          'Tarkh-Server läuft, Modell nicht bereit ($status).',
        );
      }
      return const RuntimeAvailability.available();
    } on HttpException catch (e) {
      if (e.message.startsWith('HTTP 404')) {
        // Ältere quanta_core-Versionen haben kein /health – /v1/models genügt.
        try {
          await models();
          return const RuntimeAvailability.available();
        } catch (inner) {
          return RuntimeAvailability.unavailable(
            'Tarkh-Server nicht erreichbar ($baseUrl): $inner',
          );
        }
      }
      return RuntimeAvailability.unavailable(
        'Tarkh-Server nicht erreichbar ($baseUrl): ${e.message}',
      );
    } catch (e) {
      return RuntimeAvailability.unavailable(
        'Tarkh-Server nicht erreichbar ($baseUrl): $e',
      );
    }
  }

  @override
  Future<BenchmarkResult> benchmark({
    required String prompt,
    int maxTokens = 64,
  }) async {
    final availability = await checkAvailability();
    if (!availability.available) {
      return BenchmarkResult(
        success: false,
        error: availability.reason ?? 'Tarkh nicht verfügbar',
      );
    }
    String? model;
    try {
      final available = await models();
      if (available.isNotEmpty) model = available.first;
    } catch (_) {
      // Modellliste ist optional; der Server nimmt auch den Standard.
    }
    final stopwatch = Stopwatch()..start();
    try {
      final json = await _request(
        'POST',
        '/v1/chat/completions',
        body: {
          if (model != null) 'model': model,
          'messages': [
            {'role': 'user', 'content': prompt},
          ],
          'max_tokens': maxTokens,
          'stream': false,
        },
        timeout: _generationTimeout,
      );
      stopwatch.stop();
      final usage = json['usage'];
      final completionTokens =
          usage is Map ? (usage['completion_tokens'] as num?)?.toInt() ?? 0 : 0;
      final promptTokens =
          usage is Map ? (usage['prompt_tokens'] as num?)?.toInt() ?? 0 : 0;
      final seconds = stopwatch.elapsedMilliseconds / 1000.0;
      _lastSpeed =
          seconds > 0 && completionTokens > 0 ? completionTokens / seconds : 0;
      lastTokensPerSecond.value = _lastSpeed;
      return BenchmarkResult(
        success: true,
        inputTokens: promptTokens,
        outputTokens: completionTokens,
        latencyMs: stopwatch.elapsedMilliseconds.toDouble(),
        tokensPerSecond: _lastSpeed,
        at: DateTime.now(),
      );
    } catch (e) {
      stopwatch.stop();
      return BenchmarkResult(
        success: false,
        error: 'Tarkh-Benchmark fehlgeschlagen: $e',
        latencyMs: stopwatch.elapsedMilliseconds.toDouble(),
      );
    }
  }

  /// Chat-Generierung über den Tarkh-Server (OpenAI-kompatibel, SSE).
  ///
  /// Das Modell kann auf diesem Gerät oder auf einem anderen Gerät im LAN
  /// liegen – der Aufrufer merkt keinen Unterschied.
  Future<String> chat({
    required String prompt,
    String systemPrompt = '',
    List<Map<String, String>> history = const [],
    int maxTokens = 512,
    double temperature = 0.7,
    void Function(String token)? onToken,
  }) async {
    if (baseUrl.isEmpty) {
      final server = await ensureServer();
      if (server == null) {
        throw StateError('Kein Tarkh-Server im Netzwerk gefunden.');
      }
    }
    String? model =
        _hive?.getSetting<String>(AppConstants.keyTarkhModelId)?.trim();
    if (model == null || model.isEmpty) {
      final available = await models();
      if (available.isNotEmpty) model = available.first;
    }
    final messages = <Map<String, String>>[
      if (systemPrompt.trim().isNotEmpty)
        {'role': 'system', 'content': systemPrompt},
      ...history,
      {'role': 'user', 'content': prompt},
    ];

    final uri = _uri('/v1/chat/completions');
    final client = HttpClient()..connectionTimeout = _timeout;
    final stopwatch = Stopwatch()..start();
    final buffer = StringBuffer();
    var tokenCount = 0;
    _activeConnections++;
    try {
      final request = await client.postUrl(uri).timeout(_timeout);
      request.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
      if (apiKey.isNotEmpty) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $apiKey');
      }
      final payload = utf8.encode(jsonEncode({
        if (model != null) 'model': model,
        'messages': messages,
        'max_tokens': maxTokens,
        'temperature': temperature,
        'stream': true,
      }));
      request.headers.contentType = ContentType.json;
      request.contentLength = payload.length;
      request.add(payload);
      _bytesSent += payload.length;

      final response = await request.close().timeout(_timeout);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final body = await utf8.decoder.bind(response).join();
        _recordError('HTTP ${response.statusCode}: $body');
        throw HttpException('HTTP ${response.statusCode}: $body', uri: uri);
      }
      final lines = response
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .timeout(_generationTimeout);
      await for (final line in lines) {
        _bytesReceived += line.length;
        if (!line.startsWith('data:')) continue;
        final data = line.substring(5).trim();
        if (data.isEmpty || data == '[DONE]') continue;
        final decoded = jsonDecode(data);
        if (decoded is! Map) continue;
        final error = decoded['error'];
        if (error != null) {
          throw StateError('Tarkh: $error');
        }
        final choices = decoded['choices'];
        if (choices is! List || choices.isEmpty) continue;
        final choice = choices.first;
        final delta = choice is Map ? choice['delta'] : null;
        final content = delta is Map ? delta['content'] : null;
        if (content is String && content.isNotEmpty) {
          tokenCount++;
          buffer.write(content);
          onToken?.call(content);
        }
      }
      _lastActivityAt = DateTime.now();
      _lastError = null;
      _lastErrorAt = null;
      final seconds = stopwatch.elapsedMilliseconds / 1000.0;
      _lastSpeed = seconds > 0 && tokenCount > 0 ? tokenCount / seconds : 0;
      lastTokensPerSecond.value = _lastSpeed;
      if (buffer.isEmpty) {
        throw StateError('Tarkh hat keine Antwort geliefert.');
      }
      return buffer.toString();
    } catch (e) {
      _recordError('$e');
      rethrow;
    } finally {
      _activeConnections--;
      client.close(force: true);
    }
  }

  @override
  Future<TrafficStats> getTraffic() async {
    const bytesPerToken = 4.5;
    return TrafficStats(
      bytesSent: _bytesSent,
      bytesReceived: _bytesReceived,
      liveSendBps: _lastSpeed * bytesPerToken,
      liveRecvBps: _lastSpeed * bytesPerToken,
      activeConnections: _activeConnections,
      lastActivityAt: _lastActivityAt,
    );
  }

  @override
  Future<List<CrashHost>> getCrashedHosts() async {
    final error = _lastError;
    final at = _lastErrorAt;
    if (error == null || at == null || baseUrl.isEmpty) return const [];
    // Nur aktuelle Fehler melden; alte Verbindungsabbrüche verfallen.
    if (DateTime.now().difference(at).inMinutes > 10) return const [];
    final uri = _uri('/');
    return [
      CrashHost(
        host: uri.hasPort ? '${uri.host}:${uri.port}' : uri.host,
        name: 'Tarkh',
        lastCrashAt: at,
        message: error,
      ),
    ];
  }
}
