import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show compute, kIsWeb;
import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import 'package:get/get.dart';
import 'package:image/image.dart' as img;
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:speech_to_text/speech_to_text.dart' as stt;
import 'package:uuid/uuid.dart';
import 'package:gal/gal.dart';
import '../controllers/settings_controller.dart';
import '../core/constants.dart';
import '../core/ui.dart';
import '../models/chat_message.dart';
import '../models/chat_session.dart';
import '../models/workspace.dart';
import '../ffi/sd_ffi_bindings.dart';
import '../services/hive_service.dart';
import '../services/inference_service.dart';
import '../services/mesh_service.dart';
import '../services/cloud_service.dart';
import '../services/agent_mesh_service.dart';
import '../services/runtimes/engines/tarkh_engine.dart';
import '../services/system_ai_service.dart';
import '../services/system_ai_notification_service.dart';
import '../services/t3_agent_service.dart';
import '../services/local_image_service.dart';
import '../services/app_log_service.dart';
import '../services/image_generation_notification_service.dart';
import '../services/document_extractor_service.dart';
import '../services/workspace_service.dart';
import '../utils/thought_parser.dart';

const int _visionImageMaxSide = 768;
const int _visionImageJpegQuality = 72;

Uint8List? _resizeVisionImageBytes(Map<String, dynamic> args) {
  final bytes = args['bytes'] as Uint8List;
  final decoded = img.decodeImage(bytes);
  if (decoded == null) return null;

  final longestSide =
      decoded.width > decoded.height ? decoded.width : decoded.height;
  if (longestSide <= _visionImageMaxSide) {
    return bytes;
  }

  final resized = img.copyResize(
    decoded,
    width: decoded.width >= decoded.height ? _visionImageMaxSide : null,
    height: decoded.height > decoded.width ? _visionImageMaxSide : null,
    interpolation: img.Interpolation.average,
  );
  return Uint8List.fromList(
    img.encodeJpg(resized, quality: _visionImageJpegQuality),
  );
}

class ChatController extends GetxController {
  final HiveService _hive = Get.find<HiveService>();
  final _uuid = const Uuid();

  // State
  final sessions = <ChatSession>[].obs;
  final messages = <ChatMessage>[].obs;
  final currentSessionId = ''.obs;

  /// Workspace assigned to the open chat (shared files + instructions).
  final currentWorkspaceId = Rxn<String>();
  Workspace? get activeWorkspace {
    if (!Get.isRegistered<WorkspaceService>()) return null;
    return Get.find<WorkspaceService>().byId(currentWorkspaceId.value);
  }

  final isLoading = false.obs;
  final inputText = ''.obs;
  final selectedImagePath = Rxn<String>();
  final selectedImageBase64 = Rxn<String>();
  final selectedFileName = Rxn<String>();
  final selectedFileContent = Rxn<String>();
  final selectedFilePath = Rxn<String>();
  final selectedFileType = Rxn<String>();
  final selectedFileSize = 0.obs;

  // Batch Image Generation
  final batchPrompts = <String>[].obs;
  final batchModeAccepted = false.obs;
  final lastBatchImagesBase64 = <String>[].obs;

  // Real-time streaming state — the AI response as it's being generated
  final streamingResponse = ''.obs;
  final isStreaming = false.obs;
  final streamingAttachmentType = Rxn<String>();

  // Image generation progress (lightweight, replaces text-heavy updates)
  final imageGenStep = 0.obs;
  final imageGenTotal = 0.obs;
  final imageGenEstimatedSecs = 0.obs;
  final imageGenStartTime = Rxn<DateTime>();
  final imageGenDecoding = false.obs;

  // Speech-to-text
  final isListening = false.obs;
  final sttAvailable = false.obs;
  final _speech = stt.SpeechToText();

  final textController = TextEditingController();
  final inputFocus = FocusNode();
  final scrollController = ScrollController();
  Timer? _scrollTimer;
  bool _followStreaming = true;
  bool _scrollListenerAttached = false;
  int _generationSerial = 0;
  bool _batchCancelled = false;

  @override
  void onInit() {
    super.onInit();
    scrollController.addListener(_handleUserScroll);
    _scrollListenerAttached = true;
    batchModeAccepted.value = _hive.getSetting<bool>(
            AppConstants.keyBatchModeWarningAccepted,
            defaultValue: false) ??
        false;
    loadSessions();
    _initSpeech();
  }

  Future<void> _initSpeech() async {
    try {
      sttAvailable.value = await _speech.initialize(
        onError: (_) => isListening.value = false,
        onStatus: (status) {
          if (status == 'done' || status == 'notListening') {
            isListening.value = false;
          }
        },
      );
    } catch (_) {
      sttAvailable.value = false;
    }
  }

  Future<void> toggleListening() async {
    try {
      if (isListening.value) {
        await _speech.stop();
        isListening.value = false;
        return;
      }
      if (!sttAvailable.value) {
        try {
          final ok = await _speech.initialize();
          sttAvailable.value = ok;
        } catch (_) {
          sttAvailable.value = false;
        }
        if (!sttAvailable.value) return;
      }
      await _speech.listen(
        onResult: (result) {
          textController.text = result.recognizedWords;
          inputText.value = result.recognizedWords;
        },
        listenFor: const Duration(seconds: 60),
        pauseFor: const Duration(seconds: 4),
        localeId: 'en_US',
      );
      isListening.value = true;
    } catch (_) {
      isListening.value = false;
    }
  }

