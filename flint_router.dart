// Flint failover API router. Stable decentralized API endpoint with NO model
// of its own. Forwards /v1/* to replicated Flint nodes; on node failure marks
// it down, retries on another node, re-adds nodes on recovery (self-heal).
//
//   dart run flint_router.dart
//   FLINT_NODES=http://192.168.1.109:8081,http://192.168.1.59:8081 \
//   FLINT_ROUTER_PORT=8090 dart run flint_router.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

String _env(String k, String d) => Platform.environment[k] ?? d;
int _envInt(String k, int d) => int.tryParse(Platform.environment[k] ?? '') ?? d;

class Node {
  final String base;
  bool up = true;
  int failures = 0;
  int successes = 0;
  DateTime lastCheck = DateTime.fromMillisecondsSinceEpoch(0);
  Node(this.base);
}

void main() async {
  final nodes = _env('FLINT_NODES', 'http://127.0.0.1:8081')
      .split(',')
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .map((s) => Node(s))
      .toList();
  final host = _env('FLINT_ROUTER_HOST', '0.0.0.0');
  final port = _envInt('FLINT_ROUTER_PORT', 8090);
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);

  // periodic health check + re-join (self-heal)
  Timer.periodic(const Duration(seconds: 3), (_) async {
    for (final n in nodes) {
      try {
        final req = await client.getUrl(Uri.parse('${n.base}/health'));
        final resp = await req.close().timeout(const Duration(seconds: 3));
        await resp.drain<void>();
        final ok = resp.statusCode == 200;
        if (ok && !n.up) {
          stdout.writeln('[router] node re-joined: ${n.base}');
        }
        n.up = ok;
      } catch (_) {
        n.up = false;
      }
      n.lastCheck = DateTime.now();
    }
  });

  var rr = 0;
  final server = await HttpServer.bind(host, port);
  stdout.writeln('[router] ${nodes.length} nodes; listening on http://$host:$port');
  await for (final req in server) {
    await _route(req, nodes, client, () => rr++);
  }
}

Future<void> _route(HttpRequest req, List<Node> nodes, HttpClient client,
    int Function() nextRr) async {
  final path = req.uri.path;
  final query = req.uri.hasQuery ? '?${req.uri.query}' : '';

  if (path == '/health') {
    final up = nodes.where((n) => n.up).length;
    _json(req, 200, {
      'status': up > 0 ? 'ok' : 'no-nodes',
      'nodes_total': nodes.length,
      'nodes_up': up,
      'nodes': nodes
          .map((n) => {
                'base': n.base,
                'up': n.up,
                'successes': n.successes,
                'failures': n.failures,
              })
          .toList(),
    });
    return;
  }

  // read body once
  final bodyBytes = await _readAll(req);

  final order = _orderedNodes(nodes, nextRr());
  if (order.isEmpty) {
    _json(req, 503, {'error': 'no Flint node available (decentralized backend down)'});
    return;
  }

  Object? lastError;
  for (final node in order) {
    try {
      final uri = Uri.parse('${node.base}$path$query');
      final outReq = await client.openUrl(req.method, uri);
      outReq.headers.contentType = req.headers.contentType;
      // copy accept header
      final accept = req.headers.value(HttpHeaders.acceptHeader);
      if (accept != null) outReq.headers.set(HttpHeaders.acceptHeader, accept);
      if (bodyBytes.isNotEmpty) outReq.add(bodyBytes);
      final resp = await outReq.close().timeout(const Duration(seconds: 120));
      final respBytes = await _readAllResp(resp);

      // If node answered 503 (gen failed/recovering), try next replicated node.
      if (resp.statusCode == 503 && order.length > 1) {
        node.failures++;
        lastError = 'node ${node.base} returned 503';
        continue;
      }

      node.successes++;
      node.up = true;
      req.response.statusCode = resp.statusCode;
      req.response.headers.contentType =
          resp.headers.contentType ?? ContentType.json;
      req.response.add(respBytes);
      await req.response.close();
      return;
    } catch (e) {
      node.up = false;
      node.failures++;
      lastError = e;
      // try next node
    }
  }

  _json(req, 503, {
    'error': 'all Flint nodes failed',
    'last_error': '$lastError',
  });
}

List<Node> _orderedNodes(List<Node> nodes, int rr) {
  final up = nodes.where((n) => n.up).toList();
  final pool = up.isNotEmpty ? up : nodes; // last resort: try down ones anyway
  if (pool.isEmpty) return [];
  final start = rr % pool.length;
  return [...pool.sublist(start), ...pool.sublist(0, start)];
}

Future<List<int>> _readAll(HttpRequest req) async {
  final builder = BytesBuilder();
  await for (final chunk in req) {
    builder.add(chunk);
  }
  return builder.takeBytes();
}

Future<List<int>> _readAllResp(HttpClientResponse resp) async {
  final builder = BytesBuilder();
  await for (final chunk in resp) {
    builder.add(chunk);
  }
  return builder.takeBytes();
}

void _json(HttpRequest req, int status, Map<String, dynamic> body) {
  req.response.statusCode = status;
  req.response.headers.contentType = ContentType.json;
  req.response.write(jsonEncode(body));
  req.response.close();
}
