/// Content hashes for downloaded model files.
///
/// Hugging Face publishes a SHA-256 for every LFS file (all large model
/// weights). We fetch it once, verify the finished download against it, and
/// remember the verified hash so a model can be trusted before it is loaded.
/// Files that were only partially downloaded or came from a broken peer are
/// rejected at that point.
library;

import 'dart:convert';
import 'dart:io';

final _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');

/// Splits a Hugging Face resolve URL into repo, revision and file path.
/// Example: `https://huggingface.co/Qwen/Qwen4/resolve/main/model.gguf`
/// → (`Qwen/Qwen4`, `main`, `model.gguf`).
({String repo, String revision, String path})? parseHuggingFaceUrl(
    String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || uri.host != 'huggingface.co') return null;
  final parts = uri.pathSegments;
  final resolve = parts.indexOf('resolve');
  // owner/repo/resolve/<revision>/<path…
  if (resolve < 2 || parts.length < resolve + 3) return null;
  return (
    repo: parts.sublist(0, resolve).join('/'),
    revision: parts[resolve + 1],
    path: parts.sublist(resolve + 2).join('/'),
  );
}

/// SHA-256 of [path] from a Hugging Face tree API response, or null when the
/// entry is missing or not stored as an LFS object (non-LFS `oid` is a git
/// SHA-1, not a content SHA-256).
String? sha256FromHfTree(Object? tree, String path) {
  if (tree is! List) return null;
  for (final entry in tree) {
    if (entry is! Map || entry['path'] != path) continue;
    final lfs = entry['lfs'];
    if (lfs is Map) {
      final oid = lfs['oid'];
      if (oid is String && _sha256Pattern.hasMatch(oid.toLowerCase())) {
        return oid.toLowerCase();
      }
    }
    return null;
  }
  return null;
}

/// Extracts a SHA-256 from an ETag/`X-Linked-Etag` header value
/// (`"<hex>"` or `W/"<hex>"`), or null when it isn't a content hash.
String? sha256FromEtag(String? etag) {
  if (etag == null) return null;
  final value = etag.replaceAll('"', '').replaceFirst('W/', '').trim();
  return _sha256Pattern.hasMatch(value.toLowerCase())
      ? value.toLowerCase()
      : null;
}

/// Fetches the SHA-256 Hugging Face publishes for [url] (a resolve URL).
/// Returns null when the URL isn't on Hugging Face, the model is gated and
/// [authToken] is missing, or no hash is published.
Future<String?> fetchHfSha256(String url, {String? authToken}) async {
  final parsed = parseHuggingFaceUrl(url);
  if (parsed != null) {
    final api = Uri.https(
      'huggingface.co',
      '/api/models/${parsed.repo}/tree/${parsed.revision}',
      {'recursive': 'true'},
    );
    final body = await _get(api, authToken: authToken);
    if (body != null) {
      try {
        final hash = sha256FromHfTree(jsonDecode(body), parsed.path);
        if (hash != null) return hash;
      } catch (_) {}
    }
  }
  // Fallback for direct links: some servers expose the hash as an ETag.
  return sha256FromEtag(await _headEtag(url, authToken: authToken));
}

Future<String?> _get(Uri uri, {String? authToken}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  try {
    final request = await client.getUrl(uri);
    if (authToken != null && authToken.isNotEmpty) {
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $authToken');
    }
    final response = await request.close();
    final body = await response.transform(utf8.decoder).join();
    if (response.statusCode != HttpStatus.ok) return null;
    return body;
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}

Future<String?> _headEtag(String url, {String? authToken}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  try {
    final request = await client.headUrl(Uri.parse(url));
    if (authToken != null && authToken.isNotEmpty) {
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $authToken');
    }
    final response = await request.close();
    await response.drain<void>();
    return response.headers.value('x-linked-etag') ??
        response.headers.value(HttpHeaders.etagHeader);
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}
