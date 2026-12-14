import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/execution_service.dart';

void main() {
  late ExecutionService service;

  setUp(() {
    service = ExecutionService();
  });

  group('extractWebDirective', () {
    test('parses WEB: open with a URL', () {
      final step =
          service.extractWebDirective('WEB: open https://example.com/a');
      expect(step?.action, 'open');
      expect(step?.argument, 'https://example.com/a');
    });

    test('parses WEB: open app:<name>', () {
      final step = service.extractWebDirective('WEB: open app:counter');
      expect(step?.action, 'open');
      expect(step?.argument, 'app:counter');
    });

    test('keeps spaces in app names and strips wrapping quotes', () {
      expect(
        service.extractWebDirective('WEB: open app:My App')?.argument,
        'app:My App',
      );
      expect(
        service
            .extractWebDirective('WEB: open "https://example.com"')
            ?.argument,
        'https://example.com',
      );
    });

    test('keeps multi-line JavaScript', () {
      final step = service.extractWebDirective(
        'WEB: js const el = document.querySelector("#out");\n'
        'return el ? el.innerText : "missing";',
      );
      expect(step?.action, 'js');
      expect(step?.argument, contains('querySelector'));
      expect(step?.argument, contains('return el'));
    });

    test('drops a markdown fence around WEB: js code', () {
      final step = service.extractWebDirective(
        'WEB: js\n```js\ndocument.title\n```',
      );
      expect(step?.action, 'js');
      expect(step?.argument, 'document.title');
    });

    test('takes exactly the fenced body, not the prose after it', () {
      final step = service.extractWebDirective(
        'WEB: js\n```js\ndocument.title = "x";\n```\nDone: the title is set.',
      );
      expect(step?.argument, 'document.title = "x";');
    });

    test('drops an unmatched closing fence and trailing prose', () {
      final step = service.extractWebDirective(
        'WEB: js\n```\nlocalStorage.clear();\n```\nThat cleared storage.',
      );
      expect(step?.argument, 'localStorage.clear();');
    });

    test('stops unfenced code at a blank line', () {
      final step = service.extractWebDirective(
        'WEB: js\nconst a = 1;\nconsole.log(a);\n\nThis prints a.',
      );
      expect(step?.argument, 'const a = 1;\nconsole.log(a);');
    });

    test('stops unfenced code at the next directive', () {
      final step = service.extractWebDirective(
        'WEB: js\nconsole.log(1);\nWEB: console',
      );
      expect(step?.argument, 'console.log(1);');
    });

    test('strips angle brackets around an open target', () {
      expect(
        service
            .extractWebDirective('WEB: open <https://example.com>')
            ?.argument,
        'https://example.com',
      );
    });

    test('parses console and text actions', () {
      expect(service.extractWebDirective('WEB: console')?.action, 'console');
      expect(service.extractWebDirective('WEB: text')?.action, 'text');
      expect(service.extractWebDirective('WEB: text')?.argument, '');
    });

    test('only trusts the first line', () {
      expect(service.extractWebDirective('Sure!\nWEB: open https://x.dev'),
          isNull);
      expect(service.extractWebDirective('```\nWEB: text\n```'), isNull);
    });

    test('ignores replies without a WEB: line', () {
      expect(service.extractWebDirective('The page says hello.'), isNull);
      expect(service.extractWebDirective('CMD: ls -la'), isNull);
      expect(service.extractWebDirective(''), isNull);
    });
  });

  group('extractAppSave', () {
    test('parses the app name', () {
      expect(service.extractAppSave('APP: save Counter'), 'Counter');
      expect(service.extractAppSave('  app: SAVE  My App  '), 'My App');
      expect(service.extractAppSave('APP: save "Quoted Name"'), 'Quoted Name');
    });

    test('needs a name and the save verb', () {
      expect(service.extractAppSave('APP: save'), isNull);
      expect(service.extractAppSave('APP: delete Counter'), isNull);
      expect(service.extractAppSave('No app here'), isNull);
    });
  });

  group('extractHtmlBlock', () {
    test('prefers the html-tagged block', () {
      const reply = 'APP: save Demo\n'
          '```js\nconsole.log(1)\n```\n'
          '```html\n<!doctype html><h1>Hi</h1>\n```';
      expect(service.extractHtmlBlock(reply), '<!doctype html><h1>Hi</h1>');
    });

    test('falls back to an untagged fence', () {
      const reply = 'APP: save Demo\n```\n<p>hello</p>\n```';
      expect(service.extractHtmlBlock(reply), '<p>hello</p>');
    });

    test('accepts an html fence without a newline after the tag', () {
      const reply = 'APP: save Demo\n```html<!doctype html><h1>Hi</h1>```';
      expect(service.extractHtmlBlock(reply), '<!doctype html><h1>Hi</h1>');
    });

    test('returns null without a block', () {
      expect(service.extractHtmlBlock('APP: save Demo'), isNull);
      expect(service.extractHtmlBlock('```\n```'), isNull);
    });
  });

  group('extractUrls', () {
    test('collects unique http(s) URLs in order', () {
      expect(
        ExecutionService.extractUrls(
          'Look at https://example.com/a, then http://test.dev and '
          'https://example.com/a again.',
        ),
        ['https://example.com/a', 'http://test.dev'],
      );
    });

    test('ignores non-http text', () {
      expect(ExecutionService.extractUrls('no links here'), isEmpty);
      expect(ExecutionService.extractUrls('file:///tmp/x.html'), isEmpty);
    });
  });

  group('truncateOutput', () {
    test('keeps short output untouched', () {
      expect(ExecutionService.truncateOutput('short'), 'short');
    });

    test('marks the cut and keeps the cap', () {
      final output = 'x' * 120;
      final truncated = ExecutionService.truncateOutput(output, max: 100);
      expect(truncated, startsWith('x' * 100));
      expect(truncated, contains('20 more characters'));
    });

    test('never splits a surrogate pair', () {
      final output = '${'x' * 99}😀tail';
      final truncated = ExecutionService.truncateOutput(output, max: 100);
      expect(truncated, startsWith('${'x' * 99}\n\n'));
      expect(truncated, isNot(contains('\uD83D')));
      expect(truncated, contains('6 more characters'));
    });
  });
}
