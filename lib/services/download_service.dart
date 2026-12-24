import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import '../controllers/model_controller.dart';
import '../core/ui.dart';
import 'hive_service.dart';
import 'lan_model_share_service.dart';
import 'storage/chunk_source.dart';
import 'storage/multi_source_downloader.dart' show MultiSourceDownloader, sha256File;
import 'storage/model_integrity.dart';
import 'update_service.dart';

import 'download_native.dart' if (dart.library.html) 'download_web.dart'
    as platform_dl;

/// State for an individual download.
class DownloadProgress {
  final String filename;
  final RxDouble progress = 0.0.obs;
  final RxInt downloadedBytes = 0.obs;
  final RxInt totalBytes = 0.obs;
  final RxDouble bytesPerSecond = 0.0.obs;
  final RxBool isPaused = false.obs;

  /// Human-readable state from the downloader ("Waiting to start...",
  /// "Paused: waiting for network", ...); empty while simply downloading.
  final RxString status = ''.obs;
  DateTime startedAt = DateTime.now();

  DownloadProgress({required this.filename});

  Duration? get eta {
    final speed = bytesPerSecond.value;
    final total = totalBytes.value;
    if (speed <= 0 || total <= 0) return null;
    final remaining = total - downloadedBytes.value;
    if (remaining <= 0) return Duration.zero;
    return Duration(seconds: (remaining / speed).ceil());
  }
}

/// Service for downloading GGUF model files with progress tracking.
/// On web: downloads are not supported (models are too large for browser).
class DownloadService extends GetxService with WidgetsBindingObserver {
  /// Currently active downloads.
  final activeDownloads = <String, DownloadProgress>{}.obs;
  final _nativeDownloadIds = <String, int>{};
  // Kept so a stalled system download can be retried with our own downloader.
  final _nativeDownloadUrls = <String, String>{};
  // Expected SHA-256 per file for the current download session.
  final _expectedSha = <String, String>{};

  HiveService get _hive => Get.find<HiveService>();

  /// Verified SHA-256 of a downloaded file, if it was checked before.
  String? verifiedHashFor(String filename) {
    final entry = _verifiedHashes[filename];
    return entry is Map ? entry['sha256'] as String? : null;
  }

  /// Records a hash that was verified elsewhere (e.g. a LAN copy).
  Future<void> recordVerified(String filename, String sha256, int size) =>
      _recordVerified(filename, sha256, size);

  /// Verified hashes persisted across restarts: filename → {sha256, size}.
  Map<String, dynamic> get _verifiedHashes {
    final raw = _hive.getSetting<Map>('model_sha256');
    return raw == null ? {} : Map<String, dynamic>.from(raw);
  }

  bool get isDownloadingAny => activeDownloads.isNotEmpty;

  /// Whether the platform supports downloading models.
  bool get supportsDownload => !kIsWeb;

  Future<String> get modelsDir async => await platform_dl.getModelsDir();

  Future<String> modelPath(String filename) async {
    return '${await modelsDir}/$filename';
  }

  Future<bool> isModelDownloaded(String filename) async {
    if (kIsWeb) return false;
    return await platform_dl.isModelDownloaded(await modelPath(filename));
  }

  Future<List<String>> getDownloadedModels() async {
    if (kIsWeb) return [];
    return await platform_dl.getDownloadedModels(await modelsDir);
  }

  Future<int> getModelSize(String filename) async {
    if (kIsWeb) return 0;
    return await platform_dl.getModelSize(await modelPath(filename));
  }

  Future<int> getRemoteFileSize(String url, {String? authToken}) async {
    if (kIsWeb) return 0;
    return await platform_dl.getRemoteFileSize(url, authToken: authToken);
  }

