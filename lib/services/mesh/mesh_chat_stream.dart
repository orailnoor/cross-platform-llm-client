import 'dart:convert';

/// Collect the mesh's newline-delimited chat protocol. A disconnected peer
/// must never look like a successfully completed answer, even if it already
/// sent some tokens. Blank lines and unknown metadata are ignored, but an
/// explicit terminal event is required.
Future<String> collectMeshChatStream(
  Stream<String> lines, {
  void Function(String token)? onToken,
}) async {
  final output = StringBuffer();

  void append(String token) {
    if (token.isEmpty) return;
    output.write(token);
    onToken?.call(token);
  }

  await for (final line in lines) {
    if (line.trim().isEmpty) continue;
    final value = jsonDecode(line);
    if (value is! Map) {
      throw const FormatException('Mesh chat event must be an object');
    }
    final error = value['error'];
    if (error != null) {
      throw StateError('Mesh model reported an error: $error');
    }
    final token = value['t'];
    if (token != null) {
      if (token is! String) {
        throw const FormatException('Invalid mesh chat token');
      }
      append(token);
    }
    if (value['done'] == true) {
      final result = value['text'];
      if (result != null && result is! String) {
        throw const FormatException('Invalid mesh chat completion');
      }
      if (result is String) {
        // Some backends return all of their output only in the terminal
        // response, or have a final tail not sent via the token callback.
        // Never replay the tokens a caller already saw.
        final emitted = output.toString();
        if (result.startsWith(emitted)) {
          append(result.substring(emitted.length));
        }
      }
      return output.toString();
    }
  }
  throw StateError('Mesh chat disconnected before completion');
}
