import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/utils/artifact_parser.dart';

void main() {
  test('plain markdown stays one text segment', () {
    const source = 'Hello **world**.\n\nNo code here.';
    final segments = splitArtifacts(source);
    expect(segments, hasLength(1));
    expect(segments.single.artifact, isNull);
    expect(segments.single.text, contains('Hello **world**'));
  });

  test('html fence becomes an artifact', () {
    const source = 'Here you go:\n\n```html\n<canvas id="c"></canvas>\n'
        '<script>draw()</script>\n```\n\nEnjoy.';
    final segments = splitArtifacts(source);
    expect(segments.where((s) => s.artifact != null), hasLength(1));
    final artifact =
        segments.firstWhere((s) => s.artifact != null).artifact!;
    expect(artifact.language, 'html');
    expect(artifact.code, contains('<canvas id="c">'));
    expect(segments.first.text, contains('Here you go'));
    expect(segments.last.text, contains('Enjoy'));
  });

  test('javascript is normalized to js', () {
    const source = '```javascript\nconst x = 1;\n```';
    final artifact = splitArtifacts(source).single.artifact!;
    expect(artifact.language, 'js');
    expect(artifact.code, 'const x = 1;');
  });

  test('non-artifact fences stay in the text', () {
    const source = '```dart\nvoid main() {}\n```';
    final segments = splitArtifacts(source);
    expect(segments.single.artifact, isNull);
    expect(segments.single.text, contains('```dart'));
  });

  test('unclosed fence stays in the text', () {
    const source = '```html\n<div>oops</div>';
    final segments = splitArtifacts(source);
    expect(segments.single.artifact, isNull);
  });

  test('multiple artifacts split correctly', () {
    const source = 'A\n```html\n<b>one</b>\n```\nB\n```svg\n<svg/>\n```\nC';
    final artifacts =
        splitArtifacts(source).where((s) => s.artifact != null).toList();
    expect(artifacts, hasLength(2));
    expect(artifacts[0].artifact!.language, 'html');
    expect(artifacts[1].artifact!.language, 'svg');
  });

  test('hasArtifacts detects renderable blocks', () {
    expect(hasArtifacts('```html\n<b>x</b>\n```'), isTrue);
    expect(hasArtifacts('just text'), isFalse);
  });
}
