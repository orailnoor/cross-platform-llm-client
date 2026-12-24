/// Multi-source chunked downloader — your "Steam on NAS + local PC, pull in
/// parallel" idea.
///
/// Splits a file into aligned chunks; each chunk is fetched from one of
/// several identical [ChunkSource]s; per-source concurrency is capped;
/// failed chunks are re-queued (work-stealing, preferring a *different*
/// source); progress is reported; integrity is verified (always whole-file
/// SHA-256 at the end). Output is assembled to a temp file and atomically
/// renamed. [skipChunks] enables resume.
///
/// HONEST LIMIT: real speed = min(sum of *independent* source bandwidth,
/// target disk write, this client's NIC). Parallel sources only help when
/// they are genuinely separate storage/links; reading the same slow disk
/// twice does not make it faster.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'chunk_source.dart';
import 'file_manifest.dart';
import 'sha256.dart';

class DownloadProgress {
  final int chunksDone;
  final int chunksTotal;
  final int bytesDone;
  final int bytesTotal;
  final double bytesPerSecond; // over the whole transfer so far

  const DownloadProgress({
    required this.chunksDone,
    required this.chunksTotal,
    required this.bytesDone,
    required this.bytesTotal,
    required this.bytesPerSecond,
  });

  double get fraction =>
      bytesTotal <= 0 ? 0 : (bytesDone / bytesTotal).clamp(0, 1).toDouble();
}

class MultiSourceException implements Exception {
  final String message;
  const MultiSourceException(this.message);
  @override
  String toString() => 'MultiSourceException: $message';
}

class MultiSourceDownloader {
  /// Retries per chunk before giving up.
  final int maxAttemptsPerChunk;

  MultiSourceDownloader({this.maxAttemptsPerChunk = 3});

