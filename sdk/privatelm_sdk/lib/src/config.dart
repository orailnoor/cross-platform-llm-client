/// Configuration for talking to a PrivateLM instance.
///
/// The app serves an OpenAI-compatible API (default port 8080). Point
/// [baseUrl] at the address shown in the app's Server screen:
///
/// - same device: `http://127.0.0.1:8080`
/// - another device on the LAN: `http://192.168.1.42:8080`
///
/// A trailing `/v1` is accepted and stripped, so both
/// `http://host:8080` and `http://host:8080/v1` work.
class PrivateLmConfig {
  PrivateLmConfig({
    String baseUrl = 'http://127.0.0.1:8080',
    this.apiKey,
    this.requestTimeout = const Duration(minutes: 5),
    this.connectTimeout = const Duration(seconds: 15),
  }) : baseUri = _normalize(baseUrl);

  /// Root URL of the PrivateLM server, without `/v1`.
  final Uri baseUri;

  /// Key configured in the app's Server screen. Optional when the server
  /// does not require one (loopback access without a key).
  final String? apiKey;

  /// Timeout for a whole request, including long generations.
  final Duration requestTimeout;

  /// Timeout for establishing the connection.
  final Duration connectTimeout;

  /// OpenAI-compatible base, e.g. `http://host:8080/v1`.
  Uri get v1Uri => resolve('/v1');

  /// Resolves a server path such as `/health` against [baseUri].
  Uri resolve(String path) {
    final suffix = path.startsWith('/') ? path : '/$path';
    return baseUri.replace(path: '${baseUri.path}$suffix');
  }

  /// Headers sent with every request.
  Map<String, String> get headers => {
        if (apiKey != null && apiKey!.trim().isNotEmpty)
          'Authorization': 'Bearer ${apiKey!.trim()}',
      };

  PrivateLmConfig copyWith({
    String? baseUrl,
    String? apiKey,
    Duration? requestTimeout,
    Duration? connectTimeout,
  }) =>
      PrivateLmConfig(
        baseUrl: baseUrl ?? baseUri.toString(),
        apiKey: apiKey ?? this.apiKey,
        requestTimeout: requestTimeout ?? this.requestTimeout,
        connectTimeout: connectTimeout ?? this.connectTimeout,
      );

  static Uri _normalize(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(raw, 'baseUrl', 'Must not be empty');
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      throw ArgumentError.value(
        raw,
        'baseUrl',
        'Expected an absolute URL such as http://127.0.0.1:8080',
      );
    }
    if (uri.scheme != 'http' && uri.scheme != 'https') {
      throw ArgumentError.value(
        raw,
        'baseUrl',
        'Only http and https are supported',
      );
    }
    var path = uri.path;
    while (path.endsWith('/')) {
      path = path.substring(0, path.length - 1);
    }
    if (path.endsWith('/v1')) {
      path = path.substring(0, path.length - 3);
    }
    return uri.replace(path: path);
  }

  @override
  String toString() => 'PrivateLmConfig($baseUri)';
}
