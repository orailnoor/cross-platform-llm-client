import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';

/// Availability of the on-device system AI:
/// Gemini Nano (Android/AICore) or Apple Intelligence (iPadOS/iOS/macOS).
class SystemAiAvailability {
  final bool available;
  final bool downloadable;
  final String engineName;
  final String status;
  final String? modelName;
  final String? reason;

  const SystemAiAvailability({
    required this.available,
    this.downloadable = false,
    required this.engineName,
    this.status = 'unavailable',
    this.modelName,
    this.reason,
  });

  factory SystemAiAvailability.fromMap(
    Map<dynamic, dynamic> map, {
    required String fallbackEngineName,
  }) {
    return SystemAiAvailability(
      available: map['available'] == true,
      downloadable: map['downloadable'] == true,
      engineName: (map['engineName'] as String?) ?? fallbackEngineName,
      status: (map['status'] as String?) ?? 'unavailable',
      modelName: map['modelName'] as String?,
      reason: map['reason'] as String?,
    );
  }

  /// Human readable one-liner for settings and the chat header.
  String get label {
    if (available) {
      return modelName == null || modelName!.isEmpty
          ? '$engineName ready'
          : '$engineName · $modelName';
    }
    if (downloadable) return '$engineName · download needed';
    return reason == null || reason!.isEmpty
        ? '$engineName unavailable'
        : '$engineName unavailable · $reason';
  }
}

/// Talks to the platform's built-in foundation model.
///
/// - Android: ML Kit GenAI Prompt API backed by AICore/Gemini Nano.
/// - iPadOS/iOS: Apple Foundation Models framework (Apple Intelligence).
///
/// Both native sides expose the same MethodChannel contract:
///   availability() -> {available, downloadable, engineName, status, reason}
///   download()     -> starts the system model download (Android)
///   generate(...)  -> streams `onToken` callbacks, returns the full text
///   cancel()       -> stops the running generation
class SystemAiService extends GetxService {
  static const MethodChannel _channel =
      MethodChannel('com.orailnoor.privatelm/system_ai');

  final availability = Rxn<SystemAiAvailability>();
  final isGenerating = false.obs;
  final downloadProgress = 0.0.obs;
  final downloadBytes = 0.obs;

  void Function(String token)? _activeOnToken;

  @override
  void onInit() {
    super.onInit();
    _channel.setMethodCallHandler(_handleNativeCall);
    // Fire and forget: UI shows "checking" until the platform answers.
    refreshAvailability();
  }

  Future<void> _handleNativeCall(MethodCall call) async {
    switch (call.method) {
      case 'onToken':
        final token = call.arguments;
        if (token is String && token.isNotEmpty) {
          _activeOnToken?.call(token);
        }
        break;
      case 'onDownloadProgress':
        final args = call.arguments;
        if (args is Map) {
          final downloaded = (args['downloaded'] as num?)?.toDouble() ?? 0;
          final total = (args['total'] as num?)?.toDouble() ?? 0;
          downloadBytes.value = downloaded.toInt();
          downloadProgress.value =
              total > 0 ? (downloaded / total).clamp(0.0, 1.0).toDouble() : 0;
        }
        break;
    }
  }

  /// True on the platforms that can actually host one of the system models.
  bool get isSupportedPlatform =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  /// Name of the system engine this platform uses, independent of whether
  /// the device has it enabled.
  String get platformEngineName {
    if (kIsWeb) return 'System AI';
    switch (defaultTargetPlatform) {
      case TargetPlatform.android:
        return 'Gemini Nano';
      case TargetPlatform.iOS:
        return 'Apple Intelligence';
      default:
        return 'System AI';
    }
  }

  Future<SystemAiAvailability> refreshAvailability() async {
    if (!isSupportedPlatform) {
      final result = SystemAiAvailability(
        available: false,
        engineName: platformEngineName,
        reason: 'Only Android and iPadOS/iOS are supported',
      );
      availability.value = result;
      return result;
    }
    try {
      final raw = await _channel.invokeMapMethod<dynamic, dynamic>(
        'availability',
      );
      final result = SystemAiAvailability.fromMap(
        raw ?? const <dynamic, dynamic>{},
        fallbackEngineName: platformEngineName,
      );
      availability.value = result;
      return result;
    } on MissingPluginException {
      final result = SystemAiAvailability(
        available: false,
        engineName: platformEngineName,
        reason: 'Native system AI bridge is not installed in this build',
      );
      availability.value = result;
      return result;
    } on PlatformException catch (e) {
      final result = SystemAiAvailability(
        available: false,
        engineName: platformEngineName,
        reason: e.message ?? e.code,
      );
      availability.value = result;
      return result;
    }
  }

  /// Downloads the system model when the platform reports it as downloadable
  /// (Gemini Nano on Android). Returns the refreshed availability.
  Future<SystemAiAvailability> prepare() async {
    var current = await refreshAvailability();
    if (!current.available && current.downloadable) {
      downloadProgress.value = 0;
      downloadBytes.value = 0;
      try {
        await _channel.invokeMethod('download');
      } catch (_) {
        // Availability below carries the real reason.
      }
      current = await refreshAvailability();
    }
    return current;
  }

  /// Generates a reply with the on-device system model.
  ///
  /// Returns the full text, or a string starting with `ERROR:` on failure
  /// (same convention as [InferenceService] and [CloudService]).
  Future<String> generate({
    required String prompt,
    String? systemPrompt,
    List<Map<String, String>>? conversationHistory,
    int? maxTokens,
    double? temperature,
    void Function(String token)? onToken,
  }) async {
    if (!isSupportedPlatform) {
      return 'ERROR: System AI is only available on Android and iPadOS/iOS.';
    }
    if (isGenerating.value) {
      return 'ERROR: A system AI request is already running.';
    }
    final current = availability.value ?? await refreshAvailability();
    if (!current.available) {
      return 'ERROR: ${current.label}.';
    }

    isGenerating.value = true;
    _activeOnToken = onToken;
    try {
      final result = await _channel.invokeMethod<String>('generate', {
        'prompt': prompt,
        'systemPrompt': systemPrompt,
        'history': _trimHistory(conversationHistory ?? const []),
        'maxTokens': maxTokens,
        'temperature': temperature,
      });
      return result ?? '';
    } on PlatformException catch (e) {
      if (e.code == 'CANCELLED') return '';
      return 'ERROR: ${e.message ?? e.code}';
    } on MissingPluginException {
      return 'ERROR: Native system AI bridge is not installed in this build.';
    } finally {
      isGenerating.value = false;
      _activeOnToken = null;
    }
  }

  Future<void> cancel() async {
    try {
      await _channel.invokeMethod('cancel');
    } catch (_) {
      // Nothing to cancel on unsupported platforms.
    }
  }

  /// Both system models have small context windows (roughly 4k tokens), so
  /// older turns are dropped instead of failing the whole request.
  List<Map<String, String>> _trimHistory(
    List<Map<String, String>> history, {
    int maxChars = 6000,
  }) {
    final kept = <Map<String, String>>[];
    var total = 0;
    for (final message in history.reversed) {
      final length = (message['content'] ?? '').length;
      if (total + length > maxChars && kept.isNotEmpty) break;
      kept.insert(0, message);
      total += length;
    }
    return kept;
  }
}