  @override
  void onClose() {
    _scrollTimer?.cancel();
    if (_scrollListenerAttached) {
      scrollController.removeListener(_handleUserScroll);
    }
    textController.dispose();
    inputFocus.dispose();
    scrollController.dispose();
    super.onClose();
  }

  // ─── Session Management ─────────────────────────

  void acceptBatchMode() {
    batchModeAccepted.value = true;
    _hive.setSetting(AppConstants.keyBatchModeWarningAccepted, true);
  }

  void loadSessions() {
    final raw = _hive.getAllSessions();
    sessions.value = raw.map((m) => ChatSession.fromMap(m)).toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
  }

  void createNewChat() {
    final id = _uuid.v4();
    final session = ChatSession(
      id: id,
      title: 'New Chat',
      workspaceId: currentWorkspaceId.value,
    );
    _hive.saveSession(id, session.toMap());
    sessions.insert(0, session);
    openChat(id);
  }

  /// Assigns (or clears) the workspace for the open chat. Kept in memory even
  /// before the first message so a fresh chat can be created inside it.
  void assignWorkspace(String? workspaceId) {
    currentWorkspaceId.value =
        (workspaceId == null || workspaceId.isEmpty) ? null : workspaceId;
    final sid = currentSessionId.value;
    if (sid.isEmpty) return;
    final idx = sessions.indexWhere((s) => s.id == sid);
    if (idx < 0) return;
    final updated =
        sessions[idx].copyWith(workspaceId: currentWorkspaceId.value);
    sessions[idx] = updated;
    _hive.saveSession(updated.id, updated.toMap());
  }

  void _resetInferenceContext() {
    final inference = Get.find<InferenceService>();
    if (inference.isModelLoaded.value) {
      unawaited(inference.resetConversation());
    }
  }

  void openChat(String sessionId) {
    stopGenerating();
    currentSessionId.value = sessionId;
    final session = sessions.firstWhereOrNull((s) => s.id == sessionId);
    currentWorkspaceId.value = session?.workspaceId;
    final raw = _hive.getMessagesForChat(sessionId);
    messages.value = raw.map((m) => ChatMessage.fromMap(m)).toList()
      ..sort((a, b) => a.timestamp.compareTo(b.timestamp));
    final inference = Get.find<InferenceService>();
    if (inference.isModelLoaded.value) {
      inference.refreshContextInfo();
    }
    _resetInferenceContext();
    _scrollToBottom(force: true);
  }

  void deleteChat(String sessionId) {
    if (currentSessionId.value == sessionId && isLoading.value) {
      stopGenerating();
    }
    _hive.deleteSession(sessionId);
    sessions.removeWhere((s) => s.id == sessionId);
    if (currentSessionId.value == sessionId) {
      currentSessionId.value = '';
      currentWorkspaceId.value = null;
      messages.clear();
    }
  }

  // ─── Image Handling ─────────────────────────────

  Future<void> pickImage({ImageSource source = ImageSource.gallery}) async {
    final picker = ImagePicker();
    final file = await picker.pickImage(
      source: source,
      maxWidth: _visionImageMaxSide.toDouble(),
      maxHeight: _visionImageMaxSide.toDouble(),
      imageQuality: _visionImageJpegQuality,
    );
    if (file != null) {
      selectedImagePath.value = file.path;
      selectedImageBase64.value = null;
      selectedFileName.value = file.name;
      selectedFilePath.value = file.path;
      selectedFileType.value = 'image';
      selectedFileSize.value = await file.length();
      selectedFileContent.value = null;
      _checkVisionSupport();
    }
  }

