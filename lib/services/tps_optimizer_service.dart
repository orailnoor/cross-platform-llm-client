import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:get/get.dart';

import '../core/constants.dart';
import 'app_log_service.dart';
import 'cluster_service.dart';
import 'device_info_service.dart';
import 'hive_service.dart';
import 'inference_service.dart';

/// One tuning decision taken by [TpsOptimizerService].
class TpsProfile {
  final int contextSize;
  final int threads;
  final int gpuLayers;
  final double ramGbLocal;
  final double ramGbWorkers;
  final String reason;

  const TpsProfile({
    required this.contextSize,
    required this.threads,
    required this.gpuLayers,
    required this.ramGbLocal,
    required this.ramGbWorkers,
    required this.reason,
  });

  double get totalRamGb => ramGbLocal + ramGbWorkers;

  Map<String, Object> toJson() => {
        'contextSize': contextSize,
        'threads': threads,
        'gpuLayers': gpuLayers,
        'ramGbLocal': ramGbLocal,
        'ramGbWorkers': ramGbWorkers,
        'reason': reason,
        'at': DateTime.now().toIso8601String(),
      };

  @override
  String toString() =>
      'ctx=$contextSize threads=$threads gpuLayers=$gpuLayers '
      'RAM ${totalRamGb.toStringAsFixed(1)}GB '
      '(${ramGbLocal.toStringAsFixed(1)} local + ${ramGbWorkers.toStringAsFixed(1)} workers)';
}

/// Re-tunes inference settings live whenever the device landscape changes:
/// free RAM moves, cluster workers join or leave, or the CPU/GPU layout
/// changes. The optimizer only applies settings while the engine is idle;
/// during generation it records the pending profile and applies it as soon
/// as the run finishes, so a device change never kills a running reply.
///
/// Policy (kept deliberately conservative):
///  * context: the largest GGUF context step whose KV cache fits in a
///    quarter of the RAM we can see (local + workers), capped by the
///    device's safe maximum. KV for big MoE models is ~80 MB per 1K tokens.
///  * threads: measured best on desktops (8 threads on the 8c/16t box;
///    more collapses); phones keep the native big-core auto choice.
///  * GPU layers: all layers when a GPU is selected in the cluster view,
///    otherwise none.
class TpsOptimizerService extends GetxService {
  static const String _tag = 'TpsOptimizer';

  /// KV cache cost per 1K context tokens for the big MoE models, in GB.
  /// (40 layers, GQA 2 KV heads, head_dim 256 -> ~80 MB / 1K.)
  static const double _kvGbPer1k = 0.08;

  /// Keep KV under this share of the visible RAM.
  static const double _kvRamShare = 0.25;

  /// Desktops measured on this fleet:
  ///  * 8 logical cores  -> 6 threads best, 8 collapses (0.29 vs 2.78 TPS)
  ///  * 24 logical cores -> 9 threads best (32.8 TPS), 24 collapses
  /// Rule: two threads fewer than the logical count on small CPUs, 9 on big.
  static int desktopThreadsFor(int logicalCores) {
    if (logicalCores <= 8) return logicalCores > 2 ? logicalCores - 2 : logicalCores;
    return 9;
  }

  /// Threads the native bridge should use for decode and batch work.
  /// Desktops take the measured sweet spot above; phones return 0 so the
  /// native plugin keeps its big-core choice.
  static int threadsForDevice(int logicalCores, {required bool desktop}) {
    if (!desktop) return 0;
    return desktopThreadsFor(logicalCores);
  }

  /// Physical batch size (llama.cpp `n_ubatch`) for the native bridge.
  /// Measured on the i5-8350U: 128–512 are within noise for decode and 1024
  /// is slower; a smaller ubatch shrinks the compute buffer, which matters
  /// on memory-tight phones. Unknown RAM (0) keeps the 512 default.
  static int ubatchForDevice({required int availableRamMb}) {
    if (availableRamMb > 0 && availableRamMb < 2048) return 128;
    if (availableRamMb > 0 && availableRamMb < 4096) return 256;
    return 512;
  }

  /// Flash attention for the Android plugin. On by default: llama.cpp needs
  /// it for a quantized KV cache, and with f16 it is neutral to faster.
  static int flashAttnDefault() => 1;

  /// KV-cache element type for a context of [contextSize] tokens. Below 8K
  /// the f16 cache is small and quantization only adds dequant work; from 8K
  /// on, q8_0 halves the cache and the bandwidth attention needs.
  static String kvCacheTypeForContext(int contextSize) {
    return contextSize >= 8192 ? 'q8_0' : 'f16';
  }

  /// Threads for the Android plugin. An explicit cluster-view setting wins,
  /// clamped to the device's logical cores; otherwise every core is used
  /// (the old default).
  static int androidThreads(
      {required int configured, required int logicalCores}) {
    final maxThreads = logicalCores.clamp(1, 256);
    if (configured > 0) return configured.clamp(1, maxThreads);
    return maxThreads;
  }

  final HiveService _hive = Get.find<HiveService>();
  final DeviceInfoService _device = Get.find<DeviceInfoService>();
  final InferenceService _inference = Get.find<InferenceService>();

  ClusterService? get _cluster =>
      Get.isRegistered<ClusterService>() ? Get.find<ClusterService>() : null;

  final enabled = true.obs;
  final lastProfile = Rxn<TpsProfile>();
  final pendingApply = false.obs;
  final applies = 0.obs;

