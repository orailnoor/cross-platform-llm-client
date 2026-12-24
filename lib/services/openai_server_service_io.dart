import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:get/get.dart';
import 'package:path_provider/path_provider.dart';
import 'package:flutter/services.dart' show rootBundle;

import '../controllers/settings_controller.dart';
import '../core/constants.dart';
import 'inference_service.dart';
import 'mesh/mesh_logic.dart';
import 'mesh_service.dart';
import 'system_ai_service.dart';
import 'stop_sequence_filter.dart';

class OpenAiServerService {
  HttpServer? _server;
  bool _starting = false;
  int _listenerEpoch = 0;
  Object? _busy;
  bool _networkBound = false;
  final _activeStreams = <_SseStream>{};
  String? _apiKey;
  void Function(String)? _onLog;
  String? _webClientHtml;

  bool get isRunning => _server != null;
  String? get localUrl {
    final port = _server?.port;
    if (port == null) return null;
    final host = _lastReachableAddress;
    return 'http://${host ?? '127.0.0.1'}:$port';
  }

  String? _lastReachableAddress;

  static const int maxBodyBytes = 18 * 1024 * 1024;
  static const int maxDecodedAttachmentBytes = 12 * 1024 * 1024;

  /// When [allowNetwork] is false the server only listens on loopback, so it
  /// is reachable from this device only. Network mode must be paired with an
  /// API key; the caller is responsible for supplying one.
  Future<void> start({
    int port = 8080,
    String? apiKey,
    bool allowNetwork = false,
    void Function(String)? onLog,
  }) async {
    if (_server != null || _starting) return;
    if (allowNetwork && (apiKey == null || apiKey.trim().isEmpty)) {
      throw ArgumentError('An API key is required for network access.');
    }
    final epoch = ++_listenerEpoch;
    _starting = true;
    _networkBound = allowNetwork;
    _apiKey = _normalizeKey(apiKey);
    _onLog = onLog;
    try {
      _lastReachableAddress = allowNetwork ? await _reachableIpv4Address() : null;
      final server = await HttpServer.bind(
        allowNetwork ? InternetAddress.anyIPv4 : InternetAddress.loopbackIPv4,
        port,
      );
      if (epoch != _listenerEpoch) {
        await server.close(force: true);
        return;
      }
      _server = server;
      _onLog?.call('Server listening on ${localUrl ?? 'http://localhost:$port'}');
      unawaited(_serve(server));
    } catch (_) {
      _networkBound = false;
      rethrow;
    } finally {
      _starting = false;
    }
  }

  /// Applies a new API key to the running server without a restart.
  void updateApiKey(String? apiKey) {
    final key = _normalizeKey(apiKey);
    // Disabling LAN mode changes settings before the listener is rebound.
    // Keep the old credential until the old LAN listener has actually closed.
    if (_networkBound && key == null) return;
    _apiKey = key;
  }

  String? _normalizeKey(String? value) {
    final key = value?.trim();
    return key == null || key.isEmpty ? null : key;
  }

  Future<void> stop() async {
    ++_listenerEpoch;
    final server = _server;
    _server = null;
    for (final stream in _activeStreams.toList()) {
      stream.abort();
    }
    await server?.close(force: true);
    _networkBound = false;
    // The generation lease is released by its own finally block. Clearing it
    // here can let a newly-started listener overlap an older generation.
    _onLog?.call('Server stopped');
  }

  Future<void> _serve(HttpServer server) async {
    await for (final request in server) {
      unawaited(_handle(request));
    }
  }

  Future<void> _handle(HttpRequest request) async {
    try {
      _addCorsHeaders(request.response);
      if (request.method == 'OPTIONS') {
        request.response.statusCode = HttpStatus.noContent;
        await request.response.close();
        return;
      }

      final path = request.uri.path;
      if (request.method == 'GET' && path == '/health') {
        await _json(request, {'status': 'ok'});
        return;
      }

      // The bundled chat web client: a browser that opens the server root
      // gets a chat UI instead of a 404. It talks to the same /v1 API.
      if (request.method == 'GET' &&
          (path == '/' || path == '/index.html' || path == '/web')) {
        await _handleWebClient(request);
        return;
      }

      if (path.startsWith('/v1/') && !_isAuthorized(request)) {
        await _json(request, {'error': 'Unauthorized'},
            status: HttpStatus.unauthorized);
        return;
      }

      // Requiring a JSON content type forces browsers to send a CORS
      // preflight, so web pages can't fire "simple" cross-origin requests.
      if (request.method == 'POST' &&
          request.headers.contentType?.mimeType != ContentType.json.mimeType) {
        await _json(request, {'error': 'Content-Type must be application/json'},
            status: HttpStatus.unsupportedMediaType);
        return;
      }

      if (request.method == 'GET' && path == '/v1/models') {
        await _handleModels(request);
        return;
      }
      if (request.method == 'GET' && path == '/v1/server/capabilities') {
        await _handleCapabilities(request);
        return;
      }
      if (request.method == 'POST' && path == '/v1/chat/completions') {
        await _handleChatCompletions(request);
        return;
      }
      if (request.method == 'POST' && path == '/v1/completions') {
        await _handleCompletions(request);
        return;
      }

      await _json(request, {'error': 'Not found'}, status: HttpStatus.notFound);
    } on _ApiRequestError catch (error) {
      // Malformed/oversized input is a client error, not a server crash.
      try {
        if (error.status == HttpStatus.requestEntityTooLarge ||
            error.status == HttpStatus.requestTimeout) {
          await _rejectBody(request, error);
        } else {
          request.response.persistentConnection = false;
          await _json(request, {'error': error.message}, status: error.status);
        }
      } catch (_) {
        // A client that supplied a partial body may already have disconnected.
        try {
          await request.response.close();
        } catch (_) {}
      }
    } catch (error) {
      _onLog?.call('Request failed: $error');
      try {
        await _json(
          request,
          {'error': 'Internal server error'},
          status: HttpStatus.internalServerError,
        );
      } catch (_) {
        // The response may already be closed or detached (streaming).
        try {
          await request.response.close();
        } catch (_) {}
      }
    }
  }

  bool _isAuthorized(HttpRequest request) {
    final key = _apiKey;
    if (key == null || key.isEmpty) return !_networkBound;
    final header = request.headers.value(HttpHeaders.authorizationHeader) ?? '';
    return _constantTimeEquals(header.trim(), 'Bearer $key');
  }

  static bool _constantTimeEquals(String a, String b) {
    final x = utf8.encode(a);
    final y = utf8.encode(b);
    var diff = x.length ^ y.length;
    for (var i = 0; i < x.length && i < y.length; i++) {
      diff |= x[i] ^ y[i];
    }
    return diff == 0;
  }

  Future<void> _handleModels(HttpRequest request) async {
    final inference = Get.find<InferenceService>();
    final hasModel = inference.isModelLoaded.value;
    final systemAi = _systemAi;
    final systemReady = _systemAiReady;
    final meshModels = _meshModels;
    await _json(request, {
      'object': 'list',
      'data': [
        if (hasModel)
          {
            'id': inference.loadedModelName.value,
            'object': 'model',
            'created': DateTime.now().millisecondsSinceEpoch ~/ 1000,
            'owned_by': 'local',
          },
        if (systemReady && systemAi != null)
          {
            'id': _systemModelId,
            'object': 'model',
            'created': DateTime.now().millisecondsSinceEpoch ~/ 1000,
            'owned_by': 'system',
          },
        for (final m in meshModels)
          {
            'id': _meshModelId(m),
            'object': 'model',
            'created': DateTime.now().millisecondsSinceEpoch ~/ 1000,
            'owned_by': 'mesh:${m.nodeName}',
          },
      ],
    });
  }

  // ── Mesh-hosted models ───────────────────────────────────────────────

  MeshClusterService? get _mesh =>
      Get.isRegistered<MeshClusterService>()
          ? Get.find<MeshClusterService>()
          : null;

  /// Models other mesh devices currently offer, so clients of this server
  /// (OpenCode, the web client, SDKs) can use them too. Image models are
  /// excluded: the OpenAI endpoints here only serve text/chat.
  List<MeshHostedModel> get _meshModels {
    final mesh = _mesh;
    if (mesh == null || !mesh.clusterEnabled.value) {
      return const <MeshHostedModel>[];
    }
    return MeshLogic.chatHostedModels(
        mesh.hostedModels.where((m) => !m.isLocal).toList());
  }

  static const _meshGgufPrefix = 'mesh:gguf:';
  static const _meshSystemPrefix = 'mesh:system:';

  /// Stable OpenAI-style id for a model hosted on another mesh device.
  String _meshModelId(MeshHostedModel m) =>
      '${m.isSystem ? _meshSystemPrefix : _meshGgufPrefix}${m.modelName}';

  bool _isMeshModelId(String? id) =>
      id != null &&
      (id.startsWith(_meshGgufPrefix) || id.startsWith(_meshSystemPrefix));

  MeshHostedModel? _findMeshModel(String id) {
    for (final m in _meshModels) {
      if (_meshModelId(m) == id) return m;
    }
    return null;
  }

  // ── System AI (Gemini Nano / Apple Intelligence) ─────────────────────

  SystemAiService? get _systemAi =>
      Get.isRegistered<SystemAiService>() ? Get.find<SystemAiService>() : null;

  bool get _systemAiReady {
    final service = _systemAi;
    if (service == null || !service.isSupportedPlatform) return false;
    return service.availability.value?.available ?? false;
  }

  /// Stable OpenAI-style model id for the platform's built-in model,
  /// e.g. `gemini-nano` or `apple-intelligence`.
  String get _systemModelId {
    final name = _systemAi?.platformEngineName ?? 'System AI';
    return name
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
  }

  bool _isSystemModel(String? name) {
    if (name == null || name.trim().isEmpty) return false;
    final normalized = name
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    return normalized == _systemModelId ||
        normalized == 'system-ai' ||
        normalized.startsWith('gemini-nano') ||
        normalized.startsWith('apple-intelligence');
  }

  /// Serves the bundled chat web client at the server root. No key is
  /// needed to load the page (it's a client, not model output); the page
  /// itself asks for the key when the API requires one.
  Future<void> _handleWebClient(HttpRequest request) async {
    final html = _webClientHtml ??=
        await rootBundle.loadString('assets/web_client.html');
    final response = request.response;
    _addCorsHeaders(response);
    response.statusCode = HttpStatus.ok;
    response.headers.contentType =
        ContentType('text', 'html', charset: 'utf-8');
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
    response.write(html);
    await response.close();
  }

  Future<void> _handleCapabilities(HttpRequest request) async {
    final inference = Get.find<InferenceService>();
    final hasModel = inference.isModelLoaded.value;
    final isLiteRt = hasModel && inference.loadedModelRuntime.value == 'litert';
    final meshModels = _meshModels;
    final textReady = hasModel || _systemAiReady || meshModels.isNotEmpty;
    await _json(request, {
      'server': 'AI Chat Local OpenAI API',
      'running': true,
      'model': hasModel ? inference.loadedModelName.value : null,
      'runtime': inference.loadedModelRuntime.value,
      'requires_litert': false,
      'capabilities': {
        'text': textReady,
        'image': isLiteRt && inference.isVisionLoaded.value,
        'audio': isLiteRt,
        'streaming': textReady,
        'gguf': hasModel && !isLiteRt,
        'mesh': meshModels.isNotEmpty,
      },
      'mesh_models': [for (final m in meshModels) _meshModelId(m)],
      'system_model': _systemAiReady ? _systemModelId : null,
    });
  }

  Future<void> _handleChatCompletions(HttpRequest request) async {
    final body = await _readJson(request);
    final requestedModel = _requestedModel(body);
    final inference = Get.find<InferenceService>();
    // A model hosted on another mesh device: forward the prompt there.
    if (_isMeshModelId(requestedModel)) {
      await _handleMeshChatCompletions(request, body, requestedModel!);
      return;
    }
    final systemAi = _systemAi;
    // The built-in model serves the request when the client names it, or
    // when no GGUF is loaded but Gemini Nano / Apple Intelligence is ready.
    final useSystemAi = systemAi != null &&
        systemAi.isSupportedPlatform &&
        (_isSystemModel(requestedModel) ||
            (!inference.isModelLoaded.value && _systemAiReady));
    if (useSystemAi) {
      await _handleSystemChatCompletions(request, body, systemAi);
      return;
    }
    final lease = await _acquire(request, inference);
    if (lease == null) return;
    final tempFiles = <File>[];
    try {
      // One model is loaded at a time, and clients (PC chat apps, editors)
      // often send their own model name: serve the loaded model regardless,
      // as llama-server and LM Studio do.
      final model = requestedModel;
      if (model != null &&
          model.isNotEmpty &&
          model != inference.loadedModelName.value) {
        _onLog?.call('Request for "$model"; serving ${inference.loadedModelName.value}');
      }

      final parsed = await _parseChatRequest(body, tempFiles);
      if (parsed.error != null) {
        await _json(request, {'error': parsed.error},
            status: HttpStatus.badRequest);
        return;
      }

      final maxTokens = _maxTokens(body);
      final stop = _stop(body);
      if (body['stream'] == true) {
        await _streamChatResponse(request, inference, parsed, maxTokens, stop);
      } else {
        final stopsBefore = inference.stopCount;
        final text = await inference.generate(
          prompt: parsed.prompt,
          systemPrompt: parsed.systemPrompt ??
              _defaultSystemPrompt(inference.loadedModelName.value),
          conversationHistory: parsed.history,
          source: 'server',
          imagePath: parsed.imagePath,
          audioPath: parsed.audioPath,
          maxTokens: maxTokens,
          stopSequences: stop,
        );
        if (inference.stopCount != stopsBefore) {
          await _interrupted(request);
          return;
        }
        if (await _reportModelError(request, text)) return;
        await _json(
            request, _chatResponse(inference.loadedModelName.value, text));
      }
    } finally {
      _release(lease);
      await _deleteFiles(tempFiles);
    }
  }

  /// Serves a chat completion from a model hosted on another mesh device,
  /// routed through this device's mesh link (`mesh.generateRemoteTo`).
  Future<void> _handleMeshChatCompletions(
    HttpRequest request,
    Map<String, dynamic> body,
    String modelId,
  ) async {
    final mesh = _mesh;
    if (mesh == null || !mesh.clusterEnabled.value) {
      await _json(request, {'error': 'The device mesh is turned off'},
          status: HttpStatus.serviceUnavailable);
      return;
    }
    final hosted = _findMeshModel(modelId);
    if (hosted == null) {
      await _json(
          request,
          {'error': 'Model is not hosted in the mesh right now: $modelId'},
          status: HttpStatus.notFound);
      return;
    }
    final tempFiles = <File>[];
    try {
      final parsed = await _parseChatRequest(body, tempFiles);
      if (parsed.error != null) {
        await _json(request, {'error': parsed.error},
            status: HttpStatus.badRequest);
        return;
      }
      if (parsed.imagePath != null || parsed.audioPath != null) {
        await _json(
            request,
            {'error': 'Attachments are not supported for mesh-hosted models'},
            status: HttpStatus.badRequest);
        return;
      }
      final maxTokens = _maxTokens(body);
      final stop = _stop(body);
      if (body['stream'] == true) {
        await _streamMeshChatResponse(
            request, mesh, hosted, modelId, parsed, maxTokens, stop);
      } else {
        final text = await mesh.generateRemoteTo(
          nodeId: hosted.nodeId,
          systemMode: hosted.isSystem,
          modelName: hosted.modelName,
          prompt: parsed.prompt,
          systemPrompt: parsed.systemPrompt,
          conversationHistory: parsed.history,
          maxTokens: maxTokens,
        );
        if (await _reportModelError(request, text)) return;
        await _json(request, _chatResponse(modelId, _applyStop(text, stop)));
      }
    } on _ApiRequestError {
      rethrow;
    } catch (e) {
      await _json(request, {'error': '$e'},
          status: HttpStatus.badGateway);
    } finally {
      await _deleteFiles(tempFiles);
    }
  }

  Future<void> _streamMeshChatResponse(
    HttpRequest request,
    MeshClusterService mesh,
    MeshHostedModel hosted,
    String modelId,
    _ParsedChatRequest parsed,
    int? maxTokens,
    List<String> stop,
  ) async {
    final sse = await _openStream(request, onDisconnect: () {});
    final writer = _CompletionStreamWriter(
      sse, id: 'chatcmpl-${_id()}', model: modelId, chat: true, stops: stop,
    );
    try {
      final result = await mesh.generateRemoteTo(
        nodeId: hosted.nodeId,
        systemMode: hosted.isSystem,
        modelName: hosted.modelName,
        prompt: parsed.prompt,
        systemPrompt: parsed.systemPrompt,
        conversationHistory: parsed.history,
        maxTokens: maxTokens,
        onToken: writer.token,
      );
      writer.finish(result, errorType: 'mesh_error');
    } catch (e) {
      _onLog?.call('Mesh generation failed: $e');
      writer.error('Mesh generation failed: $e', 'mesh_error');
    } finally {
      await _closeStream(sse);
    }
  }

  /// Serves a chat completion with the platform's built-in model
  /// (Gemini Nano on Android, Apple Intelligence on Apple devices).
  Future<void> _handleSystemChatCompletions(
    HttpRequest request,
    Map<String, dynamic> body,
    SystemAiService system,
  ) async {
    var availability = system.availability.value;
    // A cached "unavailable" may be stale (the model was installed since).
    if (availability == null || !availability.available) {
      availability = await system.refreshAvailability();
    }
    if (!availability.available) {
      await _json(request, {'error': availability.label},
          status: HttpStatus.serviceUnavailable);
      return;
    }
    if (_busy != null || system.isGenerating.value) {
      await _json(request, {'error': 'Model is busy'}, status: 429);
      return;
    }
    final tempFiles = <File>[];
    final lease = _busy = Object();
    try {
      final parsed = await _parseChatRequest(body, tempFiles);
      if (parsed.error != null) {
        await _json(request, {'error': parsed.error},
            status: HttpStatus.badRequest);
        return;
      }
      if (parsed.imagePath != null || parsed.audioPath != null) {
        await _json(
            request,
            {'error': '${system.platformEngineName} supports text only'},
            status: HttpStatus.badRequest);
        return;
      }
      final maxTokens = _maxTokens(body);
      final stop = _stop(body);
      if (body['stream'] == true) {
        await _streamSystemChatResponse(request, system, parsed, maxTokens, stop);
      } else {
        final text = await system.generate(
          prompt: parsed.prompt,
          systemPrompt: parsed.systemPrompt,
          conversationHistory: parsed.history,
          maxTokens: maxTokens,
        );
        if (text.startsWith('ERROR:')) {
          await _json(request, {'error': text.substring(6).trim()},
              status: HttpStatus.serviceUnavailable);
          return;
        }
        await _json(request, _chatResponse(_systemModelId, _applyStop(text, stop)));
      }
    } finally {
      _release(lease);
      await _deleteFiles(tempFiles);
    }
  }

  Future<void> _streamSystemChatResponse(
    HttpRequest request,
    SystemAiService system,
    _ParsedChatRequest parsed,
    int? maxTokens,
    List<String> stop,
  ) async {
    final sse = await _openStream(request, onDisconnect: () {
      if (system.isGenerating.value) {
        unawaited(system.cancel().catchError((_) {}));
      }
    });
    final writer = _CompletionStreamWriter(
      sse, id: 'chatcmpl-${_id()}', model: _systemModelId, chat: true, stops: stop,
    );
    try {
      final result = await system.generate(
        prompt: parsed.prompt,
        systemPrompt: parsed.systemPrompt,
        conversationHistory: parsed.history,
        maxTokens: maxTokens,
        onToken: writer.token,
      );
      writer.finish(result, errorType: 'system_ai');
    } catch (e) {
      _onLog?.call('System AI generation failed: $e');
      writer.error('System AI generation failed', 'system_ai');
    } finally {
      await _closeStream(sse);
    }
  }

  /// Claims the local model synchronously. A lease is released only by the
  /// request that acquired it, even if the HTTP server is stopped/restarted.
  Future<Object?> _acquire(HttpRequest request, InferenceService inference) async {
    final modelError = _localModelError(inference);
    if (modelError != null) {
      await _json(request, {'error': modelError},
          status: HttpStatus.badRequest);
      return null;
    }
    if (_busy != null || inference.isGenerating.value) {
      await _json(request, {'error': 'Model is busy'}, status: 429);
      return null;
    }
    return _busy = Object();
  }

  void _release(Object lease) {
    if (identical(_busy, lease)) _busy = null;
  }

  Future<bool> _reportModelError(HttpRequest request, String result) async {
    if (!result.startsWith('ERROR:')) return false;
    await _json(request, {'error': result.substring(6).trim()},
        status: HttpStatus.serviceUnavailable);
    return true;
  }

  String _applyStop(String text, List<String> stop) {
    final filter = StopSequenceFilter(stop);
    filter.add(text);
    return filter.text;
  }

  String? _requestedModel(Map<String, dynamic> body) {
    final raw = body['model'];
    if (raw != null && raw is! String) {
      throw const _ApiRequestError(HttpStatus.badRequest, 'model must be a string');
    }
    if (body['stream'] != null && body['stream'] is! bool) {
      throw const _ApiRequestError(HttpStatus.badRequest, 'stream must be a boolean');
    }
    return (raw as String?)?.trim();
  }

  Future<void> _interrupted(HttpRequest request) => _json(
        request,
        {'error': 'Generation was interrupted (the app started its own response)'},
        status: HttpStatus.serviceUnavailable,
      );

  /// OpenAI `stop`: a string or a list of up to 4 strings.
  List<String> _stop(Map<String, dynamic> body) {
    final raw = body['stop'];
    if (raw is String) return raw.isEmpty ? const [] : [raw];
    if (raw is List) {
      return raw.whereType<String>().where((s) => s.isNotEmpty).take(4).toList();
    }
    return const [];
  }

  int? _maxTokens(Map<String, dynamic> body) {
    final raw = body['max_completion_tokens'] ?? body['max_tokens'];
    if (raw == null) return null;
    if (raw is! num || !raw.isFinite || raw <= 0 ||
        raw != raw.truncateToDouble() || raw > 0x7fffffff) {
      throw const _ApiRequestError(
        HttpStatus.badRequest, 'max_tokens must be a positive integer',
      );
    }
    return raw.toInt();
  }

  Future<void> _deleteFiles(List<File> files) async {
    for (final file in files) {
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
  }

  Future<void> _handleCompletions(HttpRequest request) async {
    final inference = Get.find<InferenceService>();
    final lease = await _acquire(request, inference);
    if (lease == null) return;
    try {
      final body = await _readJson(request);
      final requestedModel = _requestedModel(body);
      // Mesh models are chat models; the completions endpoint only serves
      // the local model, so never let such an id look routable here.
      if (_isMeshModelId(requestedModel)) {
        await _json(
            request,
            {
              'error': 'Model "$requestedModel" is a mesh chat model; use '
                  '/v1/chat/completions.'
            },
            status: HttpStatus.badRequest);
        return;
      }
      final prompt = body['prompt'];
      if (prompt is! String || prompt.trim().isEmpty) {
        await _json(request, {'error': 'prompt is required'},
            status: HttpStatus.badRequest);
        return;
      }

      final maxTokens = _maxTokens(body);
      final stop = _stop(body);
      if (body['stream'] == true) {
        await _streamCompletionResponse(
            request, inference, prompt, maxTokens, stop);
      } else {
        final stopsBefore = inference.stopCount;
        final text = await inference.generate(
          prompt: prompt,
          systemPrompt: _defaultSystemPrompt(inference.loadedModelName.value),
          source: 'server',
          maxTokens: maxTokens,
          stopSequences: stop,
        );
        if (inference.stopCount != stopsBefore) {
          await _interrupted(request);
          return;
        }
        if (await _reportModelError(request, text)) return;
        await _json(request, {
          'id': 'cmpl-${_id()}',
          'object': 'text_completion',
          'created': DateTime.now().millisecondsSinceEpoch ~/ 1000,
          'model': inference.loadedModelName.value,
          'choices': [
            {'index': 0, 'text': text, 'finish_reason': 'stop'}
          ],
        });
      }
    } finally {
      _release(lease);
    }
  }

  String? _localModelError(InferenceService inference) {
    if (!inference.isModelLoaded.value) {
      return 'No local model loaded. Load a GGUF or LiteRT-LM model first.';
    }
    return null;
  }

  /// Temp files are appended to [tempFiles] as they're written so the caller
  /// can always delete them, including when parsing fails part-way.
  Future<_ParsedChatRequest> _parseChatRequest(
      Map<String, dynamic> body, List<File> tempFiles) async {
    final rawMessages = body['messages'];
    if (rawMessages is! List || rawMessages.isEmpty) {
      return _ParsedChatRequest.error('messages must be a non-empty array');
    }

    final last = rawMessages.last;
    if (last is! Map || last['role'] != 'user') {
      return _ParsedChatRequest.error('last message must have the user role');
    }

    final systemParts = <String>[];
    final history = <Map<String, String>>[];
    var lastUserText = '';
    String? imagePath;
    String? audioPath;

    for (var i = 0; i < rawMessages.length; i++) {
      final raw = rawMessages[i];
      if (raw is! Map) {
        return _ParsedChatRequest.error('message[$i] must be an object');
      }
      final role = '${raw['role'] ?? ''}';
      if (role != 'system' && role != 'developer' &&
          role != 'user' && role != 'assistant') {
        return _ParsedChatRequest.error('message[$i].role is unsupported');
      }
      final contentResult = await _parseContent(raw['content'], tempFiles);
      if (contentResult.error != null) {
        return _ParsedChatRequest.error(contentResult.error!);
      }
      if ((imagePath != null && contentResult.imagePath != null) ||
          (audioPath != null && contentResult.audioPath != null)) {
        return _ParsedChatRequest.error(
          'only one image and one audio file are supported per request',
        );
      }
      if (role != 'user' &&
          (contentResult.imagePath != null || contentResult.audioPath != null)) {
        return _ParsedChatRequest.error('attachments must be in user messages');
      }
      imagePath ??= contentResult.imagePath;
      audioPath ??= contentResult.audioPath;

      if (role == 'system' || role == 'developer') {
        if (contentResult.text.trim().isNotEmpty) {
          systemParts.add(contentResult.text.trim());
        }
        continue;
      }
      if (i == rawMessages.length - 1 && role == 'user') {
        lastUserText = contentResult.text.trim();
      } else {
        history.add({'role': role, 'content': contentResult.text});
      }
    }

    if (lastUserText.isEmpty && imagePath == null && audioPath == null) {
      return _ParsedChatRequest.error(
          'last user message must contain text, image, or audio');
    }

    return _ParsedChatRequest(
      prompt: lastUserText.isEmpty ? 'Describe this attachment.' : lastUserText,
      systemPrompt: systemParts.isEmpty ? null : systemParts.join('\n'),
      history: history,
      imagePath: imagePath,
      audioPath: audioPath,
    );
  }

  Future<_ContentResult> _parseContent(
      dynamic content, List<File> tempFiles) async {
    if (content is String) return _ContentResult(text: content);
    if (content is! List) {
      return _ContentResult.error(
          'message.content must be a string or content array');
    }

    final text = StringBuffer();
    String? imagePath;
    String? audioPath;

    for (final part in content) {
      if (part is! Map) {
        return _ContentResult.error('content part must be an object');
      }
      final type = '${part['type'] ?? ''}';
      if (type == 'text') {
        text.write('${part['text'] ?? ''}');
      } else if (type == 'image_url') {
        if (imagePath != null) {
          return _ContentResult.error(
              'only one image is supported per request');
        }
        final imageUrl = part['image_url'];
        final url = imageUrl is Map ? '${imageUrl['url'] ?? ''}' : '';
        final file = await _dataUrlToTempFile(url, 'image');
        if (file.error != null) return _ContentResult.error(file.error!);
        imagePath = file.path;
        tempFiles.add(file.file!);
      } else if (type == 'input_audio' || type == 'audio_url') {
        if (audioPath != null) {
          return _ContentResult.error(
              'only one audio file is supported per request');
        }
        final raw = part[type == 'input_audio' ? 'input_audio' : 'audio_url'];
        var data = raw is Map ? '${raw['data'] ?? raw['url'] ?? ''}' : '';
        if (type == 'input_audio' && raw is Map && !data.startsWith('data:')) {
          final format = raw['format'];
          if (format != 'wav' && format != 'mp3') {
            return _ContentResult.error('input_audio.format must be wav or mp3');
          }
          data = 'data:audio/$format;base64,$data';
        }
        final file = await _dataUrlToTempFile(data, 'audio');
        if (file.error != null) return _ContentResult.error(file.error!);
        audioPath = file.path;
        tempFiles.add(file.file!);
      } else {
        return _ContentResult.error('unsupported content part type: $type');
      }
    }

    return _ContentResult(
      text: text.toString(),
      imagePath: imagePath,
      audioPath: audioPath,
    );
  }

  Future<_TempFileResult> _dataUrlToTempFile(String value, String kind) async {
    if (!value.startsWith('data:')) {
      return _TempFileResult.error(
          'Only base64 data URLs are accepted for $kind input');
    }
    final comma = value.indexOf(',');
    if (comma <= 0 || !value.substring(0, comma).contains(';base64')) {
      return _TempFileResult.error('$kind input must be a base64 data URL');
    }
    final meta = value.substring(5, comma).toLowerCase();
    final encoded = value.substring(comma + 1);
    if (encoded.length > maxDecodedAttachmentBytes * 2) {
      return _TempFileResult.error('$kind input is too large');
    }
    late List<int> bytes;
    try {
      bytes = base64Decode(encoded);
    } catch (_) {
      return _TempFileResult.error('$kind input has invalid base64');
    }
    if (bytes.isEmpty) {
      return _TempFileResult.error('$kind input is empty');
    }
    if (bytes.length > maxDecodedAttachmentBytes) {
      return _TempFileResult.error('$kind input is too large');
    }
    final ext = _extensionForMime(meta, kind);
    final dir = await getTemporaryDirectory();
    final file = File('${dir.path}/server_${kind}_${_id()}.$ext');
    await file.writeAsBytes(bytes, flush: true);
    return _TempFileResult(file);
  }

  String _extensionForMime(String mime, String kind) {
    if (mime.contains('png')) return 'png';
    if (mime.contains('webp')) return 'webp';
    if (mime.contains('jpg') || mime.contains('jpeg')) return 'jpg';
    if (mime.contains('wav')) return 'wav';
    if (mime.contains('mp3') || mime.contains('mpeg')) return 'mp3';
    if (mime.contains('m4a') || mime.contains('mp4')) return 'm4a';
    return kind == 'image' ? 'png' : 'wav';
  }

  Future<void> _streamChatResponse(
    HttpRequest request,
    InferenceService inference,
    _ParsedChatRequest parsed,
    int? maxTokens,
    List<String> stop,
  ) async {
    final sse = await _openStream(request, onDisconnect: () {
      if (inference.generationSource.value == 'server') {
        unawaited(inference.stopGeneration().catchError((_) {}));
      }
    });
    final model = inference.loadedModelName.value;
    final writer = _CompletionStreamWriter(
      sse, id: 'chatcmpl-${_id()}', model: model, chat: true,
    );
    try {
      final stopsBefore = inference.stopCount;
      final result = await inference.generate(
        prompt: parsed.prompt,
        systemPrompt: parsed.systemPrompt ?? _defaultSystemPrompt(model),
        conversationHistory: parsed.history,
        source: 'server',
        imagePath: parsed.imagePath,
        audioPath: parsed.audioPath,
        maxTokens: maxTokens,
        stopSequences: stop,
        onToken: writer.token,
      );
      if (inference.stopCount != stopsBefore) {
        writer.error('Generation was interrupted', 'interrupted');
      } else {
        writer.finish(result);
      }
    } catch (e) {
      _onLog?.call('Local generation failed: $e');
      writer.error('Local generation failed', 'model_error');
    } finally {
      await _closeStream(sse);
    }
  }

  Future<void> _streamCompletionResponse(
    HttpRequest request,
    InferenceService inference,
    String prompt,
    int? maxTokens,
    List<String> stop,
  ) async {
    final sse = await _openStream(request, onDisconnect: () {
      if (inference.generationSource.value == 'server') {
        unawaited(inference.stopGeneration().catchError((_) {}));
      }
    });
    final model = inference.loadedModelName.value;
    final writer = _CompletionStreamWriter(
      sse, id: 'cmpl-${_id()}', model: model, chat: false,
    );
    try {
      final stopsBefore = inference.stopCount;
      final result = await inference.generate(
        prompt: prompt,
        systemPrompt: _defaultSystemPrompt(model),
        source: 'server',
        maxTokens: maxTokens,
        stopSequences: stop,
        onToken: writer.token,
      );
      if (inference.stopCount != stopsBefore) {
        writer.error('Generation was interrupted', 'interrupted');
      } else {
        writer.finish(result);
      }
    } catch (e) {
      _onLog?.call('Local generation failed: $e');
      writer.error('Local generation failed', 'model_error');
    } finally {
      await _closeStream(sse);
    }
  }

  Future<_SseStream> _openStream(
    HttpRequest request, {
    required void Function() onDisconnect,
  }) async {
    final response = request.response;
    _addCorsHeaders(response);
    final stream = await _SseStream.open(response, onDisconnect: onDisconnect);
    _activeStreams.add(stream);
    return stream;
  }

  Future<void> _closeStream(_SseStream stream) async {
    _activeStreams.remove(stream);
    await stream.close();
  }

  Map<String, dynamic> _chatResponse(String model, String text) {
    return {
      'id': 'chatcmpl-${_id()}',
      'object': 'chat.completion',
      'created': DateTime.now().millisecondsSinceEpoch ~/ 1000,
      'model': model,
      'choices': [
        {
          'index': 0,
          'message': {'role': 'assistant', 'content': text},
          'finish_reason': 'stop',
        }
      ],
    };
  }

  Future<Map<String, dynamic>> _readJson(HttpRequest request) async {
    const tooLarge = _ApiRequestError(
      HttpStatus.requestEntityTooLarge, 'Request body is too large',
    );
    if (request.contentLength > maxBodyBytes) throw tooLarge;
    final builder = BytesBuilder(copy: false);
    try {
      await for (final chunk in request.timeout(const Duration(seconds: 30))) {
        if (builder.length + chunk.length > maxBodyBytes) throw tooLarge;
        builder.add(chunk);
      }
      final decoded = jsonDecode(utf8.decode(builder.takeBytes()));
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('JSON body must be an object');
      }
      return decoded;
    } on FormatException {
      throw const _ApiRequestError(HttpStatus.badRequest, 'Invalid JSON object');
    } on TimeoutException {
      throw const _ApiRequestError(HttpStatus.requestTimeout, 'Request body timed out');
    }
  }

  // HttpServer normally drains an unread request before sending a response.
  // For an oversized or stalled upload, detach and close the connection
  // instead of waiting for attacker-controlled data to finish arriving.
  Future<void> _rejectBody(HttpRequest request, _ApiRequestError error) async {
    final response = request.response;
    final payload = utf8.encode(jsonEncode({'error': error.message}));
    _addCorsHeaders(response);
    response.statusCode = error.status;
    response.headers.contentType = ContentType.json;
    response.headers.chunkedTransferEncoding = false;
    response.headers.contentLength = payload.length;
    response.persistentConnection = false;
    final socket = await response.detachSocket(writeHeaders: true);
    try {
      socket.add(payload);
      await socket.flush().timeout(const Duration(seconds: 2));
      await socket.close().timeout(const Duration(seconds: 2));
    } finally {
      socket.destroy();
    }
  }

  Future<void> _json(
    HttpRequest request,
    Map<String, dynamic> data, {
    int status = HttpStatus.ok,
  }) async {
    _addCorsHeaders(request.response);
    request.response.statusCode = status;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(data));
    await request.response.close();
  }