  void clearImage({bool deleteFile = true}) {
    final path = selectedImagePath.value;
    selectedImagePath.value = null;
    selectedImageBase64.value = null;
    if (deleteFile && path != null && path.isNotEmpty) {
      try {
        final f = File(path);
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    }
    if (selectedFileType.value == 'image') {
      clearFile();
    }
  }

  void _checkVisionSupport() {
    final s = Get.find<SettingsController>();
    if (s.inferenceMode.value != 'cloud') return;

    final provider = s.cloudProvider.value;
    String modelName = '';
    switch (provider) {
      case 'anthropic':
        modelName = s.anthropicModel.value;
        break;
      case 'google':
        modelName = s.googleModel.value;
        break;
      case 'kimi':
        modelName = s.kimiModel.value;
        break;
      case 'stability':
        modelName = s.stabilityModel.value;
        break;
      case 'nvidia':
        modelName = s.nvidiaModel.value;
        break;
      case 'openrouter':
        modelName = s.openRouterModel.value;
        break;
      case 'deepseek':
        modelName = s.deepSeekModel.value;
        break;
      case 'custom':
        modelName = s.customCloudModel.value;
        break;
      default:
        modelName = s.openaiModel.value;
        break;
    }

    final model = modelName.toLowerCase();

    // Known vision keywords in cloud model names
    final isVision = model.contains('vision') ||
        model.contains('-vl') ||
        model.contains('gpt-4o') ||
        model.contains('claude-3') ||
        model.contains('gemini') ||
        model.contains('pixtral') ||
        model.contains('llava') ||
        model.contains('omni');

    if (!isVision) {
      showToast(
        'Warning: Text-Only Model',
        'The selected model ($modelName) might not support images. If you get an error, switch to a vision model (like Gemini, GPT-4o, or Claude 3).',
        tone: ToastTone.warning,
        duration: const Duration(seconds: 6),
      );
    }
  }

  /// [documentsOnly] limits the picker to PDF/DOCX/text/code — used for
  /// text-only local models (e.g. GGUF) that can't take images or audio.
  Future<void> pickFile({bool documentsOnly = false}) async {
    try {
      const mediaExtensions = {
        'png', 'jpg', 'jpeg', 'webp', 'gif', 'heic', //
        'mp3', 'm4a', 'wav', 'aac', 'ogg', 'flac',
      };
      final result = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: [
          'png',
          'jpg',
          'jpeg',
          'webp',
          'gif',
          'heic',
          'pdf',
          'docx',
          'mp3',
          'm4a',
          'wav',
          'aac',
          'ogg',
          'flac',
          'txt',
          'md',
          'json',
          'csv',
          'log',
          'yaml',
          'yml',
          'xml',
          'dart',
          'kt',
          'java',
          'js',
          'ts',
          'py'
        ].where((e) => !documentsOnly || !mediaExtensions.contains(e)).toList(),
        withData: kIsWeb,
      );
      if (result == null) return;
      final file = result.files.single;
      final extension = file.extension?.toLowerCase() ?? '';
      final fileType = _attachmentTypeForExtension(extension);

      // Reject unsupported or extension-less files
      if (documentsOnly && (fileType == 'image' || fileType == 'audio')) {
        showToast(
          'Not supported by this model',
          'This model reads text only. Attach a PDF, DOCX, or text/code file.',
          tone: ToastTone.warning,
        );
        return;
      }

      if (extension.isEmpty || fileType == 'file') {
        showToast(
          'Unsupported file',
          'Only images, audio, PDF, DOCX, and text/code files are supported.',
          tone: ToastTone.warning,
        );
        return;
      }

      if (fileType == 'image') {
        final bytes = file.bytes ??
            (file.path != null ? await File(file.path!).readAsBytes() : null);
        if (bytes == null) return;
        final optimizedPath = await _prepareVisionImagePath(
          bytes: bytes,
          originalName: file.name,
          fallbackPath: file.path,
        );

        selectedFileName.value = file.name;
        selectedFilePath.value = optimizedPath;
        selectedFileType.value = 'image';
        selectedFileSize.value = await File(optimizedPath).length();
        selectedFileContent.value = null;
        selectedImagePath.value = optimizedPath;
        selectedImageBase64.value = null;
        _checkVisionSupport();
        return;
      }

      selectedFileName.value = file.name;
      selectedFilePath.value = file.path;
      selectedFileType.value = fileType;
      selectedFileSize.value = file.size;
      selectedFileContent.value = null;

      selectedImagePath.value = null;
      selectedImageBase64.value = null;

      if (fileType == 'pdf' || fileType == 'docx') {
        final path = file.path;
        if (path != null) {
          try {
            var content = await DocumentExtractorService.extractText(
              path,
              extension,
            );
            selectedFileContent.value = _fitToContext(content);
          } catch (e) {
            Get.find<AppLogService>().warning(
              'Document extraction failed',
              details: e,
            );
            selectedFileContent.value =
                '[Could not extract text from ${selectedFileName.value}: $e]';
          }
        }
      } else if (fileType == 'text') {
        final bytes = file.bytes ??
            (file.path != null ? await File(file.path!).readAsBytes() : null);
        if (bytes == null) return;
        selectedFileSize.value = file.size > 0 ? file.size : bytes.length;
        selectedFileContent.value =
            _fitToContext(utf8.decode(bytes, allowMalformed: true));
      }
    } catch (e) {
      Get.find<AppLogService>().warning('File attachment failed', details: e);
      showToast('File not attached', '$e', tone: ToastTone.error);
    }
  }

  /// Trims extracted document text so it fits the model's context window.
  /// Cloud models get up to 12k chars; local models get roughly half their
  /// context (~4 chars per token), leaving room for history and the reply.
  String _fitToContext(String content) {
    var limit = 12000;
    final s = Get.find<SettingsController>();
    if (s.inferenceMode.value == 'system') {
      // Gemini Nano and Apple's on-device model have small context windows.
      limit = 8000;
    } else if (s.inferenceMode.value == 'local') {
      final inf = Get.find<InferenceService>();
      final ctx = inf.contextTokensTotal.value > 0
          ? inf.contextTokensTotal.value
          : s.contextSize.value;
      if (ctx > 0) limit = (ctx * 2).clamp(2000, 12000).toInt();
    } else if (s.inferenceMode.value == 'tarkh') {
      // quanta_core läuft standardmäßig mit 2048 Kontext.
      limit = 6000;
    }
    if (content.length <= limit) return content;
    return '${content.substring(0, limit)}\n\n[File truncated to fit the model\'s context window]';
  }

  void clearFile() {
    selectedFileName.value = null;
    selectedFileContent.value = null;
    selectedFilePath.value = null;
    selectedFileType.value = null;
    selectedFileSize.value = 0;
  }

  Future<String> _prepareVisionImagePath({
    required Uint8List bytes,
    required String originalName,
    String? fallbackPath,
  }) async {
    final resized = await compute(_resizeVisionImageBytes, {'bytes': bytes});
    if (resized == null) {
      if (fallbackPath != null && fallbackPath.isNotEmpty) return fallbackPath;
      final tempDir = await getTemporaryDirectory();
      final failedDecodeFile = File(
        '${tempDir.path}/ai_chat_image_${DateTime.now().millisecondsSinceEpoch}_$originalName',
      );
      await failedDecodeFile.writeAsBytes(bytes, flush: false);
      return failedDecodeFile.path;
    }

    if (resized.length == bytes.length &&
        fallbackPath != null &&
        fallbackPath.isNotEmpty) {
      return fallbackPath;
    }

    final tempDir = await getTemporaryDirectory();
    final file = File(
      '${tempDir.path}/ai_chat_vision_${DateTime.now().millisecondsSinceEpoch}.jpg',
    );
    await file.writeAsBytes(resized, flush: false);
    return file.path;
  }