  /// Download [totalSize] bytes from [sources] (all hold identical content)
  /// into [target]; returns final whole-file SHA-256 (hex).
  Future<String> download({
    required List<ChunkSource> sources,
    required int totalSize,
    required File target,
    String? expectedSha256,
    int chunkSize = kDefaultChunkSize,
    Set<int> skipChunks = const {},
    void Function(DownloadProgress)? onProgress,
  }) async {
    if (sources.isEmpty) throw const MultiSourceException('no sources');
    final effChunk = chunkSize > 0 ? chunkSize : kDefaultChunkSize;
    final chunks = planChunks(totalSize, chunkSize: effChunk);

    final tmp = File('${target.path}.part');

    if (chunks.isEmpty) {
      await tmp.writeAsBytes(const []);
      await _atomicMove(tmp, target);
      return sha256Hex(const []);
    }

    // Honesty: confirm every source really has the same total size.
    final sizes = await Future.wait(sources.map((s) => s.size()));
    for (var i = 0; i < sources.length; i++) {
      if (sizes[i] != totalSize) {
        throw MultiSourceException(
            'source ${sources[i].id} size ${sizes[i]} != $totalSize');
      }
    }

    // Resume support: capture any already-written chunks before truncating.
    Uint8List? preserved;
    if (skipChunks.isNotEmpty && await tmp.exists()) {
      preserved = await tmp.readAsBytes();
    }
    final out = await tmp.open(mode: FileMode.write);
    await out.truncate(totalSize);
    if (preserved != null) {
      for (final i in skipChunks) {
        if (i < 0 || i >= chunks.length) continue;
        final c = chunks[i];
        final end = c.offset + c.length;
        if (end <= preserved.length) {
          await out.setPosition(c.offset);
          await out.writeFrom(preserved.sublist(c.offset, end));
        }
      }
    }

    // Serialize writes (chunks are disjoint but RandomAccessFile isn't
    // concurrent-safe). Reads happen in parallel; writes are queued.
    Future<void> writeChain = Future.value();
    void enqueueWrite(int offset, Uint8List data) {
      writeChain = writeChain.then((_) async {
        await out.setPosition(offset);
        await out.writeFrom(data);
      });
    }

    final inFlight = <String, int>{for (final s in sources) s.id: 0};
    final cap = <String, int>{
      for (final s in sources) s.id: s.maxConcurrency.clamp(1, 64),
    };

    final queue = <int>[
      for (var i = 0; i < chunks.length; i++)
        if (!skipChunks.contains(i)) i,
    ];

    var chunksDone = chunks.length - queue.length;
    var bytesDone = 0;
    for (var i = 0; i < chunks.length; i++) {
      if (skipChunks.contains(i)) bytesDone += chunks[i].length;
    }

    final attempts = <int, int>{};
    final lastFailedSource = <int, String>{};
    final sw = Stopwatch()..start();

    var active = 0;
    Object? error;
    final done = Completer<void>();

    void report() {
      onProgress?.call(DownloadProgress(
        chunksDone: chunksDone,
        chunksTotal: chunks.length,
        bytesDone: bytesDone,
        bytesTotal: totalSize,
        bytesPerSecond:
            sw.elapsedMilliseconds <= 0 ? 0 : bytesDone * 1000 / sw.elapsedMilliseconds,
      ));
    }

    ChunkSource? pickSource(String? avoidId) {
      ChunkSource? best;
      var bestFree = -1;
      var bestSpeed = -1.0;
      for (final s in sources) {
        if (s.id == avoidId) continue;
        final free = cap[s.id]! - inFlight[s.id]!;
        if (free <= 0) continue;
        final speed = s.speedGbps ?? 0;
        if (free > bestFree || (free == bestFree && speed > bestSpeed)) {
          best = s;
          bestFree = free;
          bestSpeed = speed;
        }
      }
      return best;
    }

    void finishIfIdle() {
      if (done.isCompleted) return;
      if (error != null) {
        done.completeError(error!);
      } else if (active == 0 && queue.isEmpty) {
        done.complete();
      }
    }

    void tick() {
      if (error != null) return;
      while (queue.isNotEmpty) {
        final src = pickSource(lastFailedSource[queue.first]);
        if (src == null) break; // no free capacity; wait for a callback
        final idx = queue.removeAt(0);
        final chunk = chunks[idx];
        inFlight[src.id] = inFlight[src.id]! + 1;
        active++;
        () async {
          try {
            final data = await src.read(chunk.offset, chunk.length);
            if (data.length != chunk.length) {
              throw StateError('short read ${data.length}!=${chunk.length}');
            }
            enqueueWrite(chunk.offset, data);
            inFlight[src.id] = inFlight[src.id]! - 1;
            active--;
            chunksDone++;
            bytesDone += chunk.length;
            report();
          } catch (e) {
            inFlight[src.id] = inFlight[src.id]! - 1;
            active--;
            final n = (attempts[idx] ?? 0) + 1;
            attempts[idx] = n;
            lastFailedSource[idx] = src.id;
            if (n >= maxAttemptsPerChunk) {
              error = MultiSourceException('chunk $idx failed after $n attempts: $e');
            } else {
              queue.add(idx); // re-queue; prefer another source
            }
          }
          tick();
          finishIfIdle();
        }();
      }
      finishIfIdle();
    }

    tick();

    try {
      await done.future;
      await writeChain; // flush queued writes
    } finally {
      await out.flush();
      await out.close();
    }

    if (error != null) {
      try {
        await tmp.delete();
      } catch (_) {}
      throw error!;
    }

    // Verify whole-file SHA-256 (one extra read pass).
    final actual = await sha256File(tmp);
    if (expectedSha256 != null &&
        actual.toLowerCase() != expectedSha256.toLowerCase()) {
      try {
        await tmp.delete();
      } catch (_) {}
      throw MultiSourceException(
          'whole-file sha256 mismatch: got $actual want $expectedSha256');
    }

    await _atomicMove(tmp, target);
    return actual;
  }

  Future<void> _atomicMove(File tmp, File target) async {
    try {
      if (await target.exists()) await target.delete();
    } catch (_) {}
    await tmp.rename(target.path);
  }
}

/// Streaming SHA-256 of a file (one read pass). Lowercase hex.
Future<String> sha256File(File file) async {
  final d = Sha256Digest();
  await for (final chunk in file.openRead()) {
    d.add(chunk);
  }
  return _hex(d.finish());
}

String _hex(Uint8List bytes) {
  final sb = StringBuffer();
  for (final b in bytes) {
    sb.write(b.toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}