  void _addCorsHeaders(HttpResponse response) {
    // Only allow browser access when a key is required, so an arbitrary web
    // page can't read model output from an open server.
    if (_apiKey == null) return;
    response.headers.set(HttpHeaders.accessControlAllowOriginHeader, '*');
    response.headers
        .set(HttpHeaders.accessControlAllowMethodsHeader, 'GET,POST,OPTIONS');
    response.headers.set(
      HttpHeaders.accessControlAllowHeadersHeader,
      'Content-Type, Authorization',
    );
  }

  Future<String?> _reachableIpv4Address() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final interface in interfaces) {
        for (final address in interface.addresses) {
          if (!address.isLoopback) return address.address;
        }
      }
    } catch (_) {}
    return null;
  }

  String _id() {
    final rng = Random.secure();
    return List.generate(12, (_) => rng.nextInt(16).toRadixString(16)).join();
  }

  String _defaultSystemPrompt(String modelName) {
    if (Get.isRegistered<SettingsController>()) {
      return Get.find<SettingsController>().effectiveSystemPromptForModel(
        modelName,
      );
    }
    if (AppConstants.isUncensoredModelName(modelName)) {
      return AppConstants.uncensoredSystemPrompt;
    }
    return AppConstants.systemPrompt;
  }
}

/// Streams server-sent events over the raw socket.
///
/// dart:io's HttpServer never reports a client that hangs up mid-response
/// (flush() keeps succeeding and `done` never errors), so the response is
/// detached and the socket itself is watched: it closes the moment the client
/// goes away. Writes are fire-and-forget, so nothing here can block the
/// request handler (and leave the server stuck busy).
class _SseStream {
  _SseStream._(this._socket, this._onDisconnect) {
    _socket.listen(
      (_) {},
      onDone: _disconnect,
      onError: (_) => _disconnect(),
      cancelOnError: true,
    );
    unawaited(_socket.done.then<void>(
      (_) => _disconnect(),
      onError: (Object _, StackTrace __) => _disconnect(),
    ));
  }