  // ─── Send Message ───────────────────────────────

  Future<void> generateBatch() async {
    if (batchPrompts.isEmpty || isLoading.value || isStreaming.value) return;

    // Copy the list to avoid concurrent modification issues
    final promptsToRun = List<String>.from(batchPrompts);
    batchPrompts.clear();
    lastBatchImagesBase64.clear();

    final generatedImagesBase64 = <String>[];
    _batchCancelled = false;

    for (final prompt in promptsToRun) {
      if (_batchCancelled) break;
      textController.text = prompt;
      // sendMessage() returns once this prompt's generation has finished.
      await sendMessage();
      if (_batchCancelled) break; // User tapped stop

      // Capture generated image
      final lastMsg = messages.lastOrNull;
      if (lastMsg != null &&
          lastMsg.role == 'assistant' &&
          lastMsg.imageBase64 != null) {
        generatedImagesBase64.add(lastMsg.imageBase64!);
      }

      // Add a small delay between generations to let UI breathe
      await Future.delayed(const Duration(milliseconds: 1000));
    }

    if (generatedImagesBase64.isNotEmpty) {
      lastBatchImagesBase64.value = generatedImagesBase64;
    }
  }

  Future<void> downloadLastBatch() async {
    if (lastBatchImagesBase64.isEmpty) return;
    try {
      final hasAccess = await Gal.hasAccess();
      if (!hasAccess) {
        final granted = await Gal.requestAccess();
        if (!granted) {
          showToast(
              'Permission Denied', 'Cannot save images without gallery access.',
              tone: ToastTone.error);
          return;
        }
      }
      for (final base64 in lastBatchImagesBase64) {
        await Gal.putImageBytes(base64Decode(base64));
      }
      showToast(
          'Success', 'Saved ${lastBatchImagesBase64.length} images to gallery.',
          tone: ToastTone.success);
      lastBatchImagesBase64.clear();
    } catch (e) {
      showToast('Error', 'Failed to save images: $e', tone: ToastTone.error);
    }
  }

