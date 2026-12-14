// Linux inference engine — talks to libplm_bridge.so (see linux/bridge/
// plm_bridge.cpp) via dart:ffi. Implements the same surface the app expects
// from llama_flutter_android's LlamaController on Android/iOS, so
// inference_android.dart can delegate to it on Linux desktop.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart' as ffi;
import 'package:llama_flutter_android/llama_flutter_android.dart'
    show ChatMessage, ContextInfo, GpuInfo;

const String kBridgeLibraryWindows = 'plm_bridge.dll';
const String kBridgeLibraryPosix = 'libplm_bridge.so';

String get kBridgeLibrary =>
    Platform.isWindows ? kBridgeLibraryWindows : kBridgeLibraryPosix;

DynamicLibrary? _cachedDylib;

DynamicLibrary _openBridge() {
  return _cachedDylib ??= DynamicLibrary.open(kBridgeLibrary);
}

// ── FFI signatures ──────────────────────────────────────────────────────────

typedef _VersionC = Int32 Function();
typedef _LastErrorC = Pointer<ffi.Utf8> Function();
typedef _SetQuietC = Void Function(Int32);
typedef _SetClusterC = Void Function(
    Pointer<Pointer<ffi.Utf8>>, Pointer<Float>, Int32, Float);
typedef _WorkerStartC = Int32 Function(Pointer<ffi.Utf8>, Int32);
typedef _WorkerRunningC = Int32 Function();
typedef _WorkerStopC = Int32 Function();
typedef _GpuCountC = Int32 Function();
typedef _GpuNameC = Pointer<ffi.Utf8> Function(Int32);
typedef _GpuMemoryC = Uint64 Function(Int32);
typedef _GpuSpeedC = Double Function(Int32);
typedef _GpuCheckSpeedC = Double Function(Int32);
typedef _GpuErrorC = Int32 Function(Int32);
typedef _GpuIsIgpuC = Int32 Function(Int32);
typedef _GpuSelectionC = Void Function(Pointer<Int32>, Int32);
typedef _ProgressNative = Void Function(Float);
typedef _LoadStartC = Int32 Function(Pointer<ffi.Utf8>, Pointer<ffi.Utf8>,
    Int32, Int32, Int32, Pointer<NativeFunction<_ProgressNative>>);
typedef _LoadStartExC = Int32 Function(
    Pointer<ffi.Utf8>, // model path
    Int32, // n_ctx
    Int32, // threads
    Int32, // threads_batch
    Int32, // gpu layers
    Int32, // n_batch
    Int32, // n_ubatch
    Int32, // flash attention (-1 auto, 0 off, 1 on)
    Int32, // KV type K (ggml_type, 0 = default)
    Int32, // KV type V
    Int32, // use mmap (-1 auto, 0 no, 1 yes)
    Int32, // use mlock
    Pointer<NativeFunction<_ProgressNative>>);
typedef _KvTypeFromNameC = Int32 Function(Pointer<ffi.Utf8>);
typedef _SetPrefixReuseC = Void Function(Int32);
typedef _LoadStateC = Int32 Function();
typedef _LoadProgressC = Float Function();
typedef _LoadErrorC = Pointer<ffi.Utf8> Function();
typedef _IsLoadedC = Int32 Function();
typedef _StopC = Void Function();
typedef _GenStartC = Int32 Function(
    Pointer<Pointer<ffi.Utf8>>,
    Pointer<Pointer<ffi.Utf8>>,
    Int32,
    Double,
    Double,
    Int32,
    Double,
    Double,
    Int32,
    Int32);
typedef _GenStateC = Int32 Function();
typedef _GenTakeC = Int32 Function(Pointer<ffi.Utf8>, Int32);
typedef _GenErrorC = Pointer<ffi.Utf8> Function();
typedef _TokensUsedC = Int32 Function();
typedef _ContextSizeC = Int32 Function();
typedef _TemplateSourceC = Pointer<ffi.Utf8> Function();
typedef _FreeC = Void Function();

// Dart side
typedef _VersionD = int Function();
typedef _LastErrorD = Pointer<ffi.Utf8> Function();
typedef _SetQuietD = void Function(int);
typedef _SetClusterD = void Function(
    Pointer<Pointer<ffi.Utf8>>, Pointer<Float>, int, double);