  @override
  void onInit() {
    super.onInit();

    if (!kIsWeb && Platform.isAndroid) {
      WidgetsBinding.instance.addObserver(this);

      // Initial reconciliation on startup
      reconcileActiveDownloads();

      // Permanent channel progress listener
      const MethodChannel('com.aichat.ai_chat/model_import')
          .setMethodCallHandler((call) async {
        if (call.method == 'importProgress') {
          final data = Map<String, dynamic>.from(call.arguments as Map);
          final filename = data['filename'] as String;
          final downloaded = (data['copiedBytes'] as num).toInt();
          final total = (data['totalBytes'] as num).toInt();
          final speed = (data['bytesPerSecond'] as num).toDouble();
          final status = data['status'] as String;

          // App update downloads are handled by UpdateService, not the
          // model download list.
          if (filename.startsWith('update:')) {
            if (Get.isRegistered<UpdateService>()) {
              Get.find<UpdateService>().onNativeProgress(
                  filename.substring(7), downloaded, total, status);
            }
            return;
          }

          var progress = activeDownloads[filename];
          if (progress == null &&
              (status == 'Downloading...' ||
                  status == 'Downloading to phone...' ||
                  status == 'Waiting to start...' ||
                  status.startsWith('Paused') ||
                  status.startsWith('Importing') ||
                  status.startsWith('Saving'))) {
            progress = DownloadProgress(filename: filename);
            activeDownloads[filename] = progress;
          }
          if (progress != null) {
            progress.downloadedBytes.value = downloaded;
            progress.totalBytes.value = total;
            progress.bytesPerSecond.value = speed;
            progress.status.value = status == 'Downloading...' ? '' : status;
            if (total > 0) {
              progress.progress.value = downloaded / total;
            }

            // Copy to the Downloads folder ("save:<name>") finished.
            if (status == 'Saved to Downloads' || status == 'Save failed') {
              activeDownloads.remove(filename);
              return;
            }

            if (status == 'Download complete') {
              activeDownloads.remove(filename);
              _nativeDownloadIds.remove(filename);
              _nativeDownloadUrls.remove(filename);
              // Trigger reload
              try {
                Get.find<ModelController>().refreshDownloaded();
              } catch (_) {}
              // Verify the finished file against the Hugging Face hash once.
              unawaited(_verifyAfterDownload(filename));
            } else if (status == 'Download stalled') {
              // The system downloader never started (common on some OEM
              // ROMs); retry with the app's own resumable downloader.
              _nativeDownloadIds.remove(filename);
              final url = _nativeDownloadUrls.remove(filename);
              if (url == null) {
                activeDownloads.remove(filename);
              } else {
                unawaited(_directDownloadAfterStall(url, filename, progress));
              }
            } else if (status.startsWith('Download failed') ||
                status == 'Download cancelled') {
              activeDownloads.remove(filename);
              _nativeDownloadIds.remove(filename);
              _nativeDownloadUrls.remove(filename);
              if (status.startsWith('Download failed')) {
                _notifyFailure(filename, status);
              }
            }
          }

          // Also update ModelController import state in real-time if it is currently importing
          try {
            final modelCtrl = Get.find<ModelController>();
            if (modelCtrl.isImporting.value) {
              final isPhoneDownload =
                  modelCtrl.importStatus.value.contains('phone') ||
                      modelCtrl.importStatus.value.contains('Starting');

              modelCtrl.importFileName.value = filename;
              modelCtrl.importStatus.value = status;
              modelCtrl.importCopiedBytes.value = downloaded;
              modelCtrl.importTotalBytes.value = total;
              modelCtrl.importBytesPerSecond.value = speed;

              if (status == 'Download complete' ||
                  status.startsWith('Download failed') ||
                  status == 'Download cancelled') {
                if (status == 'Download complete' && isPhoneDownload) {
                  showToast(
                    'Saved to Downloads',
                    'Import this file to use it in the app.',
                    tone: ToastTone.success,
                    duration: const Duration(seconds: 5),
                  );
                }
                Future.delayed(const Duration(seconds: 3), () {
                  if (modelCtrl.importStatus.value == status) {
                    modelCtrl.isImporting.value = false;
                    modelCtrl.importFileName.value = '';
                    modelCtrl.importStatus.value = '';
                  }
                });
              }
            }
          } catch (_) {}
        }
        return null;
      });
    }
  }