  Future<void> sendMessage() async {
    if (isLoading.value || isStreaming.value) return;

    final text = textController.text.trim();
    final hasAttachment =
        selectedImagePath.value != null || selectedFileName.value != null;
    if (text.isEmpty && !hasAttachment) return;
    final fileName = selectedFileName.value;
    final fileContent = selectedFileContent.value;
    final filePath = selectedFilePath.value;
    final fileType = selectedFileType.value;
    final fileSize = selectedFileSize.value;
    final imagePath = selectedImagePath.value;
    final imageBase64 = selectedImageBase64.value;
    final visibleText =
        text.isEmpty ? _defaultAttachmentPrompt(fileType) : text;
    final effectiveText = (fileContent != null && fileContent.trim().isNotEmpty)
        ? '$visibleText\n\nAttached file: $fileName\n```text\n$fileContent\n```'
        : visibleText;

    // Create a session if none selected
    if (currentSessionId.value.isEmpty) {
      createNewChat();
    }

    // Mark busy before the first await (reading an attached image), so a
    // double tap can't pass the guard above twice and send duplicates.
    // Done after createNewChat(), which stops any in-flight generation.
    isLoading.value = true;
    final generationId = ++_generationSerial;
    final sessionId = currentSessionId.value;

    // Encode image to base64 if it's not already pre-encoded, so the message
    // saved in history contains the image bytes and is 100% stable.
    String? imgBase64 = imageBase64;
    if (imgBase64 == null && imagePath != null && !kIsWeb) {
      try {
        imgBase64 = base64Encode(await File(imagePath).readAsBytes());
      } catch (_) {}
    }

    if (generationId != _generationSerial ||
        currentSessionId.value != sessionId) {
      return;
    }

    // Add user message
    final userMsg = ChatMessage(
      id: _uuid.v4(),
      chatId: currentSessionId.value,
      role: 'user',
      content: effectiveText,
      imageBase64: imgBase64, // Always save the encoded base64 string
      imagePath: imagePath,
      fileName: fileName,
      fileContent: fileContent,
      filePath: filePath,
      fileType: fileType,
      fileSize: fileSize > 0 ? fileSize : null,
    );
    messages.add(userMsg);
    _hive.saveMessage(userMsg.id, userMsg.toMap());

    // Clear input preview UI state — but KEEP the physical file on disk
    // because the native inference engine needs to read it during generation.
    textController.clear();
    inputText.value = '';
    clearImage(deleteFile: false); // Reset visual fields, do NOT delete file!
    clearFile();
    _scrollToBottom(force: true);

    // Update session title (use first message as title)
    if (messages.where((m) => m.role == 'user').length == 1) {
      final title = visibleText.length > 40
          ? '${visibleText.substring(0, 40)}...'
          : visibleText;
      final session = sessions.firstWhere(
        (s) => s.id == currentSessionId.value,
      );
      final updated = session.copyWith(title: title, lastMessage: visibleText);
      _hive.saveSession(updated.id, updated.toMap());
      final idx = sessions.indexWhere((s) => s.id == updated.id);
      if (idx >= 0) sessions[idx] = updated;
    }

    // Start generating
    isLoading.value = true;
    isStreaming.value = true;
    streamingAttachmentType.value =
        (imagePath != null || fileType == 'audio') ? fileType : null;
    streamingResponse.value = '';
    _followStreaming = true;
    _scrollToBottom(force: true);

    try {
      DateTime? thoughtStartedAt;
      int? thoughtDurationSeconds;

      void trackThoughtTiming() {
        final parts = splitThoughtTags(streamingResponse.value);
        if (parts.hasThought && parts.isThinking && thoughtStartedAt == null) {
          thoughtStartedAt = DateTime.now();
        }
        if (parts.hasThought &&
            !parts.isThinking &&
            thoughtStartedAt != null &&
            thoughtDurationSeconds == null) {
          thoughtDurationSeconds =
              DateTime.now().difference(thoughtStartedAt!).inSeconds;
        }
      }

      final inferenceMode = _hive.getSetting(
            AppConstants.keyInferenceMode,
            defaultValue: 'local',
          ) ??
          'local';

      String rawResponse;

      // Build conversation history
      final history = messages
          .where((m) => m.role == 'user' || m.role == 'assistant')
          .map(
            (m) => {
              'role': m.role,
              'content': m.role == 'assistant'
                  ? splitThoughtTags(m.content).answer
                  : m.content,
            },
          )
          .toList();

      if (inferenceMode == 'local') {
        final localImage = Get.find<LocalImageService>();

        if (localImage.isModelLoaded.value) {
          // Local image generation
          final settings = Get.find<SettingsController>();
          final steps = _hive.getSetting<int>(
                AppConstants.keyImageSteps,
                defaultValue: AppConstants.defaultImageSteps,
              ) ??
              AppConstants.defaultImageSteps;
          final sizeSetting = settings.imageGenSize.value;
          final sizeLabel =
              sizeSetting == 0 ? 'Auto size' : '${sizeSetting}x$sizeSetting';
          final backendLabel = localImage.currentBackend.value == Backend.cpu
              ? 'CPU'
              : localImage.currentBackend.value.displayName
                  .split(' ')
                  .first
                  .toUpperCase();
          print('[ChatController] Starting image generation for: $text');
          rawResponse = await _runImageGeneration(
            generationId: generationId,
            modelName: localImage.loadedModelName.value,
            backendLabel: backendLabel,
            steps: steps,
            sizeLabel: sizeLabel,
            failureText: () {
              final reason = localImage.lastFailureReason;
              return reason != null
                  ? '⏳ $reason'
                  : '❌ Local image generation failed.';
            },
            generate: (onProgress) =>
                localImage.generateImage(prompt: text, onProgress: onProgress),
          );
        } else {
          final inference = Get.find<InferenceService>();

          // Mesh: when another device hosts the model (this device doesn't
          // have one loaded), the prompt is streamed there — every node can
          // send prompts like the master can.
          final mesh = Get.isRegistered<MeshClusterService>()
              ? Get.find<MeshClusterService>()
              : null;
          if (mesh != null &&
              mesh.clusterEnabled.value &&
              imagePath == null &&
              fileType != 'audio' &&
              mesh.chatTargetEndpoint != null) {
            rawResponse = await mesh.generateRemote(
              prompt: effectiveText,
              systemPrompt: _effectiveSystemPrompt,
              conversationHistory: history,
              maxTokens: Get.find<SettingsController>().maxTokens.value,
              onToken: (token) {
                // Ignore tokens from a generation the user already stopped.
                if (generationId != _generationSerial) return;
                streamingResponse.value += token;
                trackThoughtTiming();
                _scrollToBottom();
              },
            );
          } else {
            // LiteRT models can consume image/audio attachments. GGUF currently
            // returns a clear unsupported message from the inference layer.

            rawResponse = await inference.generate(
              prompt: effectiveText,
              systemPrompt: _effectiveSystemPrompt,
              conversationHistory: history,
              source: 'chat',
              imagePath: imagePath,
              audioPath: fileType == 'audio' ? filePath : null,
              stopSequences:
                  Get.find<SettingsController>().stopSequences.toList(),
              onToken: (token) {
                // Ignore tokens from a generation the user already stopped.
                if (generationId != _generationSerial) return;
                streamingResponse.value += token;
                trackThoughtTiming();
                _scrollToBottom();
              },
            );
          }
        }
      } else if (inferenceMode == 'tarkh') {
        if (imagePath != null || imgBase64 != null || fileType == 'audio') {
          throw StateError(
            'Tarkh does not support image or audio attachments in this app.',
          );
        }
        // Tarkh-Modell: läuft auf diesem Gerät oder auf einem Tarkh-Server
        // im LAN – in beiden Fällen über dieselbe OpenAI-kompatible API.
        final tarkh = TarkhEngine.shared;
        rawResponse = await tarkh.chat(
          prompt: effectiveText,
          systemPrompt: _effectiveSystemPrompt,
          history: history.take(history.length - 1).toList(),
          maxTokens: Get.find<SettingsController>().maxTokens.value,
          temperature: Get.find<SettingsController>().temperature.value,
          onToken: (token) {
            if (generationId != _generationSerial) return;
            streamingResponse.value += token;
            trackThoughtTiming();
            _scrollToBottom();
          },
        );
      } else if (inferenceMode == 'mesh') {
        // The user picked a model hosted by another mesh device.
        final mesh = Get.find<MeshClusterService>();
        final settings = Get.find<SettingsController>();
        if (imagePath != null || fileType == 'audio') {
          rawResponse =
              '⚠️ Attachments are not supported when chatting with a model '
              'on another device.';
        } else if (settings.meshModelIsImage.value) {
          // A Stable Diffusion model hosted elsewhere: generate the image
          // there and stream progress back, then show it like a local one.
          print('[ChatController] Starting mesh image generation for: $text');
          rawResponse = await _runImageGeneration(
            generationId: generationId,
            modelName: settings.meshModelName.value,
            backendLabel: 'Mesh',
            // The host decides steps/size; 0 keeps the meter indeterminate
            // until its first progress update arrives.
            steps: 0,
            sizeLabel: 'Host settings',
            generate: (onProgress) => mesh.generateImageRemoteTo(
              nodeId: settings.meshModelNodeId.value,
              modelName: settings.meshModelName.value,
              prompt: effectiveText,
              onProgress: onProgress,
            ),
          );
        } else {
          rawResponse = await mesh.generateRemoteTo(
            nodeId: settings.meshModelNodeId.value,
            systemMode: settings.meshModelIsSystem.value,
            modelName: settings.meshModelName.value,
            prompt: effectiveText,
            systemPrompt: _effectiveSystemPrompt,
            conversationHistory: history,
            maxTokens: settings.maxTokens.value,
            onToken: (token) {
              if (generationId != _generationSerial) return;
              streamingResponse.value += token;
              trackThoughtTiming();
              _scrollToBottom();
            },
          );
        }
      } else if (inferenceMode == 'system') {
        final systemAi = Get.find<SystemAiService>();
        final systemAiNotifications = Get.find<SystemAiNotificationService>();
        final generatedAt = DateTime.now();
        systemAiNotifications.start(engineName: systemAi.platformEngineName);
        rawResponse = await systemAi.generate(
          prompt: effectiveText,
          systemPrompt: _effectiveSystemPrompt,
          conversationHistory: history.take(history.length - 1).toList(),
          maxTokens: Get.find<SettingsController>().maxTokens.value,
          temperature: Get.find<SettingsController>().temperature.value,
          onToken: (token) {
            if (generationId != _generationSerial) return;
            // Keep the live notification in sync with the streamed answer.
            final elapsedSeconds =
                DateTime.now().difference(generatedAt).inSeconds;
            systemAiNotifications.update(
              body:
                  'Generating… ${(streamingResponse.value.length / 4).round()} tokens · ${elapsedSeconds}s',
            );
            streamingResponse.value += token;
            trackThoughtTiming();
            _scrollToBottom();
          },
        );
        if (generationId == _generationSerial) {
          if (rawResponse.startsWith('ERROR:')) {
            systemAiNotifications.failed(reason: rawResponse);
          } else if (rawResponse.trim().isNotEmpty) {
            systemAiNotifications.complete();
          }
        }
      } else if (inferenceMode == 't3code') {
        final t3 = Get.find<T3AgentService>();
        rawResponse = await t3.sendMessage(
          text: effectiveText,
          onToken: (token) {
            if (generationId != _generationSerial) return;
            streamingResponse.value += token;
            trackThoughtTiming();
            _scrollToBottom();
          },
        );
      } else if (inferenceMode == 'agentmesh') {
        final mesh = Get.find<AgentMeshService>();
        var agentName = mesh.activeAgentName.value ?? '';
        if (agentName.isEmpty) {
          final agents = await mesh.list();
          if (agents.isEmpty) {
            throw StateError(
              'Agent Mesh: No agents found. Add a host in Settings > Agent Mesh.',
            );
          }
          agentName = agents.first.name.isNotEmpty
              ? agents.first.name
              : agents.first.id;
          await mesh.setActiveAgent(agentName);
        }
        await mesh.send(agentName, effectiveText);
        rawResponse = await mesh.capture(agentName);
      } else {
        final cloud = Get.find<CloudService>();
        final apiMessages = [
          {'role': 'system', 'content': _effectiveSystemPrompt},
          ...history,
        ];
        rawResponse = await cloud.sendMessage(
          messages: apiMessages,
          imageBase64: imgBase64, // already encoded before clearImage()
          temperature: Get.find<SettingsController>().temperature.value,
          maxTokens: Get.find<SettingsController>().maxTokens.value,
          onToken: (token) {
            if (generationId != _generationSerial) return;
            streamingResponse.value += token;
            trackThoughtTiming();
            _scrollToBottom();
          },
        );
      }

      if (thoughtStartedAt != null && thoughtDurationSeconds == null) {
        thoughtDurationSeconds =
            DateTime.now().difference(thoughtStartedAt!).inSeconds;
      }

      if (generationId != _generationSerial) return;

      // Stop streaming UI
      final tps = inferenceMode == 'local'
          ? Get.find<InferenceService>().tokensPerSecond.value
          : inferenceMode == 'tarkh'
              ? TarkhEngine.lastTokensPerSecond.value
              : null;
      isStreaming.value = false;
      streamingAttachmentType.value = null;
      streamingResponse.value = '';
      imageGenStep.value = 0;
      imageGenTotal.value = 0;
      imageGenDecoding.value = false;

      String? outImageBase64;
      if (rawResponse.startsWith('[IMAGE_BASE64]')) {
        outImageBase64 = rawResponse.substring('[IMAGE_BASE64]'.length);
        rawResponse = 'Here is your generated image:';
      }

      // Calculate total generation time for image gen
      final genDurationMs = imageGenStartTime.value != null
          ? DateTime.now().difference(imageGenStartTime.value!).inMilliseconds
          : null;

      // Display response directly (no command processing)
      final aiMsg = ChatMessage(
        id: _uuid.v4(),
        chatId: currentSessionId.value,
        role: 'assistant',
        content: rawResponse,
        imageBase64: outImageBase64,
        tokensPerSec: tps,
        thoughtDurationSeconds: thoughtDurationSeconds,
        imageGenDurationMs: genDurationMs,
      );
      messages.add(aiMsg);
      _hive.saveMessage(aiMsg.id, aiMsg.toMap());
      imageGenStartTime.value = null;

      // Update session
      final session = sessions.firstWhereOrNull(
        (s) => s.id == currentSessionId.value,
      );
      if (session != null) {
        final updated = session.copyWith(lastMessage: aiMsg.content);
        _hive.saveSession(updated.id, updated.toMap());
        final idx = sessions.indexWhere((s) => s.id == updated.id);
        if (idx >= 0) sessions[idx] = updated;
      }
    } catch (e) {
      if (generationId != _generationSerial) return;
      isStreaming.value = false;
      streamingAttachmentType.value = null;
      streamingResponse.value = '';
      imageGenStep.value = 0;
      imageGenTotal.value = 0;
      imageGenDecoding.value = false;
      if (imageGenStartTime.value != null) {
        await Get.find<ImageGenerationNotificationService>().failed();
      }
      imageGenStartTime.value = null;
      Get.find<AppLogService>().error('Chat response failed', details: e);
      final errorMsg = ChatMessage(
        id: _uuid.v4(),
        chatId: currentSessionId.value,
        role: 'assistant',
        content: '❌ Error: $e',
      );
      messages.add(errorMsg);
      _hive.saveMessage(errorMsg.id, errorMsg.toMap());
    }

    if (generationId == _generationSerial) {
      isLoading.value = false;
      _scrollToBottom();
    }
  }

