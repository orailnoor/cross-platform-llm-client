/// Shared storage: expose chosen directories as shares in one pool; serve
/// files over HTTP **with Range**; provide content-addressed manifests;
/// **multi-source parallel download**; NAS via mounted shares.
///
/// This is the general-file sibling of [LanModelShareService] (which shares
/// only model files, single source). Read-only first. LAN/Tailscale only;
/// no auth yet — see plan.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:get/get.dart';

import '../core/platform_caps.dart';
import 'storage/file_manifest.dart';
import 'storage/multi_source_downloader.dart';
import 'storage/sha256.dart';
import 'storage/chunk_source.dart';

class SharedStorageService extends GetxService {
  static const storagePort = 50055;
  static const discoveryPort = 50056;
  static const _announce = 'privatelm-storage-v1';

  /// Exported roots (name → absolute directory path). Read-only.
  final shares = <String, String>{}.obs;
  final supported = (!kIsWeb).obs;

  HttpServer? _server;
  RawDatagramSocket? _discovery;
  Timer? _announceTimer;
  List<String> _localAddresses = const [];

  /// Cache: path → (size, mtimeMs, manifest).
  final Map<String, _ManifestCache> _manifestCache = {};

  bool get isRunning => _server != null;

  @override
  void onInit() {
    super.onInit();
    if (supported.value) unawaited(start());
  }

  /// Add an exported root. [name] is the top-level name in the pool.
  /// On NAS, point [path] at a mounted SMB/NFS share.
  Future<void> addShare(String name, String path) async {
    final dir = Directory(path);
    if (!await dir.exists()) {
      throw ArgumentError('not a directory: $path');
    }
    shares[name] = dir.absolute.path;
  }

  void removeShare(String name) => shares.remove(name);

  Future<void> start() async {
    if (_server != null || !supported.value) return;
    await _refreshLocalAddresses();
    _server = await HttpServer.bind(InternetAddress.anyIPv4, storagePort);
    _server!.listen(_handleRequest, onError: (_) {});
    try {
      _discovery = await RawDatagramSocket.bind(
          InternetAddress.anyIPv4, discoveryPort,
          reuseAddress: true,
          reusePort: PlatformCaps.supportsReusePort(PlatformCaps.current));
      _discovery!.broadcastEnabled = true;
      _announceTimer =
          Timer.periodic(const Duration(seconds: 15), (_) => announce());
      await announce();
    } catch (_) {/* discovery optional */}
  }

  Future<void> stop() async {
    _announceTimer?.cancel();
    _discovery?.close();
    _discovery = null;
    await _server?.close(force: true);
    _server = null;
  }

  Future<void> announce() async {
    final socket = _discovery;
    if (socket == null) return;
    final payload = utf8.encode(jsonEncode({
      'type': _announce,
      'port': storagePort,
      'name': Platform.localHostname,
      'shares': shares.keys.toList(),
    }));
    final targets = <InternetAddress>[InternetAddress('255.255.255.255')];
    for (final a in _localAddresses) {
      final p = a.split('.');
      if (p.length == 4) targets.add(InternetAddress('${p[0]}.${p[1]}.${p[2]}.255'));
    }
    for (final t in targets.toSet()) {
      try {
        socket.send(payload, t, discoveryPort);
      } catch (_) {}
    }
  }

  Future<List<String>> _refreshLocalAddresses() async {
    try {
      final ifs = await NetworkInterface.list(
          type: InternetAddressType.IPv4, includeLoopback: false);
      _localAddresses = ifs
          .expand((i) => i.addresses)
          .where((a) => !a.isLoopback)
          .map((a) => a.address)
          .toList();
    } catch (_) {
      _localAddresses = const [];
    }
    return _localAddresses;
  }

  // ── HTTP ───────────────────────────────────────────────────────────────