typedef _WorkerStartD = int Function(Pointer<ffi.Utf8>, int);
typedef _WorkerRunningD = int Function();
typedef _WorkerStopD = int Function();
typedef _GpuCountD = int Function();
typedef _GpuNameD = Pointer<ffi.Utf8> Function(int);
typedef _GpuMemoryD = int Function(int);
typedef _GpuSpeedD = double Function(int);
typedef _GpuCheckSpeedD = double Function(int);
typedef _GpuErrorD = int Function(int);
typedef _GpuIsIgpuD = int Function(int);
typedef _GpuSelectionD = void Function(Pointer<Int32>, int);
typedef _LoadStartD = int Function(Pointer<ffi.Utf8>, Pointer<ffi.Utf8>, int,
    int, int, Pointer<NativeFunction<_ProgressNative>>);
typedef _LoadStartExD = int Function(
    Pointer<ffi.Utf8>,
    int,
    int,
    int,
    int,
    int,
    int,
    int,
    int,
    int,
    int,
    int,
    Pointer<NativeFunction<_ProgressNative>>);
typedef _KvTypeFromNameD = int Function(Pointer<ffi.Utf8>);
typedef _SetPrefixReuseD = void Function(int);
typedef _LoadStateD = int Function();
typedef _LoadProgressD = double Function();
typedef _LoadErrorD = Pointer<ffi.Utf8> Function();
typedef _IsLoadedD = int Function();
typedef _StopD = void Function();
typedef _GenStartD = int Function(
    Pointer<Pointer<ffi.Utf8>>,
    Pointer<Pointer<ffi.Utf8>>,
    int,
    double,
    double,
    int,
    double,
    double,
    int,
    int);
typedef _GenStateD = int Function();
typedef _GenTakeD = int Function(Pointer<ffi.Utf8>, int);
typedef _GenErrorD = Pointer<ffi.Utf8> Function();
typedef _TokensUsedD = int Function();
typedef _ContextSizeD = int Function();
typedef _TemplateSourceD = Pointer<ffi.Utf8> Function();
typedef _FreeD = void Function();

// ── Bridge wrapper ──────────────────────────────────────────────────────────

class PlmBridge {
  static final DynamicLibrary _dylib = _openBridge();

  static _VersionD version =
      _dylib.lookupFunction<_VersionC, _VersionD>('plm_version');
  static _LastErrorD lastError =
      _dylib.lookupFunction<_LastErrorC, _LastErrorD>('plm_last_error');
  static _SetQuietD setQuiet =
      _dylib.lookupFunction<_SetQuietC, _SetQuietD>('plm_set_quiet');
  static _SetClusterD setCluster =
      _dylib.lookupFunction<_SetClusterC, _SetClusterD>('plm_set_cluster');
  static _WorkerStartD workerStart =
      _dylib.lookupFunction<_WorkerStartC, _WorkerStartD>('plm_worker_start');
  static _WorkerRunningD workerRunning = _dylib
      .lookupFunction<_WorkerRunningC, _WorkerRunningD>('plm_worker_running');
  static _WorkerStopD workerStop =
      _dylib.lookupFunction<_WorkerStopC, _WorkerStopD>('plm_worker_stop');
  static _GpuCountD gpuCount =
      _dylib.lookupFunction<_GpuCountC, _GpuCountD>('plm_gpu_count');
  static _GpuNameD gpuName =
      _dylib.lookupFunction<_GpuNameC, _GpuNameD>('plm_gpu_name');
  static _GpuMemoryD gpuFreeMemory =
      _dylib.lookupFunction<_GpuMemoryC, _GpuMemoryD>('plm_gpu_free_memory');
  static _GpuMemoryD gpuTotalMemory =
      _dylib.lookupFunction<_GpuMemoryC, _GpuMemoryD>('plm_gpu_total_memory');
  static _GpuSpeedD gpuMemorySpeed =
      _dylib.lookupFunction<_GpuSpeedC, _GpuSpeedD>('plm_gpu_memory_speed');
  static _GpuCheckSpeedD gpuCheckSpeed =
      _dylib.lookupFunction<_GpuCheckSpeedC, _GpuCheckSpeedD>(
          'plm_gpu_memory_check_speed');
  static _GpuErrorD gpuError =
      _dylib.lookupFunction<_GpuErrorC, _GpuErrorD>('plm_gpu_memory_error');
  static _GpuIsIgpuD gpuIsIgpu =
      _dylib.lookupFunction<_GpuIsIgpuC, _GpuIsIgpuD>('plm_gpu_is_igpu');
  static _GpuSelectionD setGpuSelection = _dylib
      .lookupFunction<_GpuSelectionC, _GpuSelectionD>('plm_set_gpu_selection');
  static _LoadStartD loadStart =
      _dylib.lookupFunction<_LoadStartC, _LoadStartD>('plm_load_start');