  /// Drops the last answer (and any error turns after the last prompt) and
  /// generates it again from the same user message.
  Future<void> regenerateLast() async {
    if (isLoading.value || isStreaming.value) return;
    final lastUser = messages.lastIndexWhere((m) => m.role == 'user');
    if (lastUser < 0) return;
    // Nothing to regenerate when no answer followed the last prompt.
    if (!messages.skip(lastUser + 1).any((m) => m.role == 'assistant')) return;

    final userMsg = messages[lastUser];
    // Remove the prompt and every reply after it; sendMessage() re-adds the
    // prompt, so the model sees exactly the same history as before.
    while (messages.length > lastUser) {
      final removed = messages.removeLast();
      await _hive.deleteMessage(removed.id);
    }

    // Restore the composer from the removed prompt. The saved content already
    // includes an attached file's text, so only the text and the image are put
    // back (restoring the file too would inline it twice).
    textController.text = userMsg.content;
    inputText.value = userMsg.content;
    if (userMsg.imageBase64 != null || userMsg.imagePath != null) {
      selectedImagePath.value = userMsg.imagePath;
      selectedImageBase64.value = userMsg.imageBase64;
    }
    await sendMessage();
  }

  /// Runs one image generation (local or on a mesh device) with the shared
  /// progress meter and system notification. Returns the assistant response:
  /// `[IMAGE_BASE64]…` on success, a readable failure text otherwise.
  Future<String> _runImageGeneration({
    required int generationId,
    required String modelName,
    required String backendLabel,
    required int steps,
    required String sizeLabel,
    required Future<Uint8List?> Function(void Function(int, int)) generate,
    String Function()? failureText,
  }) async {
    final imageNotifications = Get.find<ImageGenerationNotificationService>();
    imageGenStep.value = 0;
    imageGenTotal.value = steps;
    imageGenEstimatedSecs.value = 0;
    imageGenStartTime.value = DateTime.now();
    imageGenDecoding.value = false;
    await imageNotifications.start(
      modelName: modelName,
      backend: backendLabel,
      steps: steps,
      sizeLabel: sizeLabel,
    );
    Uint8List? pngBytes;
    try {
      pngBytes = await generate((step, total) {
        if (generationId != _generationSerial) return;
        print('[ChatController] Progress callback: step=$step, total=$total');
        imageGenStep.value = step;
        imageGenTotal.value = total;
        if (step >= total && total > 0) {
          imageGenDecoding.value = true;
          print('[ChatController] Sampling complete, VAE decode in progress');
          imageNotifications.decoding();
        }
        if (step > 0 && total > 0 && step < total) {
          final start = imageGenStartTime.value;
          if (start != null) {
            final elapsed = DateTime.now().difference(start).inMilliseconds;
            final avgMsPerStep = elapsed / step;
            final remainingSteps = total - step;
            imageGenEstimatedSecs.value =
                (avgMsPerStep * remainingSteps / 1000).ceil();
          }
        }
        imageNotifications.update(
          step: step,
          total: total,
          etaSeconds: imageGenEstimatedSecs.value,
          elapsedSeconds: imageGenStartTime.value == null
              ? 0
              : DateTime.now().difference(imageGenStartTime.value!).inSeconds,
        );
        _scrollToBottom();
      });
    } catch (e) {
      if (generationId == _generationSerial) await imageNotifications.failed();
      rethrow;
    }
    // Calculate total generation time
    final genDurationMs = imageGenStartTime.value != null
        ? DateTime.now().difference(imageGenStartTime.value!).inMilliseconds
        : null;
    print(
        '[ChatController] image generation returned, bytes=${pngBytes?.length}, duration=${genDurationMs}ms');

    // A stopped job must not post a completed/failed notification.
    if (generationId != _generationSerial) return '';
    if (pngBytes != null) {
      await imageNotifications.complete(durationMs: genDurationMs ?? 0);
      return '[IMAGE_BASE64]${base64Encode(pngBytes)}';
    }
    await imageNotifications.failed();
    return failureText?.call() ?? '❌ Image generation failed.';
  }

