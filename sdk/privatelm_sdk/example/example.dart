import 'dart:io';

import 'package:privatelm_sdk/privatelm_sdk.dart';

/// Minimal CLI chat against a running PrivateLM server.
///
/// Usage (from sdk/privatelm_sdk):
///   dart run example/example.dart [http://127.0.0.1:8080]
Future<void> main(List<String> args) async {
  final baseUrl = args.isNotEmpty ? args.first : 'http://127.0.0.1:8080';
  final client = PrivateLmClient(
    config: PrivateLmConfig(
      baseUrl: baseUrl,
      apiKey: Platform.environment['PRIVATELM_API_KEY'],
    ),
  );

  try {
    if (!await client.health()) {
      stderr.writeln('No healthy PrivateLM server at $baseUrl');
      exitCode = 1;
      return;
    }

    final capabilities = await client.capabilities();
    stdout.writeln(
      'Connected to ${capabilities.server} · '
      'model: ${capabilities.model ?? 'none'} · '
      'runtime: ${capabilities.runtime ?? 'unknown'}',
    );

    while (true) {
      stdout.write('\nYou: ');
      final input = stdin.readLineSync();
      if (input == null || input.trim().isEmpty) return;

      stdout.write('Assistant: ');
      await for (final text in client.chatTextStream([
        ChatMessage.user(input),
      ])) {
        stdout.write(text);
      }
      stdout.writeln();
    }
  } on PrivateLmException catch (error) {
    stderr.writeln(error);
    exitCode = 1;
  } finally {
    client.close();
  }
}