  static Future<_SseStream> open(
    HttpResponse response, {
    required void Function() onDisconnect,
  }) async {
    response.statusCode = HttpStatus.ok;
    response.headers.contentType =
        ContentType('text', 'event-stream', charset: 'utf-8');
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
    // The body ends when the connection closes; no chunked framing needed.
    response.headers.chunkedTransferEncoding = false;
    response.headers.set(HttpHeaders.connectionHeader, 'close');
    final socket = await response.detachSocket(writeHeaders: true);
    return _SseStream._(socket, onDisconnect);
  }

  final Socket _socket;
  final void Function() _onDisconnect;
  bool _disconnected = false;
  bool _closed = false;

  void event(Object payload) => raw('data: ${jsonEncode(payload)}\n\n');

  void raw(String chunk) {
    if (_disconnected || _closed) return;
    try {
      _socket.write(chunk);
    } catch (_) {
      _disconnect();
    }
  }

  void _disconnect() {
    if (_disconnected) return;
    _disconnected = true;
    if (!_closed) _onDisconnect();
  }

  void abort() {
    _disconnect();
    _closed = true;
    _socket.destroy();
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await _socket.close().timeout(const Duration(seconds: 2));
    } catch (_) {
      _socket.destroy();
    }
  }
}

class _ParsedChatRequest {
  final String prompt;
  final String? systemPrompt;
  final List<Map<String, String>> history;
  final String? imagePath;
  final String? audioPath;
  final String? error;

