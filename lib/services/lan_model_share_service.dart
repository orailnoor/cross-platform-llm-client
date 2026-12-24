import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:get/get.dart';

import '../controllers/model_controller.dart';
import '../core/platform_caps.dart';
import 'download_service.dart';
import 'storage/chunk_source.dart';
import 'storage/multi_source_downloader.dart';

class LanModelPeer {
  final String host;
  final int port;
  final String name;
  final List<String> models;

  const LanModelPeer({
    required this.host,
    required this.port,
    required this.name,
    required this.models,
  });
}

class LanModelTransfer {
  final String filename;
  final RxInt transferredBytes = 0.obs;
  final RxInt totalBytes = 0.obs;
  final RxDouble bytesPerSecond = 0.0.obs;
  final RxString status = 'Starting…'.obs;
  final DateTime startedAt = DateTime.now();

  LanModelTransfer(this.filename);

  double get progress => totalBytes.value <= 0
      ? 0
      : (transferredBytes.value / totalBytes.value).clamp(0, 1);
}

/// Shares downloaded model files with explicitly discovered devices on the
/// local network. The discovery protocol is intentionally LAN-only.
///
/// Discovery works in two layers:
/// 1. UDP broadcast announcements (fast when the Wi-Fi allows broadcasts).
/// 2. Active TCP probing of the local /24 subnet on [modelPort], used as a
///    fallback because broadcast reception is often blocked by Android
///    multicast filtering, Windows Firewall, or Wi-Fi AP isolation.
class LanModelShareService extends GetxService {
  static const modelPort = 50053;
  static const discoveryPort = 50054;
  static const _announce = 'privatelm-models-v1';

  final DownloadService _downloads = Get.find<DownloadService>();
  final peers = <LanModelPeer>[].obs;
  final isScanning = false.obs;
  final activeTransfers = <String, LanModelTransfer>{}.obs;
  final transferredBytes = 0.obs;

  HttpServer? _server;
  RawDatagramSocket? _discovery;
  Timer? _announceTimer;
  List<String> _localAddresses = const [];

  bool get supported => !kIsWeb;

  @override
  void onInit() {
    super.onInit();
    if (supported) unawaited(start());
  }

  Future<List<String>> _refreshLocalAddresses() async {
    try {
      final interfaces = await NetworkInterface.list(
          type: InternetAddressType.IPv4, includeLoopback: false);
      _localAddresses = interfaces
          .expand((i) => i.addresses)
          .where((a) => !a.isLoopback)
          .map((a) => a.address)
          .toList();
    } catch (_) {
      _localAddresses = const [];
    }
    return _localAddresses;
  }

  bool _isSelf(String host) => _localAddresses.contains(host);

  Future<void> start() async {
    if (_server != null || !supported) return;
    try {
      await _refreshLocalAddresses();
      _server = await HttpServer.bind(InternetAddress.anyIPv4, modelPort);
      _server!.listen(_handleRequest, onError: (_) {});
      _discovery =
          await RawDatagramSocket.bind(InternetAddress.anyIPv4, discoveryPort,
              reuseAddress: true,
              // reusePort is missing on Windows and rejected on Android.
              reusePort: PlatformCaps.supportsReusePort(PlatformCaps.current));
      _discovery!.broadcastEnabled = true;
      _discovery!.listen((event) {
        if (event != RawSocketEvent.read) return;
        final socket = _discovery;
        if (socket == null) return;
        final datagram = socket.receive();
        if (datagram == null) return;
        _recordAnnouncement(datagram.data, datagram.address.address);
      });
      _announceTimer =
          Timer.periodic(const Duration(seconds: 15), (_) => announce());
      await announce();
    } catch (_) {
      await stop();
    }
  }

  Future<void> stop() async {
    _announceTimer?.cancel();
    _announceTimer = null;
    _discovery?.close();
    _discovery = null;
    await _server?.close(force: true);
    _server = null;
  }