  @override
  void onClose() {
    if (!kIsWeb && Platform.isAndroid) {
      WidgetsBinding.instance.removeObserver(this);
    }
    super.onClose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      reconcileActiveDownloads();
    }
  }

  Future<void> reconcileActiveDownloads() async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      final list = await platform_dl.getActiveNativeDownloads();
      final recoveredFilenames = <String>{};
      for (final item in list) {
        final id = item['downloadId'] as int;
        final filename = item['filename'] as String;
        final downloaded = item['downloaded'] as int;
        final total = item['total'] as int;
        final status = item['status'] as String;
        recoveredFilenames.add(filename);

        _nativeDownloadIds[filename] = id;

        final progress =
            activeDownloads[filename] ?? DownloadProgress(filename: filename);
        progress.downloadedBytes.value = downloaded;
        progress.totalBytes.value = total;
        progress.bytesPerSecond.value = 0;
        progress.progress.value = total > 0 ? downloaded / total : 0;
        progress.isPaused.value = status == 'Paused';
        if (!activeDownloads.containsKey(filename)) {
          activeDownloads[filename] = progress;
        }
      }

      // Remove UI entries whose native DownloadManager jobs no longer exist.
      final staleFilenames = _nativeDownloadIds.keys
          .where((filename) => !recoveredFilenames.contains(filename))
          .toList();
      for (final filename in staleFilenames) {
        _nativeDownloadIds.remove(filename);
        activeDownloads.remove(filename);
      }
    } catch (e) {
      print('[DownloadService] Failed to reconcile active downloads: $e');
    }
  }

  Future<String> downloadModel({
    required String url,
    required String filename,
    String? authToken,
  }) async {
    if (kIsWeb) return 'ERROR: Downloading models is not supported on web.';

    final downloadProgress = DownloadProgress(filename: filename);
    activeDownloads[filename] = downloadProgress;

    // Fetch the file hash Hugging Face publishes for this file once, so the
    // finished download can be verified before the model is ever loaded.
    final expected = await _expectedHashFor(url, filename, authToken: authToken);
    if (expected != null) _expectedSha[filename] = expected;

    // If another device in the LAN already has this model, pull from it in
    // parallel with the internet source instead of making the user choose.
    final peers = _lanPeersWith(filename);
    if (peers.isNotEmpty) {
      try {
        return await _multiSourceDownload(
            url, filename, downloadProgress, peers,
            authToken: authToken);
      } catch (e) {
        print('[DownloadService] Multi-source download failed, falling '
            'back to the normal downloader: $e');
        activeDownloads[filename] = downloadProgress;
      }
    }

    if (Platform.isAndroid) {
      try {
        final modelsDirectory = await modelsDir;
        final result = await platform_dl.startNativeDownload(
          url: url,
          filename: filename,
          modelsDir: modelsDirectory,
        );
        if (result != null) {
          final id = result['downloadId'] as int;
          _nativeDownloadIds[filename] = id;
          _nativeDownloadUrls[filename] = url;
          return 'NATIVE_BACKGROUND_STARTED';
        }
        throw Exception('Native download failed to start.');
      } catch (e) {
        activeDownloads.remove(filename);
        rethrow;
      }
    } else {
      // iOS/desktop: the app's own resumable downloader.
      return _directDownload(url, filename, downloadProgress,
          authToken: authToken);
    }
  }

  /// Expected SHA-256 for [filename]: already verified, already expected, or
  /// fetched once from Hugging Face.
  Future<String?> _expectedHashFor(String url, String filename,
      {String? authToken}) async {
    final verified = _verifiedHashes[filename];
    if (verified is Map && verified['sha256'] is String) {
      return verified['sha256'] as String;
    }
    final known = _persistedExpected()[filename];
    if (known is String && known.isNotEmpty) return known;
    final fetched = await fetchHfSha256(url, authToken: authToken);
    if (fetched != null) {
      final map = _persistedExpected();
      map[filename] = fetched;
      await _hive.setSetting('model_sha_expected', map);
    }
    return fetched;
  }

  Map<String, dynamic> _persistedExpected() {
    final raw = _hive.getSetting<Map>('model_sha_expected');
    return raw == null ? <String, dynamic>{} : Map<String, dynamic>.from(raw);
  }

  /// LAN devices that already hold [filename].
  List<LanModelPeer> _lanPeersWith(String filename) {
    if (!Get.isRegistered<LanModelShareService>()) return const [];
    return Get.find<LanModelShareService>()
        .peers
        .where((peer) => peer.models.contains(filename))
        .toList();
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

  /// Pulls one file from the internet and every LAN copy at once, then
  /// verifies the whole-file hash.
  Future<String> _multiSourceDownload(
    String url,
    String filename,
    DownloadProgress progress,
    List<LanModelPeer> peers, {
    String? authToken,
  }) async {
    final savePath = await modelPath(filename);
    var total = await getRemoteFileSize(url, authToken: authToken);
    if (total <= 0) {
      for (final peer in peers) {
        total = await _peerSize(peer, filename);
        if (total > 0) break;
      }
    }
    if (total <= 0) throw Exception('unknown file size');
    final headers = authToken == null || authToken.isEmpty
        ? const <String, String>{}
        : {HttpHeaders.authorizationHeader: 'Bearer $authToken'};
    final sources = <ChunkSource>[
      HttpRangeChunkSource(Uri.parse(url),
          size: total,
          id: 'internet',
          maxConcurrency: 4,
          headers: headers),
      for (final peer in peers)
        HttpRangeChunkSource(
          Uri.http('${peer.host}:${peer.port}', '/models/$filename'),
          size: total,
          id: 'peer:${peer.host}',
          maxConcurrency: 4,
          // LAN copies are usually far faster than the internet link.
          speedGbps: 1.0,
        ),
    ];
    progress.startedAt = DateTime.now();
    progress.status.value = 'Pulling from ${sources.length} sources…';
    final sha = await MultiSourceDownloader().download(
      sources: sources,
      totalSize: total,
      target: File(savePath),
      expectedSha256: _expectedSha[filename],
      onProgress: (p) {
        progress.downloadedBytes.value = p.bytesDone;
        progress.totalBytes.value = p.bytesTotal;
        progress.progress.value = p.fraction;
        progress.bytesPerSecond.value = p.bytesPerSecond;
      },
    );
    activeDownloads.remove(filename);
    await _recordVerified(filename, sha, total);
    showToast('Download complete',
        '$filename · pulled from ${sources.length} sources',
        tone: ToastTone.success);
    try {
      Get.find<ModelController>().refreshDownloaded();
    } catch (_) {}
    return 'SUCCESS';
  }

  /// Stores a verified hash (Hive + sidecar next to the file) so a later
  /// launch can trust the file without re-reading it.
  Future<void> _recordVerified(
      String filename, String sha256, int size) async {
    final map = _verifiedHashes;
    map[filename] = {'sha256': sha256, 'size': size};
    await _hive.setSetting('model_sha256', map);
    final expected = _persistedExpected()..remove(filename);
    await _hive.setSetting('model_sha_expected', expected);
    try {
      final path = await modelPath(filename);
      await File('$path.sha256')
          .writeAsString('{"sha256":"$sha256","size":$size}');
    } catch (_) {}
  }

  /// Verifies a finished download once. A mismatch (truncated file, bad peer,
  /// tampering) deletes it instead of letting the app load it.
  Future<void> _verifyAfterDownload(String filename) async {
    final expected =
        _expectedSha[filename] ?? _persistedExpected()[filename];
    if (expected is! String || expected.isEmpty) return;
    final path = await modelPath(filename);
    final file = File(path);
    if (!await file.exists()) return;
    final size = await file.length();
    final actual = await Isolate.run(() => sha256File(File(path)));
    if (actual.toLowerCase() != expected.toLowerCase()) {
      try {
        await file.delete();
      } catch (_) {}
      _expectedSha.remove(filename);
      _notifyFailure(filename,
          'SHA-256 mismatch: the file was incomplete or tampered with and '
          'has been deleted.');
      try {
        await Get.find<ModelController>().refreshDownloaded();
      } catch (_) {}
      return;
    }
    await _recordVerified(filename, actual, size);
  }

  Future<String> _directDownload(
    String url,
    String filename,
    DownloadProgress downloadProgress, {
    String? authToken,
  }) async {
    final savePath = await modelPath(filename);
    downloadProgress.startedAt = DateTime.now();
    try {
      final result = await platform_dl.downloadModel(
        url: url,
        savePath: savePath,
        authToken: authToken,
        onProgress: (received, total) {
          downloadProgress.status.value = '';
          downloadProgress.downloadedBytes.value = received;
          downloadProgress.totalBytes.value = total;
          final elapsed = DateTime.now()
              .difference(downloadProgress.startedAt)
              .inMilliseconds;
          if (elapsed > 0) {
            downloadProgress.bytesPerSecond.value = received / (elapsed / 1000);
          }
          if (total > 0) {
            downloadProgress.progress.value = received / total;
          }
        },
      );
      activeDownloads.remove(filename);
      if (result != 'PAUSED') {
        await _verifyAfterDownload(filename);
      }
      return result;
    } catch (e) {
      activeDownloads.remove(filename);
      rethrow;
    }
  }

  Future<void> _directDownloadAfterStall(
      String url, String filename, DownloadProgress progress) async {
    progress.status.value = 'Switching to direct download...';
    try {
      final result = await _directDownload(url, filename, progress);
      if (result != 'PAUSED') {
        try {
          await Get.find<ModelController>().refreshDownloaded();
        } catch (_) {}
      }
    } catch (e) {
      _notifyFailure(filename, '$e');
    }
  }

  void _notifyFailure(String filename, String message) {
    showToast(
      'Download failed',
      '$filename: ${message.replaceFirst('Download failed: ', '')}',
      tone: ToastTone.error,
      duration: const Duration(seconds: 6),
    );
  }

  void pauseDownload(String filename) {
    final nativeId = _nativeDownloadIds[filename];
    if (nativeId != null && Platform.isAndroid) {
      platform_dl.cancelNativeDownload(
          downloadId: nativeId, filename: filename);
      activeDownloads.remove(filename);
      _nativeDownloadIds.remove(filename);
      _nativeDownloadUrls.remove(filename);
    } else {
      platform_dl.pauseDownload(filename);
      activeDownloads[filename]?.isPaused.value = true;
    }
  }

  Future<void> deleteModel(String filename) async {
    if (kIsWeb) return;
    final nativeId = _nativeDownloadIds[filename];
    if (nativeId != null && Platform.isAndroid) {
      await platform_dl.cancelNativeDownload(
          downloadId: nativeId, filename: filename);
      _nativeDownloadIds.remove(filename);
    }
    await platform_dl.deleteModel(await modelPath(filename));
  }

  static String formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  static String formatWholeMb(int bytes) {
    if (bytes <= 0) return '0 MB';
    final mb = (bytes / (1024 * 1024)).round().clamp(1, 1 << 31);
    return '$mb MB';
  }

  static String formatSpeed(double bytesPerSecond) {
    return '${formatBytes(bytesPerSecond.round())}/s';
  }

  static String formatDuration(Duration? duration) {
    if (duration == null) return '--';
    if (duration.inHours > 0) {
      return '${duration.inHours}h ${duration.inMinutes.remainder(60)}m';
    }
    if (duration.inMinutes > 0) {
      return '${duration.inMinutes}m ${duration.inSeconds.remainder(60)}s';
    }
    return '${duration.inSeconds}s';
  }
}
