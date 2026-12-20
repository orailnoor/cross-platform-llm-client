import 'dart:convert';
import 'dart:ffi';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:get/get.dart';

// Exact C-ABI layout of QuantaEmbeddedConfig (quanta_core/quanta_c_api.hpp).
final class _QuantaEmbeddedConfigC extends Struct {
  external Pointer<Uint8> modelPath;
  external Pointer<Uint8> draftPath;
  external Pointer<Uint8> codecSpec;
  external Pointer<Uint8> alias;
  external Pointer<Uint8> apiKey;

  @Int32()
  external int port;

  @Int32()
  external int threads;

  @Int32()
  external int maxCtx;

  @Int32()
  external int pleCacheMib;

  @Int32()
  external int embdCacheMib;

  @Int32()
  external int specK;

  @Int32()
  external int kvK8v4;

  @Int32()
  external int specTree;

  @Float()
  external double hotHeadTau;

  external Pointer<Uint8> plePath;
  external Pointer<Uint8> hotHeadPath;

  @Int32()
  external int df2Vocab;

  @Int32()
  external int moeSpecBudget;

  @Float()
  external double draftConf;

  @Int32()
  external int kvSparseK;
}

typedef _MallocNative = Pointer<Void> Function(IntPtr size);
typedef _MallocDart = Pointer<Void> Function(int size);
typedef _FreeNative = Void Function(Pointer<Void> ptr);
typedef _FreeDart = void Function(Pointer<Void> ptr);

typedef _StartNative = Int32 Function(Pointer<_QuantaEmbeddedConfigC> cfg);
typedef _StartDart = int Function(Pointer<_QuantaEmbeddedConfigC> cfg);
typedef _StopNative = Void Function();
typedef _StopDart = void Function();
typedef _Int0Native = Int32 Function();
typedef _Int0Dart = int Function();
typedef _Str0Native = Pointer<Uint8> Function();
typedef _Str0Dart = Pointer<Uint8> Function();

class _NativeBindings {
  _NativeBindings(this.lib, DynamicLibrary libc)
      : malloc = libc.lookupFunction<_MallocNative, _MallocDart>('malloc'),
        free = libc.lookupFunction<_FreeNative, _FreeDart>('free'),
        start = lib.lookupFunction<_StartNative, _StartDart>(
            'quanta_start_server_embedded'),
        stop = lib.lookupFunction<_StopNative, _StopDart>(
            'quanta_stop_server_embedded'),
        isRunning = lib
            .lookupFunction<_Int0Native, _Int0Dart>('quanta_server_is_running'),
        port = lib.lookupFunction<_Int0Native, _Int0Dart>('quanta_server_port'),
        lastError =
            lib.lookupFunction<_Str0Native, _Str0Dart>('quanta_last_error'),
        version =
            lib.lookupFunction<_Str0Native, _Str0Dart>('quanta_engine_version');

  final DynamicLibrary lib;
  final _MallocDart malloc;
  final _FreeDart free;
  final _StartDart start;
  final _StopDart stop;
  final _Int0Dart isRunning;
  final _Int0Dart port;
  final _Str0Dart lastError;
  final _Str0Dart version;

  Pointer<Uint8> allocUtf8(String value, List<Pointer<Void>> pool) {
    final bytes = utf8.encode(value);
    final mem = malloc(bytes.length + 1);
    if (mem == nullptr) {
      throw StateError('malloc failed allocating ${bytes.length + 1} bytes');
    }
    pool.add(mem);
    final out = mem.cast<Uint8>().asTypedList(bytes.length + 1);
    out.setAll(0, bytes);
    out[bytes.length] = 0;
    return mem.cast<Uint8>();
  }

  String readCString(Pointer<Uint8> ptr) {
    if (ptr == nullptr) return '';
    var len = 0;
    while (ptr[len] != 0) {
      len++;
    }
    return utf8.decode(ptr.asTypedList(len), allowMalformed: true);
  }
}