  Future<void> _handleRequest(HttpRequest req) async {
    try {
      final path = req.uri.path;
      if (path == '/storage/roots' || path == '/storage/shares') {
        return await _json(req, {
          'name': Platform.localHostname,
          'shares': [
            for (final e in shares.entries) {'name': e.key, 'path': e.value},
          ],
        });
      }
      if (path == '/storage/tree') {
        final root = req.uri.queryParameters['root'];
        final rel = req.uri.queryParameters['path'] ?? '';
        return await _json(req, await _tree(root, rel));
      }
      if (path == '/storage/stat') {
        final f = _resolveSafe(req.uri.queryParameters['path'] ?? '');
        if (f == null || !await f.exists()) return await _json(req, {'error': 'not found'}, status: 404);
        final st = await f.stat();
        return await _json(req, {
          'name': f.uri.pathSegments.isEmpty ? f.path : f.uri.pathSegments.last,
          'path': f.path,
          'size': st.size,
          'modifiedMs': st.modified.millisecondsSinceEpoch,
          'type': st.type.toString(),
        });
      }
      if (path == '/storage/manifest') {
        final f = _resolveSafe(req.uri.queryParameters['path'] ?? '');
        if (f == null || !await f.exists()) return await _json(req, {'error': 'not found'}, status: 404);
        final chunkSize = int.tryParse(req.uri.queryParameters['chunkSize'] ?? '') ?? kDefaultChunkSize;
        final manifest = await buildManifest(f, chunkSize: chunkSize);
        return await _json(req, manifest.toMap());
      }
      if (path == '/storage/sources') {
        // all local sources for files matching name/size/sha256 across shares
        final name = req.uri.queryParameters['name'];
        final size = int.tryParse(req.uri.queryParameters['size'] ?? '');
        final sha = req.uri.queryParameters['sha256'];
        return await _json(req, {'sources': await findSources(name: name, size: size, sha256: sha)});
      }
      if (path == '/storage/read' || path == '/storage/file') {
        final f = _resolveSafe(req.uri.queryParameters['path'] ?? '');
        if (f == null || !await f.exists()) return await _json(req, {'error': 'not found'}, status: 404);
        return await _serveFile(req, f);
      }
      return await _json(req, {'error': 'not found'}, status: 404);
    } catch (e) {
      try {
        return await _json(req, {'error': '$e'}, status: 500);
      } catch (_) {}
    }
  }

  Future<List<Map<String, dynamic>>> _tree(String? root, String rel) async {
    final roots = root == null ? shares.entries.toList() : [
      for (final e in shares.entries.where((e) => e.key == root)) e,
    ];
    final out = <Map<String, dynamic>>[];
    for (final r in roots) {
      final base = Directory(r.value);
      final dir = rel.isEmpty ? base : Directory('${r.value}/$rel');
      final resolved = dir.absolute;
      if (!_within(resolved.path, r.value)) continue;
      if (!await resolved.exists()) continue;
      await for (final ent in resolved.list(followLinks: false)) {
        final name = ent.uri.pathSegments.isNotEmpty && ent.uri.pathSegments.last.isEmpty
            ? ent.uri.pathSegments[ent.uri.pathSegments.length - 2]
            : (ent.uri.pathSegments.isEmpty ? ent.path : ent.uri.pathSegments.last);
        final st = await ent.stat();
        out.add({
          'root': r.key,
          'name': name,
          'rel': _relTo(r.value, ent.path),
          'type': ent is Directory ? 'dir' : 'file',
          'size': st.size,
          'modifiedMs': st.modified.millisecondsSinceEpoch,
        });
      }
    }
    out.sort((a, b) => '${a['type']}${a['name']}'.compareTo('${b['type']}${b['name']}'));
    return out;
  }

  /// Resolve `root:rel` or `root/rel` or absolute `/root...`; sandbox to shares.
  File? _resolveSafe(String pathParam) {
    final p = Uri.decodeComponent(pathParam);
    // form `rootName:relative/path`
    if (p.contains(':') && !p.startsWith('/')) {
      final idx = p.indexOf(':');
      final rootName = p.substring(0, idx);
      final rel = p.substring(idx + 1);
      final base = shares[rootName];
      if (base == null) return null;
      final f = File(_norm('${Directory(base).absolute.path}/$rel'));
      if (!_within(f.path, base)) return null;
      return f;
    }
    // form `rootName/relative/path`
    final firstSlash = p.indexOf('/');
    final rootName = firstSlash < 0 ? p : p.substring(0, firstSlash);
    final base = shares[rootName];
    if (base != null) {
      final rel = firstSlash < 0 ? '' : p.substring(firstSlash + 1);
      final f = File(_norm('${Directory(base).absolute.path}/$rel'));
      if (!_within(f.path, base)) return null;
      return f;
    }
    // absolute path inside any share
    final abs = File(p).absolute;
    for (final b in shares.values) {
      if (_within(abs.path, b)) return abs;
    }
    return null;
  }

