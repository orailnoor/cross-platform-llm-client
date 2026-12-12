import 'client.dart';
import 'models.dart';

/// A chat request in provider-neutral form.
class ChatRequest {
  const ChatRequest({
    required this.messages,
    this.model,
    this.maxTokens,
    this.stop = const [],
    this.temperature,
  });

  final List<ChatMessage> messages;
  final String? model;
  final int? maxTokens;
  final List<String> stop;
  final double? temperature;
}

/// The interface your app's chat UI can code against.
///
/// Implement it for any backend (a cloud API, another local runtime, …) and
/// use [PrivateLmChatProvider] to route through PrivateLM.
abstract interface class ChatProvider {
  /// Stable identifier, e.g. `privatelm`.
  String get id;

  /// Human-readable name for a model picker.
  String get displayName;

  /// Models this provider can currently answer with.
  Future<List<ChatModel>> listModels();

  /// Streams an answer token by token.
  Stream<ChatDelta> streamChat(ChatRequest request);

  /// Returns the complete answer in one call.
  Future<ChatCompletion> completeChat(ChatRequest request);
}

/// [ChatProvider] backed by a running PrivateLM instance.
class PrivateLmChatProvider implements ChatProvider {
  PrivateLmChatProvider({
    PrivateLmClient? client,
    this.displayName = 'PrivateLM',
  }) : _client = client ?? PrivateLmClient();

  final PrivateLmClient _client;

  @override
  final String displayName;

  @override
  String get id => 'privatelm';

  /// The underlying client, e.g. to call [PrivateLmClient.capabilities].
  PrivateLmClient get client => _client;

  @override
  Future<List<ChatModel>> listModels() => _client.models();

  @override
  Stream<ChatDelta> streamChat(ChatRequest request) => _client.chatStream(
        request.messages,
        model: request.model,
        maxTokens: request.maxTokens,
        stop: request.stop,
        temperature: request.temperature,
      );

  @override
  Future<ChatCompletion> completeChat(ChatRequest request) => _client.chat(
        request.messages,
        model: request.model,
        maxTokens: request.maxTokens,
        stop: request.stop,
        temperature: request.temperature,
      );

  void close() => _client.close();
}
