import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Ein Tarkh-Server, der im lokalen Netz gefunden wurde.
class TarkhPeer {
  final String host;
  final int port;
  final String model;
  final bool loaded;

  const TarkhPeer({
    required this.host,
    required this.port,
    this.model = '',
    this.loaded = false,
  });

  String get url => Uri(scheme: 'http', host: host, port: port).toString();

  @override
  String toString() => url;
}

/// Sucht Tarkh-Server (quanta_core) im lokalen Netz.
///
/// Es gibt kein zentrales Verzeichnis: die App probiert Port [port] auf allen
/// Adressen des eigenen /24-Netzes (und localhost) und erkennt Tarkh an der
/// Antwort von `/health`. Das passiert nur auf ausdrücklichen Wunsch bzw.
/// beim Öffnen der Tarkh-Einstellungen.
class TarkhDiscoveryService {
  static const int defaultPort = 8080;

  Future<List<TarkhPeer>> scan({
    int port = defaultPort,
    Duration timeout = const Duration(milliseconds: 500),
    int concurrency = 32,
    Iterable<String>? hosts,
  }) async {
    if (concurrency < 1) throw ArgumentError.value(concurrency, 'concurrency');
    final targets = <String>{...?hosts};
    if (hosts == null) {
      targets.add('127.0.0.1');
      try {
        final interfaces = await NetworkInterface.list(
          type: InternetAddressType.IPv4,
          includeLoopback: false,
          includeLinkLocal: false,
        );
        for (final interface in interfaces) {
          for (final address in interface.addresses) {
            final parts = address.address.split('.');
            if (parts.length != 4) continue;
            final prefix = '${parts[0]}.${parts[1]}.${parts[2]}';
            for (var i = 1; i <= 254; i++) {
              targets.add('$prefix.$i');
            }
          }
        }
      } catch (_) {
        // Ohne Netzwerk-Interfaces bleibt nur localhost.
      }
    }

    final queue = List<String>.of(targets);
    final found = <TarkhPeer>[];
    final client = HttpClient()..connectionTimeout = timeout;
    Future<void> worker() async {
      while (queue.isNotEmpty) {
        final host = queue.removeLast();
        final peer = await _probe(client, host, port, timeout);
        if (peer != null) found.add(peer);
      }
    }

    try {
      await Future.wait([for (var i = 0; i < concurrency; i++) worker()]);
    } finally {
      client.close(force: true);
    }
    found.sort((a, b) => a.url.compareTo(b.url));
    return found;
  }

  Future<TarkhPeer?> _probe(
    HttpClient client,
    String host,
    int port,
    Duration timeout,
  ) async {
    try {
      final request = await client
          .getUrl(Uri(scheme: 'http', host: host, port: port, path: '/health'))
          .timeout(timeout);
      request.followRedirects = false;
      final response = await request.close().timeout(timeout);
      if (response.statusCode != 200) {
        await response.drain<void>().timeout(timeout);
        return null;
      }
      final body = await utf8.decoder.bind(response).join().timeout(timeout);
      final decoded = jsonDecode(body);
      if (decoded is! Map) return null;
      // quanta_core /health: status, model, loaded, cluster, recoveries …
      // A generic health check (e.g. {"status":"ok"}) is not a Tarkh host.
      if (decoded['loaded'] is! bool || decoded['model'] is! String) {
        return null;
      }
      return TarkhPeer(
        host: host,
        port: port,
        model: '${decoded['model'] ?? ''}',
        loaded: decoded['loaded'] == true,
      );
    } catch (_) {
      return null;
    }
  }
}