  /// Optional newer ABI: full context tuning. Missing on old bundled
  /// libraries, in which case the plain load call is used.
  static final _LoadStartExD? loadStartEx = _lookupLoadStartEx();
  static final _KvTypeFromNameD? kvTypeFromName = _lookupKvTypeFromName();
  static final _SetPrefixReuseD? setPrefixReuse =
      _lookupPrefixReuse();
  static final _StopD? resetConversationNative =
      _lookupResetConversation();

  static _SetPrefixReuseD? _lookupPrefixReuse() {
    try {
      return _dylib.lookupFunction<_SetPrefixReuseC, _SetPrefixReuseD>(
          'plm_set_prefix_reuse');
    } catch (_) {
      return null;
    }
  }

  static _StopD? _lookupResetConversation() {
    try {
      return _dylib.lookupFunction<_StopC, _StopD>(
          'plm_reset_conversation');
    } catch (_) {
      return null;
    }
  }

  static _LoadStartExD? _lookupLoadStartEx() {
    try {
      return _dylib.lookupFunction<_LoadStartExC, _LoadStartExD>(
          'plm_load_start_ex');
    } catch (_) {
      return null;
    }
  }

  static _KvTypeFromNameD? _lookupKvTypeFromName() {
    try {
      return _dylib.lookupFunction<_KvTypeFromNameC, _KvTypeFromNameD>(
          'plm_kv_type_from_name');
    } catch (_) {
      return null;
    }
  }

  /// Resolves a KV cache type name ("f16", "q8_0", …) for the bridge.
  /// Returns 0 (= bridge default) when the library is too old to know it.
  static int kvType(String name) {
    final lookup = kvTypeFromName;
    if (lookup == null) return 0;
    final ptr = name.toNativeUtf8();
    try {
      return lookup(ptr);
    } finally {
      ffi.calloc.free(ptr);
    }
  }
  static _LoadStateD loadState =
      _dylib.lookupFunction<_LoadStateC, _LoadStateD>('plm_load_state');
  static _LoadProgressD loadProgress = _dylib
      .lookupFunction<_LoadProgressC, _LoadProgressD>('plm_load_progress');
  static _LoadErrorD loadError =
      _dylib.lookupFunction<_LoadErrorC, _LoadErrorD>('plm_load_error');
  static _IsLoadedD isLoaded =
      _dylib.lookupFunction<_IsLoadedC, _IsLoadedD>('plm_is_loaded');
  static _StopD stop = _dylib.lookupFunction<_StopC, _StopD>('plm_stop');
  static _GenStartD generateChatStart =
      _dylib.lookupFunction<_GenStartC, _GenStartD>('plm_generate_chat_start');
  static _GenStateD generateState =
      _dylib.lookupFunction<_GenStateC, _GenStateD>('plm_generate_state');
  static _GenTakeD generateTake =
      _dylib.lookupFunction<_GenTakeC, _GenTakeD>('plm_generate_take');
  static _GenErrorD generateError =
      _dylib.lookupFunction<_GenErrorC, _GenErrorD>('plm_generate_error');
  static _TokensUsedD tokensUsed =
      _dylib.lookupFunction<_TokensUsedC, _TokensUsedD>('plm_tokens_used');
  static _ContextSizeD contextSize =
      _dylib.lookupFunction<_ContextSizeC, _ContextSizeD>('plm_context_size');
  static _TemplateSourceD templateSource =
      _dylib.lookupFunction<_TemplateSourceC, _TemplateSourceD>(
          'plm_chat_template_source');
  static _FreeD free = _dylib.lookupFunction<_FreeC, _FreeD>('plm_free');

