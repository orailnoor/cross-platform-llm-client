# PrivateLM SDK

Use **PrivateLM** as a chat provider in other Dart and Flutter apps. The app
runs an OpenAI-compatible API on your device; this package wraps it with
typed models, streaming, multimodal input and a provider interface.

Pure Dart, one dependency (`http`). Works on Android, iOS, Linux, macOS,
Windows and in the browser (subject to CORS when connecting cross-origin).

## Setup in the app

1. Open PrivateLM and load a local model.
2. Go to **Server** and tap **Start server** (default port `8080`).
3. For other devices, enable **Allow network access** and set an **API key**.

The Server screen shows the base URL, e.g. `http://192.168.1.42:8080`.

## Install

```yaml
dependencies:
  privatelm_sdk:
    path: ../free_localai/sdk/privatelm_sdk
```

## Quick start

```dart
import 'package:privatelm_sdk/privatelm_sdk.dart';

final client = PrivateLmClient(
  config: PrivateLmConfig(
    baseUrl: 'http://127.0.0.1:8080',
    apiKey: 'optional-key',
  ),
);

final reply = await client.chatText([
  ChatMessage.system('Answer in one short sentence.'),
  ChatMessage.user('What is a local LLM?'),
]);
print(reply);

client.close();
```

## Streaming

```dart
await for (final text in client.chatTextStream([
  ChatMessage.user('Write a haiku about offline AI.'),
])) {
  stdout.write(text);
}
```

`chatStream` yields `ChatDelta`s with text, model, id and `finishReason`.

## Discovery

```dart
if (await client.health()) {
  final models = await client.models();       // loaded model, if any
  final caps = await client.capabilities();   // text, image, audio, streaming
  print('${caps.model} · vision: ${caps.supportsVision}');
}
```

## Multimodal input

```dart
final message = ChatMessage(ChatRole.user, [
  const TextPart('Describe this image.'),
  ImagePart.bytes('image/png', pngBytes),
]);

final answer = await client.chatText([message]);
```

Audio (`AudioPart`) is supported by the LiteRT runtime in the app. Check
`caps.supportsVision` / `caps.supportsAudio` first.

## Provider abstraction

`ChatProvider` is the integration point for your UI. Code against it and
swap backends without touching the UI:

```dart
final ChatProvider provider = PrivateLmChatProvider();

final models = await provider.listModels();
await for (final delta in provider.streamChat(ChatRequest(
  messages: [ChatMessage.user('Hi')],
  maxTokens: 256,
))) {
  stdout.write(delta.text);
}
```

Implement `ChatProvider` yourself to add cloud or other local backends.

## Errors

```dart
try {
  await client.chatText([ChatMessage.user('Hi')]);
} on PrivateLmApiException catch (e) {
  if (e.isUnauthorized) { /* wrong/missing API key */ }
  if (e.isBusy) { /* model is generating; retry later */ }
} on PrivateLmConnectionException {
  // server stopped, wrong URL or offline
}
```

## API surface

| Type | Purpose |
| --- | --- |
| `PrivateLmClient` | health, models, capabilities, chat, completions, streaming |
| `PrivateLmConfig` | base URL, API key, timeouts |
| `ChatMessage` / `TextPart` / `ImagePart` / `AudioPart` | typed messages |
| `ChatProvider` / `PrivateLmChatProvider` | backend-neutral provider interface |
| `ChatCompletion` / `ChatDelta` / `ChatUsage` | responses |
| `ServerCapabilities` / `ChatModel` | discovery |
| `PrivateLmApiException` / `PrivateLmConnectionException` | errors |

## How it works

The SDK talks to the same endpoints the app's bundled web client and the
OpenAI SDK use:

- `GET /health`
- `GET /v1/models`
- `GET /v1/server/capabilities`
- `POST /v1/chat/completions` (JSON or SSE)
- `POST /v1/completions` (JSON or SSE)

Because the server is OpenAI-compatible, any OpenAI client works too; this
SDK just gives Dart apps a typed, provider-shaped wrapper.