  void stopGenerating() {
    if (!isLoading.value && !isStreaming.value) return;
    final partialResponse = streamingResponse.value.trim();
    if (partialResponse.isNotEmpty) {
      final tps = Get.find<InferenceService>().tokensPerSecond.value;
      _saveAssistantMessage(
        content: partialResponse,
        tokensPerSec: tps > 0 ? tps : null,
      );
    }
    _generationSerial++;
    isLoading.value = false;
    isStreaming.value = false;
    streamingAttachmentType.value = null;
    streamingResponse.value = '';
    Get.find<ImageGenerationNotificationService>().cancel();
    imageGenStep.value = 0;
    imageGenTotal.value = 0;
    imageGenEstimatedSecs.value = 0;
    imageGenStartTime.value = null;
    imageGenDecoding.value = false;
    _batchCancelled = true;
    unawaited(Get.find<InferenceService>().stopGeneration());
    Get.find<LocalImageService>().cancelGeneration();
    Get.find<CloudService>().cancel();
    TarkhEngine.shared.cancel();
    unawaited(Get.find<SystemAiService>().cancel());
    unawaited(Get.find<SystemAiNotificationService>().cancel());
  }

  void _saveAssistantMessage({
    required String content,
    String? imageBase64,
    double? tokensPerSec,
    int? thoughtDurationSeconds,
  }) {
    final aiMsg = ChatMessage(
      id: _uuid.v4(),
      chatId: currentSessionId.value,
      role: 'assistant',
      content: content,
      imageBase64: imageBase64,
      tokensPerSec: tokensPerSec,
      thoughtDurationSeconds: thoughtDurationSeconds,
    );
    messages.add(aiMsg);
    _hive.saveMessage(aiMsg.id, aiMsg.toMap());

    final session =
        sessions.firstWhereOrNull((s) => s.id == currentSessionId.value);
    if (session != null) {
      final updated = session.copyWith(lastMessage: aiMsg.content);
      _hive.saveSession(updated.id, updated.toMap());
      final idx = sessions.indexWhere((s) => s.id == updated.id);
      if (idx >= 0) sessions[idx] = updated;
    }
  }

