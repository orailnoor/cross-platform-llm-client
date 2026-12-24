import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/storage/chunk_source.dart';
import 'package:privatelm/services/storage/file_manifest.dart';
import 'package:privatelm/services/storage/multi_source_downloader.dart';

/// In-memory identical source; can fail first N reads to test retry.
class FakeSource implements ChunkSource {
  @override
  final String id;
  final Uint8List data;
  @override
  final int maxConcurrency;
  @override
  final double? speedGbps;
  int failFirst;
  int reads = 0;

  FakeSource(this.id, this.data, {this.maxConcurrency = 2, this.speedGbps, this.failFirst = 0});

  @override
  Future<int> size() async => data.length;

  @override
  Future<Uint8List> read(int offset, int length) async {
    reads++;
    if (failFirst > 0) {
      failFirst--;
      throw StateError('injected read error');
    }
    return Uint8List.fromList(data.sublist(offset, offset + length));
  }
}

void main() {
  group('planChunks', () {
    test('aligned chunks', () {
      final c = planChunks(10, chunkSize: 4);
      expect(c.map((x) => (x.offset, x.length)).toList(), [(0, 4), (4, 4), (8, 2)]);
    });
    test('empty', () => expect(planChunks(0), isEmpty));
  });

  group('matchingSources', () {
    test('size + hash match; different content not matched', () {
      const ref = SourceLocation(uri: 'a', kind: SourceKind.localFile, size: 100, sha256: 'h');
      final cands = [
        const SourceLocation(uri: 'b', kind: SourceKind.peer, size: 100, sha256: 'h'),
        const SourceLocation(uri: 'c', kind: SourceKind.peer, size: 100, sha256: 'X'),
        const SourceLocation(uri: 'd', kind: SourceKind.peer, size: 99, sha256: 'h'),
        const SourceLocation(uri: 'e', kind: SourceKind.peer, size: 100), // unknown hash ok
      ];
      final m = matchingSources(ref, cands);
      expect(m.map((s) => s.uri), containsAll(['b', 'e']));
      expect(m.map((s) => s.uri), isNot(contains('c')));
      expect(m.map((s) => s.uri), isNot(contains('d')));
    });
  });

  group('MultiSourceDownloader', () {
    test('splits across sources, verifies whole-file sha256', () async {
      final data = Uint8List.fromList(List.generate(1000000, (i) => i % 251));
      final tmp = await Directory.systemTemp.createTemp('msdl');
      final target = File('${tmp.path}/out.bin');
      final s1 = FakeSource('nas', data);
      final s2 = FakeSource('pc', data);
      final progress = <double>[];
      final hash = await MultiSourceDownloader().download(
        sources: [s1, s2],
        totalSize: data.length,
        target: target,
        chunkSize: 65536,
        onProgress: (p) => progress.add(p.fraction),
      );
      expect(await target.readAsBytes(), data);
      expect(hash, isNotEmpty);
      expect(progress.last, 1.0);
      expect(s1.reads + s2.reads, (data.length / 65536).ceil());
      // both sources actually contributed
      expect(s1.reads, greaterThan(0));
      expect(s2.reads, greaterThan(0));
      await tmp.delete(recursive: true);
    });

    test('retries a failing chunk on another source', () async {
      final data = Uint8List.fromList(List.generate(200000, (i) => i % 13));
      final tmp = await Directory.systemTemp.createTemp('msdl');
      final target = File('${tmp.path}/out.bin');
      final flaky = FakeSource('flaky', data, failFirst: 1);
      final good = FakeSource('good', data);
      await MultiSourceDownloader(maxAttemptsPerChunk: 3).download(
        sources: [flaky, good],
        totalSize: data.length,
        target: target,
        chunkSize: 50000,
      );
      expect(await target.readAsBytes(), data);
      await tmp.delete(recursive: true);
    });

    test('rejects mismatched total size', () async {
      final data = Uint8List(100);
      final tmp = await Directory.systemTemp.createTemp('msdl');
      try {
        await MultiSourceDownloader().download(
          sources: [FakeSource('a', data), FakeSource('b', Uint8List(50))],
          totalSize: 100,
          target: File('${tmp.path}/x'),
        );
        fail('should throw');
      } on MultiSourceException {
        // ok
      }
      await tmp.delete(recursive: true);
    });

    test('rejects whole-file sha256 mismatch', () async {
      final data = Uint8List(100);
      final tmp = await Directory.systemTemp.createTemp('msdl');
      try {
        await MultiSourceDownloader().download(
          sources: [FakeSource('a', data)],
          totalSize: 100,
          target: File('${tmp.path}/x'),
          expectedSha256: 'deadbeef',
        );
        fail('should throw');
      } on MultiSourceException {
        // ok
      }
      await tmp.delete(recursive: true);
    });

    test('empty file', () async {
      final tmp = await Directory.systemTemp.createTemp('msdl');
      final t = File('${tmp.path}/e');
      final h = await MultiSourceDownloader().download(
          sources: [FakeSource('a', Uint8List(0))], totalSize: 0, target: t);
      expect(await t.readAsBytes(), isEmpty);
      expect(h, isNotEmpty);
      await tmp.delete(recursive: true);
    });
  });

  group('LocalFileChunkSource', () {
    test('reads at offsets', () async {
      final tmp = await Directory.systemTemp.createTemp('lf');
      final f = File('${tmp.path}/f')..writeAsBytesSync(List.generate(100, (i) => i));
      final s = LocalFileChunkSource(f);
      expect(await s.size(), 100);
      expect((await s.read(10, 5)).toList(), [10, 11, 12, 13, 14]);
      await tmp.delete(recursive: true);
    });
  });

  group('End-to-end: NAS + local PC in parallel (real HttpServer + Range)', () {
    test('downloads from local file AND http range source in parallel', () async {
      final tmp = await Directory.systemTemp.createTemp('e2e');
      final data = Uint8List.fromList(List.generate(300000, (i) => (i * 7) % 256));

      // "NAS": a real HTTP server honouring Range
      final nasFile = File('${tmp.path}/nas_copy.bin')..writeAsBytesSync(data);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final sub = server.listen((req) async {
        final len = nasFile.lengthSync();
        final rh = req.headers.value(HttpHeaders.rangeHeader);
        int start = 0, end = len - 1;
        if (rh != null && rh.startsWith('bytes=')) {
          final spec = rh.substring(6).split(',').first;
          final dash = spec.indexOf('-');
          start = int.tryParse(spec.substring(0, dash)) ?? 0;
          final b = spec.substring(dash + 1);
          end = b.isEmpty ? len - 1 : (int.tryParse(b) ?? len - 1);
          if (end > len - 1) end = len - 1;
        }
        req.response.statusCode = rh != null ? HttpStatus.partialContent : HttpStatus.ok;
        req.response.contentLength = end - start + 1;
        if (rh != null) {
          req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$len');
        }
        req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        await req.response.addStream(nasFile.openRead(start, end + 1));
        await req.response.close();
      });

      // "PC": same content on local disk
      final localCopy = File('${tmp.path}/local_copy.bin')..writeAsBytesSync(data);

      final target = File('${tmp.path}/out.bin');
      final hash = await MultiSourceDownloader().download(
        sources: [
          LocalFileChunkSource(localCopy, id: 'pc-local'),
          HttpRangeChunkSource(Uri.http('127.0.0.1:${server.port}', '/file'),
              size: data.length, id: 'nas-http'),
        ],
        totalSize: data.length,
        target: target,
        chunkSize: 32768,
      );

      expect(await target.readAsBytes(), data);
      expect(hash, isNotEmpty);

      await sub.cancel();
      await server.close(force: true);
      await tmp.delete(recursive: true);
    });
  });
}