  bool _within(String path, String base) {
    final b = _norm(Directory(base).absolute.path);
    final p = _norm(File(path).absolute.path);
    return p == b || p.startsWith(b.endsWith('/') ? b : '$b/');
  }

  /// Collapse `.` / `..` / duplicate slashes so traversal can't escape a share.
  String _norm(String path) {
    final isAbs = path.startsWith('/');
    final out = <String>[];
    for (final seg in path.split('/')) {
      if (seg.isEmpty || seg == '.') continue;
      if (seg == '..') {
        if (out.isNotEmpty && out.last != '..') {
          out.removeLast();
        } else if (!isAbs) {
          out.add('..');
        }
      } else {
        out.add(seg);
      }
    }
    final joined = out.join('/');
    return (isAbs ? '/' : '') + joined;
  }

  String _relTo(String base, String path) {
    final b = Directory(base).absolute.path;
    var p = File(path).absolute.path;
    if (p.startsWith(b)) p = p.substring(b.length);
    if (p.startsWith('/')) p = p.substring(1);
    return p;
  }

  Future<void> _serveFile(HttpRequest req, File f) async {
    final length = await f.length();
    final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
    req.response.headers.contentType = ContentType.binary;
    req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');

    int start = 0, end = length - 1;
    var partial = false;
    if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
      final spec = rangeHeader.substring('bytes='.length).split(',').first.trim();
      final dash = spec.indexOf('-');
      if (dash >= 0) {
        final a = spec.substring(0, dash);
        final b = spec.substring(dash + 1);
        if (a.isEmpty) {
          // suffix: last N bytes
          final n = int.tryParse(b) ?? 0;
          start = (length - n).clamp(0, length);
          end = length - 1;
        } else {
          start = int.tryParse(a) ?? 0;
          end = b.isEmpty ? length - 1 : (int.tryParse(b) ?? (length - 1));
        }
        if (end > length - 1) end = length - 1;
        if (start < 0) start = 0;
        if (start > end || start >= length) {
          req.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$length');
          await req.response.close();
          return;
        }
        partial = true;
      }
    }