  Future<void> announce() async {
    final socket = _discovery;
    if (socket == null) return;
    final targets = <InternetAddress>[InternetAddress('255.255.255.255')];
    for (final address in await _refreshLocalAddresses()) {
      final parts = address.split('.');
      if (parts.length != 4) continue;
      targets.add(InternetAddress('${parts[0]}.${parts[1]}.${parts[2]}.255'));
    }
    final files = await _downloads.getDownloadedModels();
    final payload = utf8.encode(jsonEncode({
      'type': _announce,
      'port': modelPort,
      'name': Platform.localHostname,
      'models': files.where(_isShareable).toList(),
    }));
    for (final target in targets.toSet()) {
      try {
        socket.send(payload, target, discoveryPort);
      } catch (_) {}
    }
  }

  Future<void> scan() async {
    if (isScanning.value) return;
    isScanning.value = true;
    try {
      peers.clear();
      await announce();
      // UDP broadcast is unreliable on many devices/networks; probe the
      // subnet over TCP in parallel so discovery always works on the LAN.
      await _probeSubnet();
      // Give broadcast announcements a moment to arrive as well.
      await Future<void>.delayed(const Duration(seconds: 2));
      // Merge newly discovered models into already-known peers.
      await _refreshPeerModels();
    } finally {
      isScanning.value = false;
    }
  }

  Future<void> _probeSubnet() async {
    if (_localAddresses.isEmpty) await _refreshLocalAddresses();
    final candidates = <String>{};
    for (final address in _localAddresses) {
      final parts = address.split('.');
      if (parts.length != 4) continue;
      for (var i = 1; i <= 254; i++) {
        final ip = '${parts[0]}.${parts[1]}.${parts[2]}.$i';
        if (ip == address) continue;
        candidates.add(ip);
      }
    }
    final list = candidates.toList();
    const batchSize = 64;
    for (var i = 0; i < list.length; i += batchSize) {
      final batch = list.skip(i).take(batchSize);
      await Future.wait(batch.map(_probe));
      if (list.length > batchSize && i + batchSize < list.length) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  }

  Future<void> _probe(String ip) async {
    HttpClient? client;
    try {
      client = HttpClient()
        ..connectionTimeout = const Duration(milliseconds: 700);
      final request =
          await client.getUrl(Uri.http('$ip:$modelPort', '/models'));
      final response = await request.close();
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>();
        return;
      }
      final body = await response.transform(utf8.decoder).join();
      final models = (jsonDecode(body) as List? ?? const [])
          .whereType<String>()
          .where(_isShareable)
          .toList();
      if (models.isEmpty) return;
      _upsertPeer(
          LanModelPeer(host: ip, port: modelPort, name: ip, models: models));
    } catch (_) {
      // Nothing reachable on this address.
    } finally {
      client?.close(force: true);
    }
  }

  Future<void> _refreshPeerModels() async {
    for (final peer in List<LanModelPeer>.from(peers)) {
      try {
        final client = HttpClient()
          ..connectionTimeout = const Duration(seconds: 2);
        final request = await client
            .getUrl(Uri.http('${peer.host}:${peer.port}', '/models'));
        final response = await request.close();
        if (response.statusCode != HttpStatus.ok) {
          await response.drain<void>();
          client.close(force: true);
          continue;
        }
        final body = await response.transform(utf8.decoder).join();
        client.close(force: true);
        final models = (jsonDecode(body) as List? ?? const [])
            .whereType<String>()
            .where(_isShareable)
            .toList();
        _upsertPeer(LanModelPeer(
          host: peer.host,
          port: peer.port,
          name: peer.name,
          models: models,
        ));
      } catch (_) {}
    }
  }

  void _upsertPeer(LanModelPeer peer) {
    final existing = peers.indexWhere((p) => p.host == peer.host);
    if (existing >= 0) {
      peers[existing] = peer;
    } else {
      peers.add(peer);
    }
  }