  static String _read(Pointer<ffi.Utf8> ptr) {
    if (ptr == nullptr) return '';
    return ptr.toDartString();
  }

  static String lastErrorString() => _read(lastError());
  static String loadErrorString() => _read(loadError());
  static String generateErrorString() => _read(generateError());
}

// ── Engine ──────────────────────────────────────────────────────────────────

/// Result from model loading (mirrors LoadResult in inference_android.dart).
class LinuxLoadResult {
  final bool success;
  final String message;
  LinuxLoadResult({required this.success, required this.message});
}

/// Linux GGUF engine backed by libplm_bridge.so.
class LinuxLlamaEngine {
  final _progressController = StreamController<double>.broadcast();
  Timer? _loadTimer;
  Timer? _genTimer;

  double _lastEmittedProgress = 0.0;

  /// llama.cpp load progress, 0..1.
  Stream<double> get loadProgress => _progressController.stream;

  bool get isModelLoaded => PlmBridge.isLoaded() == 1;

  String get chatTemplateSource {
    try {
      return PlmBridge._read(PlmBridge.templateSource());
    } catch (_) {
      return '';
    }
  }

  static bool get bridgeAvailable {
    try {
      PlmBridge.version();
      return true;
    } catch (_) {
      return false;
    }
  }

  static void setCluster(
      List<String> endpoints, List<double> weights, double localWeight) {
    final endpointPtrs = ffi.calloc<Pointer<ffi.Utf8>>(endpoints.length);
    final native = <Pointer<ffi.Utf8>>[];
    final weightPtr = ffi.calloc<Float>(weights.length);
    try {
      for (var i = 0; i < endpoints.length; i++) {
        final ptr = endpoints[i].toNativeUtf8();
        native.add(ptr);
        endpointPtrs[i] = ptr;
        weightPtr[i] = weights[i].toDouble();
      }
      PlmBridge.setCluster(
          endpointPtrs, weightPtr, endpoints.length, localWeight);
    } finally {
      for (final ptr in native) {
        ffi.calloc.free(ptr);
      }
      ffi.calloc.free(endpointPtrs);
      ffi.calloc.free(weightPtr);
    }
  }

  static Future<void> startWorker({int port = 50052, int? threads}) async {
    final endpoint = '0.0.0.0:$port'.toNativeUtf8();
    try {
      final rc = PlmBridge.workerStart(endpoint, threads ?? 0);
      if (rc != 0) throw StateError('Linux RPC worker could not start');
    } finally {
      ffi.calloc.free(endpoint);
    }
  }

  static bool get workerRunning => PlmBridge.workerRunning() == 1;

  /// The real CPU model name ("AMD Ryzen 9 9900X …"), not the hostname.
  static String get cpuName {
    if (Platform.isLinux) {
      try {
        final cpuinfo = File('/proc/cpuinfo').readAsStringSync();
        for (final line in cpuinfo.split('\n')) {
          if (line.startsWith('model name')) {
            final colon = line.indexOf(':');
            if (colon > 0) {
              final name = line.substring(colon + 1).trim();
              if (name.isNotEmpty) return name;
            }
          }
        }
      } catch (_) {}
    }
    return Platform.localHostname.isEmpty ? 'PC CPU' : Platform.localHostname;
  }

  static List<String> get gpuNames => [
        for (var i = 0; i < PlmBridge.gpuCount(); i++)
          PlmBridge._read(PlmBridge.gpuName(i)),
      ];

  static int gpuFreeMemoryBytes(int index) => PlmBridge.gpuFreeMemory(index);

  static int gpuTotalMemory(int index) => PlmBridge.gpuTotalMemory(index);

  static int get gpuTotalMemoryBytes {
    var total = 0;
    for (var i = 0; i < PlmBridge.gpuCount(); i++) {
      total += PlmBridge.gpuTotalMemory(i);
    }
    return total;
  }

  static List<double> get gpuMemorySpeeds => [
        for (var i = 0; i < PlmBridge.gpuCount(); i++)
          PlmBridge.gpuMemorySpeed(i),
      ];

