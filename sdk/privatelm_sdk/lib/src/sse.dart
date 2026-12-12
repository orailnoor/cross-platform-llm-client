import 'dart:convert';

/// Splits a byte stream into server-sent-event lines.
///
/// Works across chunk boundaries and multi-byte UTF-8 characters.
Stream<String> sseLines(Stream<List<int>> bytes) async* {
  final pending = StringBuffer();
  await for (final text in bytes.transform(utf8.decoder)) {
    pending.write(text);
    var content = pending.toString();
    var newline = content.indexOf('\n');
    while (newline >= 0) {
      var line = content.substring(0, newline);
      content = content.substring(newline + 1);
      if (line.endsWith('\r')) line = line.substring(0, line.length - 1);
      yield line;
      newline = content.indexOf('\n');
    }
    pending
      ..clear()
      ..write(content);
  }
  final rest = pending.toString();
  if (rest.isNotEmpty) yield rest;
}