    final count = (end - start + 1).clamp(0, length);
    req.response.contentLength = count;
    if (partial) {
      req.response.statusCode = HttpStatus.partialContent;
      req.response.headers
          .set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$length');
    }
    await req.response.addStream(f.openRead(start, end + 1));
    await req.response.close();
  }

  Future<void> _json(HttpRequest req, Object body, {int status = 200}) async {
    req.response.statusCode = status;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(body));
    await req.response.close();
  }

  // ── Content addressing ──────────────────────────────────────────────────

  /// Build a content-addressed manifest (whole SHA-256 + per-chunk SHA-256).
  /// Cached by path+size+mtime. One read pass.
  Future<FileManifest> buildManifest(File file, {int chunkSize = kDefaultChunkSize}) async {
    final st = await file.stat();
    final key = file.absolute.path;
    final cached = _manifestCache[key];
    if (cached != null &&
        cached.size == st.size &&
        cached.mtimeMs == st.modified.millisecondsSinceEpoch &&
        cached.chunkSize == chunkSize) {
      return cached.manifest;
    }
    final manifest = await computeManifest(file, chunkSize: chunkSize);
    _manifestCache[key] = _ManifestCache(
      size: st.size,
      mtimeMs: st.modified.millisecondsSinceEpoch,
      chunkSize: chunkSize,
      manifest: manifest,
    );
    return manifest;
  }

  /// Find local sources matching name/size/sha256 across all shares.
  Future<List<Map<String, dynamic>>> findSources(
      {String? name, int? size, String? sha256}) async {
    final out = <Map<String, dynamic>>[];
    final needHash = sha256 != null && sha256.isNotEmpty;
    for (final entry in shares.entries) {
      final base = Directory(entry.value);
      if (!await base.exists()) continue;
      await for (final ent in base.list(recursive: true, followLinks: false)) {
        if (ent is! File) continue;
        final n = ent.uri.pathSegments.isEmpty ? ent.path : ent.uri.pathSegments.last;
        if (name != null && name.isNotEmpty && n != name) continue;
        final len = await ent.length();
        if (size != null && len != size) continue;
        String? fileSha;
        if (needHash) {
          final m = await buildManifest(ent);
          fileSha = m.sha256;
          if (fileSha.toLowerCase() != sha256.toLowerCase()) continue;
        }
        out.add(SourceLocation(
          uri: 'file://${ent.absolute.path}',
          kind: SourceKind.localFile,
          size: len,
          sha256: fileSha,
          name: n,
        ).toMap());
      }
    }
    return out;
  }

  /// **Multi-source parallel download** into [target]. [sources] are all
  /// locations holding identical content (e.g. NAS + local PC + peer).
  Future<String> downloadMultiSource({
    required List<SourceLocation> sources,
    required int totalSize,
    required File target,
    String? expectedSha256,
    int chunkSize = kDefaultChunkSize,
    void Function(DownloadProgress)? onProgress,
  }) async {
    final chunkSources = <ChunkSource>[
      for (final s in sources) _chunkSourceFor(s),
    ];
    final dl = MultiSourceDownloader();
    return dl.download(
      sources: chunkSources,
      totalSize: totalSize,
      target: target,
      expectedSha256: expectedSha256,
      chunkSize: chunkSize,
      onProgress: onProgress,
    );
  }

  ChunkSource _chunkSourceFor(SourceLocation s) {
    final uri = Uri.tryParse(s.uri);
    if (uri != null && uri.scheme == 'file') {
      return LocalFileChunkSource(File(uri.toFilePath()),
          id: s.uri, speedGbps: s.speedGbps);
    }
    if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https')) {
      return HttpRangeChunkSource(uri,
          size: s.size, id: s.uri, speedGbps: s.speedGbps);
    }
    // smb/nfs mounted locally appear as file:// or absolute paths; else treat as http
    if (uri != null && uri.scheme.isEmpty) {
      return LocalFileChunkSource(File(s.uri), id: s.uri, speedGbps: s.speedGbps);
    }
    throw ArgumentError('unsupported source kind for multi-source: ${s.kind} ${s.uri} '
        '(mount smb/nfs locally, or expose via a peer http source)');
  }

  @override
  void onClose() {
    unawaited(stop());
    super.onClose();
  }
}

class _ManifestCache {
  final int size;
  final int mtimeMs;
  final int chunkSize;
  final FileManifest manifest;
  const _ManifestCache({
    required this.size,
    required this.mtimeMs,
    required this.chunkSize,
    required this.manifest,
  });
}

/// Compute a [FileManifest] for [file] in one streaming read pass.
Future<FileManifest> computeManifest(File file, {int chunkSize = kDefaultChunkSize}) async {
  final name = file.uri.pathSegments.isEmpty ? file.path : file.uri.pathSegments.last;
  final chunks = planChunks(await file.length(), chunkSize: chunkSize);
  final whole = Sha256Digest();
  final perChunk = <String>[];
  // read aligned chunks
  for (final c in chunks) {
    final raf = await file.open(mode: FileMode.read);
    Uint8List bytes;
    try {
      await raf.setPosition(c.offset);
      bytes = await raf.read(c.length);
    } finally {
      await raf.close();
    }
    whole.add(bytes);
    perChunk.add(sha256Hex(bytes));
  }
  return FileManifest(
    name: name,
    size: await file.length(),
    sha256: _hex(whole.finish()),
    chunkSize: chunkSize,
    chunks: [
      for (var i = 0; i < chunks.length; i++)
        ChunkInfo(offset: chunks[i].offset, length: chunks[i].length, sha256: perChunk[i]),
    ],
  );
}

String _hex(List<int> bytes) {
  final sb = StringBuffer();
  for (final b in bytes) {
    sb.write(b.toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}
