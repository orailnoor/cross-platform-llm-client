import 'dart:convert';

/// Who authored a message.
enum ChatRole {
  system,
  user,
  assistant;

  static ChatRole fromWire(String value) => switch (value) {
        'system' => ChatRole.system,
        'assistant' => ChatRole.assistant,
        _ => ChatRole.user,
      };

  String get wireName => name;
}

/// One piece of a message. PrivateLM understands text, images and audio.
sealed class MessagePart {
  const MessagePart();

  Map<String, dynamic> toJson();
}

/// Plain text.
class TextPart extends MessagePart {
  const TextPart(this.text);

  final String text;

  @override
  Map<String, dynamic> toJson() => {'type': 'text', 'text': text};
}

/// An image, as a base64 data URL (`data:image/png;base64,...`).
class ImagePart extends MessagePart {
  const ImagePart(this.dataUrl);

  /// Encodes raw [bytes] with [mimeType] into a data URL.
  factory ImagePart.bytes(String mimeType, List<int> bytes) =>
      ImagePart('data:$mimeType;base64,${base64Encode(bytes)}');

  final String dataUrl;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'image_url',
        'image_url': {'url': dataUrl},
      };
}

/// Audio input, as a base64 data URL (`data:audio/wav;base64,...`).
///
/// Audio is only supported by the LiteRT runtime in the app.
class AudioPart extends MessagePart {
  const AudioPart(this.dataUrl);

  factory AudioPart.bytes(String mimeType, List<int> bytes) =>
      AudioPart('data:$mimeType;base64,${base64Encode(bytes)}');

  final String dataUrl;

  @override
  Map<String, dynamic> toJson() => {
        'type': 'input_audio',
        'input_audio': {'data': dataUrl},
      };
}

/// A chat message with text and optional image/audio parts.
class ChatMessage {
  ChatMessage(this.role, List<MessagePart> parts)
      : parts = List.unmodifiable(parts);

  ChatMessage.text(this.role, String text)
      : parts = List.unmodifiable([TextPart(text)]);

  factory ChatMessage.system(String text) =>
      ChatMessage.text(ChatRole.system, text);
  factory ChatMessage.user(String text) =>
      ChatMessage.text(ChatRole.user, text);
  factory ChatMessage.assistant(String text) =>
      ChatMessage.text(ChatRole.assistant, text);

  final ChatRole role;
  final List<MessagePart> parts;

  /// Concatenated text of all text parts.
  String get text =>
      parts.whereType<TextPart>().map((part) => part.text).join();

  Object toContentJson() {
    if (parts.length == 1 && parts.first is TextPart) {
      return (parts.first as TextPart).text;
    }
    return parts.map((part) => part.toJson()).toList(growable: false);
  }

  Map<String, dynamic> toJson() => {
        'role': role.wireName,
        'content': toContentJson(),
      };
}

/// A model the server can answer with.
class ChatModel {
  const ChatModel({
    required this.id,
    this.ownedBy = 'local',
    this.created,
  });

  factory ChatModel.fromJson(Map<String, dynamic> json) => ChatModel(
        id: '${json['id'] ?? ''}',
        ownedBy: '${json['owned_by'] ?? 'local'}',
        created: (json['created'] as num?)?.toInt(),
      );

  final String id;
  final String ownedBy;
  final int? created;

  @override
  String toString() => 'ChatModel($id)';
}

/// What the running server can do right now.
class ServerCapabilities {
  const ServerCapabilities({
    required this.server,
    required this.running,
    this.model,
    this.runtime,
    this.capabilities = const {},
  });

  factory ServerCapabilities.fromJson(Map<String, dynamic> json) {
    final raw = json['capabilities'];
    return ServerCapabilities(
      server: '${json['server'] ?? 'PrivateLM'}',
      running: json['running'] == true,
      model: json['model'] as String?,
      runtime: json['runtime'] as String?,
      capabilities: raw is Map
          ? {
              for (final entry in raw.entries)
                '${entry.key}': entry.value == true,
            }
          : const {},
    );
  }

  final String server;
  final bool running;
  final String? model;
  final String? runtime;
  final Map<String, bool> capabilities;

  bool _has(String key) => capabilities[key] ?? false;

  bool get supportsText => _has('text');
  bool get supportsVision => _has('image');
  bool get supportsAudio => _has('audio');
  bool get supportsStreaming => _has('streaming');
  bool get supportsGguf => _has('gguf');
  bool get supportsLiteRt => runtime == 'litert';
}

/// Token accounting, when the server reports it.
class ChatUsage {
  const ChatUsage({
    this.promptTokens = 0,
    this.completionTokens = 0,
    this.totalTokens = 0,
  });

  factory ChatUsage.fromJson(Map<String, dynamic> json) => ChatUsage(
        promptTokens: (json['prompt_tokens'] as num?)?.toInt() ?? 0,
        completionTokens: (json['completion_tokens'] as num?)?.toInt() ?? 0,
        totalTokens: (json['total_tokens'] as num?)?.toInt() ?? 0,
      );

  final int promptTokens;
  final int completionTokens;
  final int totalTokens;
}

/// A finished chat answer.
class ChatCompletion {
  const ChatCompletion({
    required this.id,
    required this.model,
    required this.text,
    this.created,
    this.finishReason,
    this.usage,
  });

  final String id;
  final String model;
  final String text;
  final int? created;
  final String? finishReason;
  final ChatUsage? usage;

  @override
  String toString() => 'ChatCompletion($model: $text)';
}

/// One streamed piece of an answer.
class ChatDelta {
  const ChatDelta({
    required this.text,
    this.id,
    this.model,
    this.finishReason,
  });

  final String text;
  final String? id;
  final String? model;
  final String? finishReason;

  bool get isDone => finishReason != null;

  @override
  String toString() => 'ChatDelta($text)';
}