  _ParsedChatRequest({
    required this.prompt,
    required this.systemPrompt,
    required this.history,
    required this.imagePath,
    required this.audioPath,
  }) : error = null;

  _ParsedChatRequest.error(this.error)
      : prompt = '',
        systemPrompt = null,
        history = const [],
        imagePath = null,
        audioPath = null;
}

class _ContentResult {
  final String text;
  final String? imagePath;
  final String? audioPath;
  final String? error;

  _ContentResult({
    required this.text,
    this.imagePath,
    this.audioPath,
  }) : error = null;

  _ContentResult.error(this.error)
      : text = '',
        imagePath = null,
        audioPath = null;
}

class _TempFileResult {
  final File? file;
  final String? error;

  _TempFileResult(this.file) : error = null;
  _TempFileResult.error(this.error) : file = null;

  String get path => file!.path;
}

class _ApiRequestError implements Exception {
  final int status;
  final String message;
  const _ApiRequestError(this.status, this.message);
}

/// The response shape is shared by all three backends, so OpenAI clients get
/// role, content and a terminal finish_reason event (then [DONE]) regardless
/// of whether the answer was produced by a local, system or mesh model.
class _CompletionStreamWriter {
  _CompletionStreamWriter(
    this._sse, {
    required this.id,
    required this.model,
    required this.chat,
    List<String> stops = const [],
  }) : _filter = StopSequenceFilter(stops);

