import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/mesh/mesh_chat_stream.dart';

void main() {
  test('uses the final completion without repeating streamed tokens', () async {
    final tokens = <String>[];
    final result = await collectMeshChatStream(
      Stream.fromIterable(
          ['{"t":"hello "}', '{"done":true,"text":"hello world"}']),
      onToken: tokens.add,
    );
    expect(result, 'hello world');
    expect(tokens, ['hello ', 'world']);
  });

  test('accepts a final-only response and an explicit empty completion',
      () async {
    expect(
      await collectMeshChatStream(Stream.value('{"done":true,"text":"done"}')),
      'done',
    );
    expect(
      await collectMeshChatStream(Stream.value('{"done":true,"text":""}')),
      '',
    );
  });

  test('a truncated response is not a successful completion', () async {
    final tokens = <String>[];
    await expectLater(
      collectMeshChatStream(Stream.value('{"t":"partial"}'),
          onToken: tokens.add),
      throwsStateError,
    );
    expect(tokens, ['partial']);
  });

  test('remote errors and malformed events cannot masquerade as answers',
      () async {
    await expectLater(
      collectMeshChatStream(Stream.fromIterable([
        '{"t":"partial"}',
        '{"error":"engine failed"}',
        '{"done":true,"text":"ignored"}',
      ])),
      throwsStateError,
    );
    await expectLater(
      collectMeshChatStream(Stream.value('{"t":123}')),
      throwsFormatException,
    );
  });
}
