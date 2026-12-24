import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:privatelm/services/shared_storage_service.dart';
import 'package:privatelm/services/storage/file_manifest.dart';

void main() {
  test('SharedStorageService: Range, manifest, multi-source download', () async {
    final tmp = await Directory.systemTemp.createTemp('sst');
    final shareDir = Directory('${tmp.path}/share')..createSync();
    final data = Uint8List.fromList(List.generate(200000, (i) => (i * 3) % 256));
    final remote = File('${shareDir.path}/big.bin')..writeAsBytesSync(data);
    // identical local copy ("also on this PC")
    final localCopy = File('${tmp.path}/local.bin')..writeAsBytesSync(data);

    final svc = Get.put(SharedStorageService());
    await svc.addShare('share', shareDir.path);
    // ensure server up
    for (var i = 0; i < 50 && !svc.isRunning; i++) {
      await Future.delayed(const Duration(milliseconds: 20));
    }
    expect(svc.isRunning, isTrue);

    final base = 'http://127.0.0.1:${SharedStorageService.storagePort}';

    // ── Range request ───────────────────────────────────────────────────
    final client = HttpClient();
    final req = await client.getUrl(Uri.parse(
        '$base/storage/read?path=${Uri.encodeComponent('share/big.bin')}'));
    req.headers.set(HttpHeaders.rangeHeader, 'bytes=100-199');
    final resp = await req.close();
    expect(resp.statusCode, HttpStatus.partialContent);
    expect(resp.headers.value(HttpHeaders.contentRangeHeader), 'bytes 100-199/${data.length}');
    final body = await resp.fold<List<int>>([], (a, b) => a..addAll(b));
    expect(body, data.sublist(100, 200));
    client.close(force: true);

    // ── manifest ────────────────────────────────────────────────────────
    final client2 = HttpClient();
    final mreq = await client2.getUrl(Uri.parse(
        '$base/storage/manifest?path=${Uri.encodeComponent('share/big.bin')}&chunkSize=32768'));
    final mresp = await mreq.close();
    expect(mresp.statusCode, 200);
    final mjson = jsonDecode(await utf8.decoder.bind(mresp).join()) as Map;
    final manifest = FileManifest.fromMap(mjson);
    expect(manifest.size, data.length);
    expect(manifest.sha256, isNotEmpty); // sha256 by SharedStorageService
    expect(manifest.chunks.length, (data.length / 32768).ceil());
    expect(manifest.chunks.first.sha256, isNotEmpty);
    client2.close(force: true);

    // ── multi-source: local file + my own HTTP Range server ─────────────
    final target = File('${tmp.path}/out.bin');
    final hash = await svc.downloadMultiSource(
      sources: [
        SourceLocation(uri: 'file://${localCopy.path}', kind: SourceKind.localFile, size: data.length),
        SourceLocation(
          uri: '$base/storage/read?path=${Uri.encodeComponent('share/big.bin')}',
          kind: SourceKind.peer,
          size: data.length,
        ),
      ],
      totalSize: data.length,
      target: target,
      chunkSize: 32768,
    );
    expect(await target.readAsBytes(), data);
    expect(hash, isNotEmpty);

    // ── path sandbox: cannot escape share ───────────────────────────────
    final client3 = HttpClient();
    final evil = await client3.getUrl(Uri.parse(
        '$base/storage/read?path=${Uri.encodeComponent('share/../../etc/passwd')}'));
    final evilResp = await evil.close();
    expect(evilResp.statusCode, HttpStatus.notFound);
    await evilResp.drain<void>();
    client3.close(force: true);

    await svc.stop();
    Get.delete<SharedStorageService>();
    await tmp.delete(recursive: true);
  });

  test('content manifest round-trip', () async {
    final tmp = await Directory.systemTemp.createTemp('m');
    final f = File('${tmp.path}/f')..writeAsBytesSync(List.generate(100000, (i) => i % 256));
    final svc = SharedStorageService();
    final m = await svc.buildManifest(f, chunkSize: 32768);
    expect(m.size, 100000);
    expect(m.sha256.length, 64);
    expect(m.chunks.length, 4);
    expect(m.chunks.fold<int>(0, (a, c) => a + c.length), 100000);
    // toMap/fromMap
    final rt = FileManifest.fromMap(m.toMap());
    expect(rt.sha256, m.sha256);
    await tmp.delete(recursive: true);
  });
}
