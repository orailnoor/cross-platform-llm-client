import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/apps_service.dart';

void main() {
  group('isValidName', () {
    test('accepts plain names', () {
      expect(AppsService.isValidName('Counter'), isTrue);
      expect(AppsService.isValidName('My App 2'), isTrue);
      expect(AppsService.isValidName('zähler-app_1.0'), isTrue);
    });

    test('rejects path traversal and separators', () {
      expect(AppsService.isValidName('../evil'), isFalse);
      expect(AppsService.isValidName('a/b'), isFalse);
      expect(AppsService.isValidName(r'a\b'), isFalse);
      expect(AppsService.isValidName('..'), isFalse);
      expect(AppsService.isValidName('.'), isFalse);
      expect(AppsService.isValidName('x..y'), isFalse);
    });

    test('rejects empty, huge and exotic names', () {
      expect(AppsService.isValidName(''), isFalse);
      expect(AppsService.isValidName('   '), isFalse);
      expect(AppsService.isValidName('a' * 65), isFalse);
      expect(AppsService.isValidName('bad:name'), isFalse);
      expect(AppsService.isValidName('<script>'), isFalse);
    });
  });

  test('normalizeName collapses whitespace', () {
    expect(AppsService.normalizeName('  My   App '), 'My App');
  });

  group('storage', () {
    late Directory temp;
    late AppsService service;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('plm-apps-test-');
      service = AppsService(rootDirectory: temp);
    });

    tearDown(() async {
      if (temp.existsSync()) await temp.delete(recursive: true);
    });

    test('save lists, reads, renames and deletes an app', () async {
      expect(
          await service.save('Demo', '<html><body>hi</body></html>'), isNull);
      await service.load();

      expect(service.apps.map((app) => app.name), ['Demo']);
      final entry = service.byName('Demo')!;
      expect(File(entry.entryPath).existsSync(), isTrue);
      expect(await service.read('Demo'), contains('hi'));

      expect(await service.rename(entry, 'Renamed'), isNull);
      expect(service.byName('Demo'), isNull);
      final renamed = service.byName('Renamed')!;

      expect(await service.delete(renamed), isNull);
      expect(service.apps, isEmpty);
      expect(Directory(renamed.directoryPath).existsSync(), isFalse);
    });

    test('rejects invalid names and empty HTML', () async {
      expect(await service.save('../evil', '<p>x</p>'), isNotNull);
      expect(await service.save('ok/name', '<p>x</p>'), isNotNull);
      expect(await service.save('Empty', '   '), isNotNull);
      await service.load();
      expect(service.apps, isEmpty);
    });

    test('refuses to rename onto an existing app', () async {
      await service.save('One', '<p>1</p>');
      await service.save('Two', '<p>2</p>');
      final one = service.byName('One')!;
      expect(await service.rename(one, 'Two'), isNotNull);
    });

    test('save refuses to overwrite when asked', () async {
      expect(await service.save('Demo', '<p>first</p>'), isNull);
      expect(await service.save('Demo', '<p>second</p>', overwrite: false),
          isNotNull);
      expect(await service.read('Demo'), contains('first'));
      // The default keeps the artifact "Save as app" overwrite behaviour.
      expect(await service.save('Demo', '<p>second</p>'), isNull);
      expect(await service.read('Demo'), contains('second'));
    });
  });
}
