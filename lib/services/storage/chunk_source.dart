/// A readable source of file bytes for multi-source download.
library;

import 'dart:io';
import 'dart:typed_data';

abstract class ChunkSource {
  /// Stable id used for per-source concurrency accounting.
  String get id;

  /// How many parallel reads this source allows (disk=1-2, LAN http≈4-8).
  int get maxConcurrency;

  /// Optional measured speed in GB/s for scheduling; null if unknown.
  double? get speedGbps;

  /// Read exactly [length] bytes at [offset]. Throws on error/short read.
  Future<Uint8List> read(int offset, int length);

  /// Total size in bytes.
  Future<int> size();
}

/// A local file (`file://`). Only reads; safe for the "local copy + NAS"
/// parallel case (independent storage).
class LocalFileChunkSource implements ChunkSource {
  @override
  final String id;
  final File file;
  @override
  final int maxConcurrency;
  @override
  final double? speedGbps;

  LocalFileChunkSource(this.file, {String? id, this.maxConcurrency = 2, this.speedGbps})
      : id = id ?? 'file://${file.path}';

  @override
  Future<int> size() => file.length();

  @override
  Future<Uint8List> read(int offset, int length) async {
    final raf = await file.open(mode: FileMode.read);
    try {
      await raf.setPosition(offset);
      final bytes = await raf.read(length);
      if (bytes.length != length) {
        throw StateError(
            'short read at $offset: got ${bytes.length}, want $length');
      }
      return bytes;
    } finally {
      await raf.close();
    }
  }
}

/// An HTTP source that must honour `Range`. Used for peers running
/// SharedStorageService and for Nextcloud-style servers.
class HttpRangeChunkSource implements ChunkSource {
  @override
  final String id;
  final Uri uri;
  @override
  final int maxConcurrency;
  @override
  final double? speedGbps;
  final int _size;
  final HttpClient _client;

  /// Extra request headers (e.g. an Authorization token for gated files).
  final Map<String, String> headers;

  HttpRangeChunkSource(
    this.uri, {
    required int size,
    String? id,
    this.maxConcurrency = 4,
    this.speedGbps,
    this.headers = const {},
    HttpClient? client,
  })  : id = id ?? uri.toString(),
        _size = size,
        _client = client ?? (HttpClient()..connectionTimeout = const Duration(seconds: 10));

  @override
  Future<int> size() async => _size;

  @override
  Future<Uint8List> read(int offset, int length) async {
    final req = await _client.getUrl(uri);
    headers.forEach(req.headers.set);
    req.headers.set(HttpHeaders.rangeHeader, 'bytes=$offset-${offset + length - 1}');
    final resp = await req.close();
    // Accept 206 (partial) or 200 (server ignored Range → slice ourselves).
    final body = BytesBuilder(copy: false);
    await for (final chunk in resp) {
      body.add(chunk);
    }
    final all = body.toBytes();
    if (resp.statusCode == HttpStatus.partialContent) {
      if (all.length != length) {
        throw StateError('range short read ${all.length}!=$length');
      }
      return all;
    }
    if (resp.statusCode == HttpStatus.ok) {
      // Server ignored Range; slice.
      if (all.length < offset + length) {
        throw StateError('full body too short ${all.length}');
      }
      return Uint8List.fromList(all.sublist(offset, offset + length));
    }
    throw StateError('HTTP ${resp.statusCode} for $uri');
  }
}