  /// Readback ("check") bandwidth per device in GB/s — the device -> host
  /// half of the memory stress test, mirroring memtest_vulkan's checked speed.
  static List<double> get gpuCheckMemorySpeeds => [
        for (var i = 0; i < PlmBridge.gpuCount(); i++)
          PlmBridge.gpuCheckSpeed(i),
      ];

  /// True when the memory stress test failed for this device (allocation
  /// failure or readback verification mismatch).
  static List<bool> get gpuMemoryErrors => [
        for (var i = 0; i < PlmBridge.gpuCount(); i++)
          PlmBridge.gpuError(i) == 1,
      ];

  /// true per device when it is an integrated GPU: its "VRAM" is really
  /// system RAM, so the CPU's share of RAM is the rest.
  static List<bool> get gpuIntegrated => [
        for (var i = 0; i < PlmBridge.gpuCount(); i++)
          PlmBridge.gpuIsIgpu(i) == 1,
      ];

  static void setGpuSelection(List<int> indices) {
    final ptr = ffi.calloc<Int32>(indices.length);
    try {
      for (var i = 0; i < indices.length; i++) {
        ptr[i] = indices[i];
      }
      PlmBridge.setGpuSelection(ptr, indices.length);
    } finally {
      ffi.calloc.free(ptr);
    }
  }

  static Future<void> stopWorker() async {
    PlmBridge.workerStop();
  }

  /// Loads a GGUF model. Returns an error message on failure, null on
  /// success — same contract as the Android LlamaController.loadModel.
  ///
  /// The tuning arguments mirror llama_context_params; 0 / -1 means "keep
  /// the bridge default". They are ignored by old bridge libraries.
  Future<String?> loadModel({
    required String modelPath,
    String? mmprojPath,
    required int threads,
    required int contextSize,
    int gpuLayers = 0,
    int threadsBatch = 0,
    int nBatch = 0,
    int nUbatch = 0,
    int flashAttn = -1,
    String kvTypeK = 'f16',
    String kvTypeV = 'f16',
    int useMmap = -1,
    int useMlock = 0,
    int prefixReuse = -1,
  }) async {
    PlmBridge.setQuiet(1);
    if (prefixReuse >= 0) {
      PlmBridge.setPrefixReuse?.call(prefixReuse);
    }

    final pathPtr = modelPath.toNativeUtf8();
    final hasMmproj = (mmprojPath ?? '').isNotEmpty;
    final mmprojPtr = hasMmproj
        ? mmprojPath!.toNativeUtf8()
        : Pointer<ffi.Utf8>.fromAddress(0);
    int rc;
    final ex = PlmBridge.loadStartEx;
    if (ex != null) {
      rc = ex(
        pathPtr,
        contextSize,
        threads,
        threadsBatch,
        gpuLayers,
        nBatch,
        nUbatch,
        flashAttn,
        PlmBridge.kvType(kvTypeK),
        PlmBridge.kvType(kvTypeV),
        useMmap,
        useMlock,
        nullptr,
      );
    } else {
      rc = PlmBridge.loadStart(
          pathPtr, mmprojPtr, contextSize, threads, gpuLayers, nullptr);
    }
    ffi.calloc.free(pathPtr);
    if (hasMmproj) ffi.calloc.free(mmprojPtr);
    if (rc != 0) return PlmBridge.lastErrorString();

    final completer = Completer<String?>();
    _lastEmittedProgress = 0.0;
    _loadTimer?.cancel();
    _loadTimer = Timer.periodic(const Duration(milliseconds: 120), (timer) {
      if (completer.isCompleted) {
        timer.cancel();
        return;
      }
      final state = PlmBridge.loadState();
      final progress = PlmBridge.loadProgress();
      if (progress > _lastEmittedProgress) {
        _lastEmittedProgress = progress;
        _progressController.add(progress.clamp(0.0, 1.0));
      }
      if (state == 2) {
        timer.cancel();
        completer.complete(null);
      } else if (state == 3) {
        timer.cancel();
        completer.complete(PlmBridge.loadErrorString());
      }
    });

    return completer.future;
  }