  void _handleUserScroll() {
    if (!scrollController.hasClients) return;
    final position = scrollController.position;
    final distanceFromBottom = position.maxScrollExtent - position.pixels;
    if (!isStreaming.value) {
      _followStreaming = distanceFromBottom <= 180;
    } else if (distanceFromBottom <= 48) {
      _followStreaming = true;
    }
  }

  void pauseStreamingFollow() {
    if (isStreaming.value) {
      _followStreaming = false;
    }
  }

  void resumeStreamingFollowIfNearBottom() {
    if (!scrollController.hasClients) return;
    final position = scrollController.position;
    final distanceFromBottom = position.maxScrollExtent - position.pixels;
    if (distanceFromBottom <= 48) {
      _followStreaming = true;
    }
  }

  void _scrollToBottom({bool force = false}) {
    if (!force && isStreaming.value && !_followStreaming) return;
    if (_scrollTimer?.isActive == true) return;

    _scrollTimer = Timer(const Duration(milliseconds: 80), () {
      if (!scrollController.hasClients) return;
      if (!force && isStreaming.value && !_followStreaming) return;
      final target = scrollController.position.maxScrollExtent;
      if ((target - scrollController.position.pixels).abs() < 8) return;
      scrollController.animateTo(
        target,
        duration: const Duration(milliseconds: 110),
        curve: Curves.easeOutCubic,
      );
    });
  }

  String get _effectiveSystemPrompt {
    final settings = Get.find<SettingsController>();
    final inference = Get.find<InferenceService>();
    final mode = settings.inferenceMode.value;
    final modelName = mode == 'local'
        ? inference.loadedModelName.value
        : mode == 'tarkh'
            ? (TarkhEngine.loadedModelName.value.isNotEmpty
                ? TarkhEngine.loadedModelName.value
                : 'Tarkh')
            : mode == 'system'
                ? Get.find<SystemAiService>().platformEngineName
                : settings.selectedCloudModelName;
    final base = settings.effectiveSystemPromptForModel(modelName);

    String workspaceBlock = '';
    final workspace = activeWorkspace;
    if (workspace != null && Get.isRegistered<WorkspaceService>()) {
      workspaceBlock = _fitToContext(
        Get.find<WorkspaceService>().contextBlock(workspace),
      );
    }

    return [
      base,
      if (workspaceBlock.isNotEmpty) workspaceBlock,
      AppConstants.artifactToolPrompt,
    ].join('\n\n');
  }

  String _attachmentTypeForExtension(String extension) {
    const imageExtensions = {'png', 'jpg', 'jpeg', 'webp', 'gif', 'heic'};
    const audioExtensions = {'mp3', 'm4a', 'wav', 'aac', 'ogg', 'flac'};
    const textExtensions = {
      'txt',
      'md',
      'json',
      'csv',
      'log',
      'yaml',
      'yml',
      'xml',
      'dart',
      'kt',
      'java',
      'js',
      'ts',
      'py',
    };
    if (imageExtensions.contains(extension)) return 'image';
    if (audioExtensions.contains(extension)) return 'audio';
    if (extension == 'pdf') return 'pdf';
    if (extension == 'docx') return 'docx';
    if (textExtensions.contains(extension)) return 'text';
    return 'file';
  }

  String _defaultAttachmentPrompt(String? fileType) {
    switch (fileType) {
      case 'image':
        return 'Describe this image.';
      case 'pdf':
        return 'Summarize this PDF.';
      case 'docx':
        return 'Summarize this document.';
      case 'audio':
        return 'Transcribe or analyze this audio.';
      case 'text':
        return 'Review this file.';
      default:
        return 'Review this attachment.';
    }
  }
}