  Future<String?> download(LanModelPeer peer, String filename) async {
    if (!_isShareable(filename)) return 'Invalid model filename';
    if (activeTransfers.containsKey(filename))
      return 'This model is already being copied';
    final uri = Uri.http('${peer.host}:${peer.port}', '/models/$filename');
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    final transfer = LanModelTransfer(filename);
    activeTransfers[filename] = transfer;
    String? path;
    var completed = false;
    try {
      final request = await client.getUrl(uri);
      final response = await request.close();
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>();
        return 'Remote device returned HTTP ${response.statusCode}';
      }
      transfer.totalBytes.value =
          response.contentLength > 0 ? response.contentLength : 0;
      transfer.status.value = 'Copying…';
      path = await _downloads.modelPath(filename);
      final output = File(path).openWrite();
      try {
        await for (final chunk in response) {
          output.add(chunk);
          transfer.transferredBytes.value += chunk.length;
          transferredBytes.value += chunk.length;
          final seconds =
              DateTime.now().difference(transfer.startedAt).inMilliseconds /
                  1000;
          if (seconds > 0) {
            transfer.bytesPerSecond.value =
                transfer.transferredBytes.value / seconds;
          }
        }
      } finally {
        await output.close();
      }
      completed = true;
    } catch (e) {
      transfer.status.value = 'Copy failed';
      return 'Could not copy model: $e';
    } finally {
      client.close(force: true);
      activeTransfers.remove(filename);
      if (!completed && path != null) {
        try {
          await File(path).delete();
        } catch (_) {}
      }
    }
    try {
      Get.find<ModelController>().refreshDownloaded();
    } catch (_) {}
    return null;
  }

  /// Copies [filename] from every peer that has it at once (chunked, with
  /// automatic failover to the remaining peers when one drops out).
  Future<String?> downloadMulti(
      String filename, List<LanModelPeer> peers) async {
    if (!_isShareable(filename)) return 'Invalid model filename';
    if (peers.isEmpty) return 'No device offers this model';
    if (activeTransfers.containsKey(filename)) {
      return 'This model is already being copied';
    }
    final transfer = LanModelTransfer(filename);
    activeTransfers[filename] = transfer;
    String? path;
    try {
      path = await _downloads.modelPath(filename);
      var total = 0;
      for (final peer in peers) {
        total = await _peerSize(peer, filename);
        if (total > 0) break;
      }
      if (total <= 0) return 'Could not determine the model size';
      final sources = <ChunkSource>[
        for (final peer in peers)
          HttpRangeChunkSource(
            Uri.http('${peer.host}:${peer.port}', '/models/$filename'),
            size: total,
            id: 'peer:${peer.host}',
            maxConcurrency: 4,
          ),
      ];
      transfer.totalBytes.value = total;
      transfer.status.value = 'Copying from ${sources.length} device(s)…';
      final expected = _downloads.verifiedHashFor(filename);
      final sha = await MultiSourceDownloader().download(
        sources: sources,
        totalSize: total,
        target: File(path),
        expectedSha256: expected,
        onProgress: (p) {
          transfer.transferredBytes.value = p.bytesDone;
          transfer.totalBytes.value = p.bytesTotal;
          transfer.bytesPerSecond.value = p.bytesPerSecond;
        },
      );
      await _downloads.recordVerified(filename, sha, total);
    } catch (e) {
      transfer.status.value = 'Copy failed';
      return 'Could not copy model: $e';
    } finally {
      activeTransfers.remove(filename);
    }
    try {
      Get.find<ModelController>().refreshDownloaded();
    } catch (_) {}
    return null;
  }

  Future<int> _peerSize(LanModelPeer peer, String filename) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 5);
    try {
      final request = await client
          .headUrl(Uri.http('${peer.host}:${peer.port}', '/models/$filename'));
      final response = await request.close();
      await response.drain<void>();
      return response.contentLength > 0 ? response.contentLength : 0;
    } catch (_) {
      return 0;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final path = request.uri.path;
    if (path == '/models') {
      final files = await _downloads.getDownloadedModels();
      request.response
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(files.where(_isShareable).toList()));
      await request.response.close();
      return;
    }
    if (path.startsWith('/models/')) {
      final filename = Uri.decodeComponent(path.substring('/models/'.length));
      if (!_isShareable(filename)) {
        request.response.statusCode = HttpStatus.badRequest;
        await request.response.close();
        return;
      }
      final file = File(await _downloads.modelPath(filename));
      if (!await file.exists()) {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }
      request.response.headers.contentType =
          ContentType('application', 'octet-stream');
      request.response.headers.set('Accept-Ranges', 'bytes');
      final total = await file.length();
      // Range support is what lets another device pull chunks of this file in
      // parallel with other copies (multi-source download).
      final range = _parseRange(request.headers.value(HttpHeaders.rangeHeader), total);
      if (range != null) {
        final (start, end) = range;
        request.response.statusCode = HttpStatus.partialContent;
        request.response.headers
            .set('Content-Range', 'bytes $start-$end/$total');
        request.response.contentLength = end - start + 1;
        final raf = await file.open();
        try {
          await raf.setPosition(start);
          var remaining = end - start + 1;
          const block = 1 << 20;
          while (remaining > 0) {
            final bytes = await raf.read(remaining > block ? block : remaining);
            if (bytes.isEmpty) break;
            request.response.add(bytes);
            remaining -= bytes.length;
          }
        } finally {
          await raf.close();
        }
        await request.response.close();
        return;
      }
      request.response.contentLength = total;
      await request.response.addStream(file.openRead());
      await request.response.close();
      return;
    }
    request.response.statusCode = HttpStatus.notFound;
    await request.response.close();
  }

  void _recordAnnouncement(List<int> data, String host) {
    try {
      final json = jsonDecode(utf8.decode(data)) as Map<String, dynamic>;
      if (json['type'] != _announce || _isSelf(host)) return;
      final models = (json['models'] as List? ?? const [])
          .whereType<String>()
          .where(_isShareable)
          .toList();
      _upsertPeer(LanModelPeer(
        host: host,
        port: (json['port'] as num?)?.toInt() ?? modelPort,
        name: json['name'] as String? ?? host,
        models: models,
      ));
    } catch (_) {}
  }

  /// Parses `Range: bytes=start-end` into an inclusive (start, end) pair.
  /// Returns null for malformed or unsatisfiable ranges (served as full file).
  static (int, int)? parseRangeHeader(String? header, int total) =>
      _parseRange(header, total);

  static (int, int)? _parseRange(String? header, int total) {
    if (header == null || total <= 0) return null;
    final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(header.trim());
    if (match == null) return null;
    final rawStart = match.group(1) ?? '';
    final rawEnd = match.group(2) ?? '';
    if (rawStart.isEmpty && rawEnd.isEmpty) return null;
    int start;
    int end;
    if (rawStart.isEmpty) {
      // Suffix range: last N bytes.
      final suffix = int.tryParse(rawEnd);
      if (suffix == null || suffix <= 0) return null;
      start = suffix >= total ? 0 : total - suffix;
      end = total - 1;
    } else {
      start = int.parse(rawStart);
      end = rawEnd.isEmpty ? total - 1 : int.parse(rawEnd);
    }
    if (start < 0 || start >= total) return null;
    if (end >= total) end = total - 1;
    if (end < start) return null;
    return (start, end);
  }

  static bool _isShareable(String filename) {
    if (filename.isEmpty || filename.contains('/') || filename.contains('\\')) {
      return false;
    }
    final lower = filename.toLowerCase();
    return lower.endsWith('.gguf') ||
        lower.endsWith('.litertlm') ||
        lower.endsWith('.safetensors') ||
        lower.endsWith('.bin');
  }

  @override
  void onClose() {
    unawaited(stop());
    super.onClose();
  }
}