  /// Streams a chat generation. History is sent as full message list; the
  /// bridge applies the model's own chat template.
  Stream<String> generateChat({
    required List<ChatMessage> messages,
    String? template,
    required int maxTokens,
    required double temperature,
    required double topP,
    required int topK,
    required double minP,
    required double repeatPenalty,
    required int repeatLastN,
  }) {
    final controller = StreamController<String>.broadcast();

    final n = messages.length;
    final rolesPtr = ffi.calloc<Pointer<ffi.Utf8>>(n);
    final contentsPtr = ffi.calloc<Pointer<ffi.Utf8>>(n);
    final roleNative = <Pointer<ffi.Utf8>>[];
    final contentNative = <Pointer<ffi.Utf8>>[];
    for (var i = 0; i < n; i++) {
      final role = messages[i].role;
      final content = messages[i].content;
      final r = role.toNativeUtf8();
      final c = content.toNativeUtf8();
      roleNative.add(r);
      contentNative.add(c);
      rolesPtr[i] = r;
      contentsPtr[i] = c;
    }

    final rc = PlmBridge.generateChatStart(
      rolesPtr,
      contentsPtr,
      n,
      temperature,
      topP,
      topK,
      minP,
      repeatPenalty,
      repeatLastN,
      maxTokens,
    );

    for (final p in roleNative) {
      ffi.calloc.free(p);
    }
    for (final p in contentNative) {
      ffi.calloc.free(p);
    }
    ffi.calloc.free(rolesPtr);
    ffi.calloc.free(contentsPtr);

    if (rc != 0) {
      final error = PlmBridge.lastErrorString();
      scheduleMicrotask(() async {
        controller.addError(error);
        await controller.close();
      });
      return controller.stream;
    }

    _genTimer?.cancel();
    final buf = ffi.calloc<Uint8>(8192);
    final completer = Completer<void>();
    _genTimer = Timer.periodic(const Duration(milliseconds: 30), (timer) {
      if (completer.isCompleted) {
        timer.cancel();
        return;
      }
      // Drain everything currently queued.
      for (;;) {
        final len = PlmBridge.generateTake(buf.cast<ffi.Utf8>(), 8192);
        if (len > 0) {
          final piece = utf8.decode(buf.asTypedList(len), allowMalformed: true);
          controller.add(piece);
          continue;
        }
        if (len == 0) return; // queue empty, still running — wait for next tick
        // len < 0: finished and fully drained.
        timer.cancel();
        completer.complete();
        break;
      }
    });

    unawaited(completer.future.then((_) async {
      final failed = PlmBridge.generateState() == 3;
      final error = failed ? PlmBridge.generateErrorString() : '';
      ffi.calloc.free(buf);
      if (failed && error.isNotEmpty) {
        controller.addError(error);
      }
      await controller.close();
      _genTimer = null;
    }));

    return controller.stream;
  }

  Future<void> stop() async {
    PlmBridge.stop();
  }

  Future<void> resetConversation() async {
    // Free the cached KV prefix so a new chat session starts clean.
    PlmBridge.resetConversationNative?.call();
  }

  Future<ContextInfo?> getContextInfo() async {
    try {
      if (PlmBridge.isLoaded() != 1) return null;
      return ContextInfo(
        tokensUsed: PlmBridge.tokensUsed(),
        contextSize: PlmBridge.contextSize(),
        usagePercentage:
            PlmBridge.tokensUsed() * 100.0 / PlmBridge.contextSize(),
      );
    } catch (_) {
      return null;
    }
  }

  /// GPU probe — the CPU build has no GPU backend, so report none and let
  /// the app fall back to CPU inference.
  Future<GpuInfo> detectGpu() async {
    final names = gpuNames;
    final totalMemory = gpuTotalMemoryBytes;
    return GpuInfo(
      vulkanSupported: names.isNotEmpty,
      gpuName: names.join(' + '),
      vulkanApiVersion: names.isEmpty ? -1 : 1,
      deviceLocalMemoryBytes: totalMemory,
      freeRamBytes: _freeRamBytes(),
      recommendedGpuLayers: names.isEmpty ? 0 : 999999,
    );
  }

  static int get totalGpuMemoryBytes => gpuTotalMemoryBytes;

