import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';

/// Controls the Tarkh (quanta_core) engine bundled into the Android app.
///
/// The native side runs quanta_core as a loopback OpenAI-compatible server
/// in a foreground service. The [TarkhEngine] runtime then talks to it like
/// to any other Tarkh host, so the same code path works for a server on this
/// device and for a server on another device in the LAN.
class TarkhLocalEngineService extends GetxService {
  static const MethodChannel _channel =
      MethodChannel('com.orailnoor.privatelm/tarkh_engine');

  static bool get supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  final running = false.obs;
  final port = Rxn<int>();
  final lastOutput = ''.obs;
  final lastError = ''.obs;

  /// Starts quanta_core with [modelPath] and returns the actual port.
  Future<int?> start({
    required String modelPath,
    String? plePath,
    String? draftPath,
    int preferredPort = 8080,
    int threads = 4,
  }) async {
    if (!supported) return null;
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>('start', {
        'modelPath': modelPath,
        'plePath': plePath,
        'draftPath': draftPath,
        'port': preferredPort,
        'threads': threads,
      });
      final actualPort = (result?['port'] as num?)?.toInt();
      port.value = actualPort;
      running.value = actualPort != null;
      lastError.value = '';
      return actualPort;
    } on PlatformException catch (e) {
      lastError.value = e.message ?? e.code;
      running.value = false;
      port.value = null;
      return null;
    } on MissingPluginException {
      lastError.value = 'Tarkh-Engine ist in diesem Build nicht enthalten.';
      running.value = false;
      port.value = null;
      return null;
    }
  }

  Future<void> stop() async {
    if (!supported) return;
    try {
      await _channel.invokeMethod('stop');
    } on PlatformException catch (e) {
      lastError.value = e.message ?? e.code;
    } on MissingPluginException {
      // Kein natives Tarkh in diesem Build.
    }
    running.value = false;
    port.value = null;
  }

  Future<void> refresh() async {
    if (!supported) return;
    try {
      final status =
          await _channel.invokeMapMethod<String, dynamic>('status') ?? {};
      final active = status['running'] == true;
      running.value = active;
      port.value = active ? (status['port'] as num?)?.toInt() : null;
      lastOutput.value = '${status['output'] ?? ''}';
    } on PlatformException catch (e) {
      lastError.value = e.message ?? e.code;
    } on MissingPluginException {
      // Kein natives Tarkh in diesem Build.
    }
  }

  @override
  void onClose() {
    if (supported) {
      _channel.invokeMethod('stop').catchError((_) {});
    }
    super.onClose();
  }
}