_NativeBindings? _cached;
bool _probed = false;

_NativeBindings? _bindings() {
  if (_probed) return _cached;
  _probed = true;
  if (kIsWeb) return null;
  try {
    // The engine is force-linked into the Runner binary, so its C-ABI
    // symbols (and libc) are resolvable through the process.
    final process = DynamicLibrary.process();
    _cached = _NativeBindings(process, process);
    return _cached;
  } catch (_) {
    return null;
  }
}

/// Runs the Tarkh engine in-process on iPad/iPhone (and macOS when linked).
///
/// The native library starts Tarkh's OpenAI-compatible HTTP server on a
/// loopback port; [TarkhEngine] then talks to it like to any other Tarkh host.
class TarkhAppleEngineService extends GetxService {
  final running = false.obs;
  final port = Rxn<int>();
  final lastError = ''.obs;

  static bool get supported => _bindings() != null;

  static String get engineVersion {
    final bindings = _bindings();
    return bindings == null ? '' : bindings.readCString(bindings.version());
  }

  /// Starts the embedded server and returns its loopback port.
  Future<int?> start({
    required String modelPath,
    String? plePath,
    String? draftPath,
    int threads = 4,
    int maxCtx = 4096,
  }) async {
    final bindings = _bindings();
    if (bindings == null) {
      lastError.value = 'Tarkh ist in diesem Build nicht enthalten.';
      return null;
    }
    final pool = <Pointer<Void>>[];
    try {
      final cfgMem = bindings.malloc(sizeOf<_QuantaEmbeddedConfigC>());
      if (cfgMem == nullptr) {
        throw StateError('malloc failed for QuantaEmbeddedConfig');
      }
      pool.add(cfgMem);
      final cfg = cfgMem.cast<_QuantaEmbeddedConfigC>().ref;
      cfg.modelPath = bindings.allocUtf8(modelPath, pool);
      cfg.draftPath = draftPath == null || draftPath.isEmpty
          ? nullptr
          : bindings.allocUtf8(draftPath, pool);
      cfg.codecSpec = bindings.allocUtf8('full', pool);
      cfg.alias = bindings.allocUtf8('privatelm-tarkh', pool);
      cfg.apiKey = nullptr;
      // 0 lets the native server pick a free loopback port.
      cfg.port = 0;
      cfg.threads = threads;
      cfg.maxCtx = maxCtx;
      cfg.pleCacheMib = 16;
      cfg.embdCacheMib = 4;
      cfg.specK = 5;
      cfg.kvK8v4 = 1;
      cfg.specTree = 1;
      cfg.hotHeadTau = 2.5;
      cfg.plePath = plePath == null || plePath.isEmpty
          ? nullptr
          : bindings.allocUtf8(plePath, pool);
      cfg.hotHeadPath = nullptr;
      cfg.df2Vocab = 0;
      cfg.moeSpecBudget = 0;
      cfg.draftConf = 0.35;
      cfg.kvSparseK = 0;

      final bound = bindings.start(cfgMem.cast<_QuantaEmbeddedConfigC>());
      if (bound <= 0) {
        final error = bindings.readCString(bindings.lastError());
        throw StateError(
            error.isEmpty ? 'Embedded Tarkh server failed to start.' : error);
      }
      running.value = true;
      port.value = bound;
      lastError.value = '';
      return bound;
    } catch (e) {
      running.value = false;
      port.value = null;
      lastError.value = '$e';
      return null;
    } finally {
      for (final pointer in pool) {
        bindings.free(pointer);
      }
    }
  }

  Future<void> stop() async {
    final bindings = _bindings();
    if (bindings == null) return;
    try {
      bindings.stop();
    } catch (e) {
      lastError.value = '$e';
    }
    running.value = false;
    port.value = null;
  }

  Future<void> refresh() async {
    final bindings = _bindings();
    if (bindings == null) return;
    final active = bindings.isRunning() != 0;
    running.value = active;
    port.value = active ? bindings.port() : null;
  }
}