  /// Reported memory of every integrated GPU. An iGPU has no VRAM of its
  /// own — its "total" is a pool it can borrow from system RAM, so the CPU's
  /// share is what remains after subtracting it.
  static int get integratedGpuTotalMemoryBytes {
    try {
      final integrated = gpuIntegrated;
      var total = 0;
      for (var i = 0; i < PlmBridge.gpuCount(); i++) {
        if (i < integrated.length && integrated[i]) {
          total += PlmBridge.gpuTotalMemory(i);
        }
      }
      return total;
    } catch (_) {
      return 0;
    }
  }

  /// Free physical RAM on Linux and Windows.
  static int get freeRamBytes => _freeRamBytes();

  /// Total physical RAM on Linux and Windows, 0 when it can't be read.
  static int get totalRamBytes =>
      Platform.isWindows ? _windowsTotalRamBytes() : _totalRamBytes();

  static int _totalRamBytes() {
    try {
      final meminfo = File('/proc/meminfo').readAsStringSync();
      for (final line in meminfo.split('\n')) {
        if (line.startsWith('MemTotal:')) {
          final kb = int.parse(line.replaceAll(RegExp('[^0-9]'), ''));
          return kb * 1024;
        }
      }
    } catch (_) {}
    return 0;
  }

  static int _freeRamBytes() {
    try {
      if (Platform.isWindows) return _windowsAvailableRamBytes();
      final meminfo = File('/proc/meminfo').readAsStringSync();
      for (final line in meminfo.split('\n')) {
        if (line.startsWith('MemAvailable:')) {
          final kb = int.parse(line.replaceAll(RegExp('[^0-9]'), ''));
          return kb * 1024;
        }
      }
    } catch (_) {}
    return 0;
  }

  /// Windows: GlobalMemoryStatusEx over the kernel32 FFI.
  static int _windowsAvailableRamBytes() {
    final kernel32 = DynamicLibrary.open('kernel32.dll');

    final memoryStatus = ffi.calloc<Uint8>(64);
    final view = memoryStatus.cast<_MemoryStatusEx>();
    view.ref.dwLength = 64;

    final globalMemoryStatusEx = kernel32.lookupFunction<
        Int32 Function(Pointer<_MemoryStatusEx>),
        int Function(Pointer<_MemoryStatusEx>)>('GlobalMemoryStatusEx');
    if (globalMemoryStatusEx(view) == 0) {
      ffi.calloc.free(memoryStatus);
      return 0;
    }
    final avail = view.ref.ullAvailPhys;
    ffi.calloc.free(memoryStatus);
    return avail;
  }

  /// Windows: total physical RAM, 0 when it can't be read.
  static int _windowsTotalRamBytes() {
    final kernel32 = DynamicLibrary.open('kernel32.dll');

    final memoryStatus = ffi.calloc<Uint8>(64);
    final view = memoryStatus.cast<_MemoryStatusEx>();
    view.ref.dwLength = 64;

    final globalMemoryStatusEx = kernel32.lookupFunction<
        Int32 Function(Pointer<_MemoryStatusEx>),
        int Function(Pointer<_MemoryStatusEx>)>('GlobalMemoryStatusEx');
    if (globalMemoryStatusEx(view) == 0) {
      ffi.calloc.free(memoryStatus);
      return 0;
    }
    final total = view.ref.ullTotalPhys;
    ffi.calloc.free(memoryStatus);
    return total;
  }

  Future<void> dispose() async {
    _loadTimer?.cancel();
    _genTimer?.cancel();
    _loadTimer = null;
    _genTimer = null;
    unawaited(_progressController.close());
    try {
      PlmBridge.free();
    } catch (_) {}
  }
}

/// MEMORYSTATUS layout (GlobalMemoryStatusEx, kernel32).
base class _MemoryStatusEx extends Struct {
  @Uint32()
  external int dwLength;
  @Uint32()
  external int dwMemoryLoad;
  @Uint64()
  external int ullTotalPhys;
  @Uint64()
  external int ullAvailPhys;
  @Uint64()
  external int ullTotalPageFile;
  @Uint64()
  external int ullAvailPageFile;
  @Uint64()
  external int ullTotalVirtual;
  @Uint64()
  external int ullAvailVirtual;
  @Uint64()
  external int ullAvailExtendedVirtual;
}
