import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/execution_service.dart';

void main() {
  late ExecutionService service;

  setUp(() {
    service = ExecutionService();
  });

  group('extractCommand', () {
    test('accepts a strict first-line CMD: command', () {
      expect(service.extractCommand('CMD: ls -la'), 'ls -la');
      expect(service.extractCommand('CMD: settings put global zen_mode 1'),
          'settings put global zen_mode 1');
    });

    test('trims surrounding whitespace', () {
      expect(service.extractCommand('  CMD: reboot  \n'), 'reboot');
    });

    test('ignores answers without a CMD: line', () {
      expect(service.extractCommand('I would reboot the device now.'), isNull);
      expect(service.extractCommand('MSG: All done!'), isNull);
      expect(service.extractCommand(''), isNull);
    });

    test('only trusts the very first line', () {
      expect(service.extractCommand('Sure!\nCMD: reboot'), isNull);
      expect(service.extractCommand('```\nCMD: reboot\n```'), isNull);
    });

    test('rejects commands that look like hallucinated garbage', () {
      expect(service.extractCommand('CMD: blah blah nonsense'), isNull);
      expect(service.extractCommand('CMD:'), isNull);
    });
  });

  group('executeCommand', () {
    test('reports unavailability without a runner', () async {
      expect(
        await service.executeCommand('ls'),
        contains('Command execution is not available'),
      );
    });

    test('runs through the registered runner', () async {
      var ran = false;
      service.setCommandRunner((command) async {
        ran = true;
        return 'file1\nfile2';
      });
      expect(await service.executeCommand('ls'), 'file1\nfile2');
      expect(ran, isTrue);
    });

    test('falls back to an error string when the runner throws', () async {
      service.setCommandRunner((command) async => throw Exception('boom'));
      expect(await service.executeCommand('ls'), contains('Command failed'));
    });
  });
}