  final _SseStream _sse;
  final String id;
  final String model;
  final bool chat;
  final StopSequenceFilter _filter;
  final _received = StringBuffer();
  final int _created = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  bool _roleSent = false;

  void _chunk({String? content, bool role = false, String? reason}) {
    _sse.event({
      'id': id,
      'object': chat ? 'chat.completion.chunk' : 'text_completion',
      'created': _created,
      'model': model,
      'choices': [
        {
          'index': 0,
          if (chat)
            'delta': {
              if (role) 'role': 'assistant',
              if (content != null) 'content': content,
            }
          else
            'text': content ?? '',
          'finish_reason': reason,
        },
      ],
    });
  }

  void _role() {
    if (!chat || _roleSent) return;
    _roleSent = true;
    _chunk(role: true);
  }

  void _content(String text) {
    if (text.isEmpty) return;
    _role();
    _chunk(content: text);
  }

  void token(String text) {
    if (text.isEmpty || _filter.stopped) return;
    _received.write(text);
    _content(_filter.add(text));
  }

  void finish(String result, {String errorType = 'model_error'}) {
    if (result.startsWith('ERROR:')) {
      error(result.substring(6).trim(), errorType);
      return;
    }
    final streamed = _received.toString();
    if (!_filter.stopped && result.startsWith(streamed)) {
      token(result.substring(streamed.length));
    }
    _content(_filter.flush());
    _role();
    _chunk(reason: 'stop');
    _sse.raw('data: [DONE]\n\n');
  }

  void error(String message, String type) {
    // No successful finish or [DONE] after an error/partial generation.
    _sse.event({'error': {'message': message, 'type': type}});
  }
}