  Timer? _debounce;
  final List<StreamSubscription<dynamic>> _subs = [];

  Future<TpsOptimizerService> init() async {
    enabled.value =
        _hive.getSetting<bool>(AppConstants.keyTpsAutoOptimize) ?? true;

    _subs.add(_device.availableRamGB.listen(
        (_) => _schedule('RAM changed'),
        onError: (_) {}));
    _subs.add(_device.deviceTier.listen(
        (_) => _schedule('device tier changed'),
        onError: (_) {}));

    final cluster = _cluster;
    if (cluster != null) {
      _subs.add(cluster.workers.listen(
          (_) => _schedule('cluster workers changed'),
          onError: (_) {}));
      _subs.add(cluster.split.listen(
          (_) => _schedule('cluster split changed'),
          onError: (_) {}));
      _subs.add(cluster.localCpuDevice.listen(
          (_) => _schedule('CPU/GPU layout changed'),
          onError: (_) {}));
    }

    // A profile computed during generation waits for the run to finish.
    _subs.add(_inference.isGenerating.listen((generating) {
      if (!generating && pendingApply.value) {
        _apply(reason: 'deferred apply (generation finished)');
      }
    }, onError: (_) {}));

    _schedule('startup', immediate: true);
    return this;
  }

  Future<void> setEnabled(bool value) async {
    enabled.value = value;
    await _hive.setSetting(AppConstants.keyTpsAutoOptimize, value);
    if (value) _schedule('enabled');
  }

  /// Manual re-run (e.g. a button in the UI).
  void optimizeNow() => _apply(reason: 'manual');

  void _schedule(String why, {bool immediate = false}) {
    if (!enabled.value) return;
    _debounce?.cancel();
    _debounce = Timer(Duration(milliseconds: immediate ? 0 : 2500), () {
      _apply(reason: why);
    });
  }

  TpsProfile _compute(String reason) {
    final cluster = _cluster;
    final workerRamMb = cluster == null
        ? 0
        : cluster.workers.fold<int>(0, (sum, w) => sum + (w.ramMb ?? 0));
    final cpu = cluster?.localCpuDevice.value;
    final cores =
        cpu == null ? 8 : (cpu.allocatedCores > 0 ? cpu.allocatedCores : cpu.logicalCores);

    return computeProfile(
      localRamGb: _device.availableRamGB.value,
      workerRamGb: workerRamMb / 1024.0,
      maxSafeContext: _device.maxSafeContextSize,
      desktop: !kIsWeb && (Platform.isLinux || Platform.isWindows || Platform.isMacOS),
      cores: cores,
      gpuSelected:
          cluster != null && cluster.localGpuDevices.any((d) => d.selected),
      reason: reason,
    );
  }

  /// Pure policy: no services, no platform lookups. Unit-tested in
  /// test/tps_optimizer_test.dart.
  static TpsProfile computeProfile({
    required double localRamGb,
    required double workerRamGb,
    required int maxSafeContext,
    required bool desktop,
    required int cores,
    required bool gpuSelected,
    required String reason,
  }) {
    final visibleRam = localRamGb + workerRamGb;

    // Context: largest step whose KV cache fits the RAM budget.
    final budgetGb = visibleRam * _kvRamShare;
    final maxByRam = (budgetGb / _kvGbPer1k * 1024).floor();
    var ctx = 1024;
    for (final step in AppConstants.ggufContextSizeSteps) {
      if (step <= maxByRam) ctx = step;
    }
    if (ctx > maxSafeContext) ctx = maxSafeContext;
    if (ctx < 1024) ctx = 1024;

    // Threads: phones keep the native big-core auto choice (0).
    int threads = 0;
    if (desktop) {
      threads = desktopThreadsFor(cores);
    }

    return TpsProfile(
      contextSize: ctx,
      threads: threads,
      gpuLayers: gpuSelected ? -1 : 0,
      ramGbLocal: localRamGb,
      ramGbWorkers: workerRamGb,
      reason: reason,
    );
  }

  void _apply({required String reason}) {
    if (!enabled.value) return;
    final profile = _compute(reason);
    lastProfile.value = profile;

    if (_inference.isGenerating.value) {
      pendingApply.value = true;
      _log('deferred while generating: $profile');
      return;
    }
    pendingApply.value = false;

    _hive.setSetting(AppConstants.keyContextSize, profile.contextSize);
    _hive.setSetting(
        AppConstants.keyTpsLastProfile, jsonEncode(profile.toJson()));

    final cluster = _cluster;
    // Never override a thread count the user picked in the cluster view.
    // Thread tuning is opt-in (default off): silently lowering the CPU
    // allocation is not what users expect from an "optimizer".
    final threadsAuto =
        _hive.getSetting<bool>(AppConstants.keyTpsThreadsAuto) ?? false;
    if (cluster != null && profile.threads > 0 && threadsAuto) {
      cluster.setCpuThreads(profile.threads);
    }

    applies.value++;
    _log('applied ($reason): $profile');
  }

  void _log(String message) {
    if (Get.isRegistered<AppLogService>()) {
      Get.find<AppLogService>().info('[$_tag] $message');
    }
  }

  @override
  void onClose() {
    _debounce?.cancel();
    for (final sub in _subs) {
      sub.cancel();
    }
    super.onClose();
  }
}
