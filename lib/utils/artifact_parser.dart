/// Splits an assistant reply into plain markdown and renderable artifacts.
///
/// An artifact is a fenced code block tagged `html`, `svg` or `js` (the
/// languages the in-chat sandbox can execute). Every other fence stays in the
/// markdown text untouched.
class Artifact {
  final String language;
  final String code;

  const Artifact({required this.language, required this.code});
}

class MessageSegment {
  final String? text;
  final Artifact? artifact;

  const MessageSegment.text(this.text) : artifact = null;
  const MessageSegment.artifact(this.artifact) : text = null;
}

const Set<String> artifactLanguages = {'html', 'svg', 'js', 'javascript'};

String normalizeArtifactLanguage(String language) {
  final lang = language.toLowerCase();
  return lang == 'javascript' ? 'js' : lang;
}

List<MessageSegment> splitArtifacts(String source) {
  final lines = source.split('\n');
  final segments = <MessageSegment>[];
  final text = StringBuffer();

  void flushText() {
    final value = text.toString();
    if (value.trim().isNotEmpty) segments.add(MessageSegment.text(value));
    text.clear();
  }

  var i = 0;
  while (i < lines.length) {
    final open = _openingFence(lines[i]);
    if (open != null &&
        artifactLanguages.contains(open.language.toLowerCase())) {
      var end = i + 1;
      while (end < lines.length && !_isClosingFence(lines[end], open.fence)) {
        end++;
      }
      if (end < lines.length) {
        final code = lines.sublist(i + 1, end).join('\n');
        if (code.trim().isNotEmpty) {
          flushText();
          segments.add(MessageSegment.artifact(Artifact(
            language: normalizeArtifactLanguage(open.language),
            code: code,
          )));
          i = end + 1;
          continue;
        }
      }
    }
    text.writeln(lines[i]);
    i++;
  }
  flushText();
  return segments;
}

bool hasArtifacts(String source) =>
    splitArtifacts(source).any((segment) => segment.artifact != null);

class _Fence {
  final String fence;
  final String language;
  const _Fence(this.fence, this.language);
}

final _openFence = RegExp(r'^ {0,3}(`{3,}|~{3,})\s*([\w+#.-]*)\s*$');

_Fence? _openingFence(String line) {
  final match = _openFence.firstMatch(line);
  if (match == null) return null;
  return _Fence(match.group(1)!, match.group(2) ?? '');
}

bool _isClosingFence(String line, String fence) {
  final trimmed = line.trimRight();
  if (trimmed.isEmpty) return false;
  final ch = fence[0];
  var run = 0;
  while (run < trimmed.length && trimmed[run] == ch) {
    run++;
  }
  return run >= fence.length && trimmed.substring(run).trim().isEmpty;
}
