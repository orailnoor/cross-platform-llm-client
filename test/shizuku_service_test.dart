import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/shizuku_service.dart';

// These tests run on the host (Linux/macOS/Windows), where Shizuku does not
// exist. They pin down the graceful-degradation contract: nothing may throw,
// every privileged action reports "unavailable" instead.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('ShizukuService without Shizuku', () {
    test('is only supported on Android', () {
      expect(ShizukuService.isSupported, Platform.isAndroid);
    });

    test('commands degrade to unavailable instead of throwing', () async {
      final service = ShizukuService();
      final result = await service.runCommand('id');
      expect(result.available, isFalse);
      expect(result.success, isFalse);
      expect(result.exitCode, isNot(0));
    });

    test('privileged setup explains that it needs Android', () async {
      final report = await ShizukuService().applyPrivilegedSetup();
      expect(report.shizukuReady, isFalse);
      expect(report.message, isNotNull);
      expect(report.steps, isEmpty);
    });

    test('watchdog helpers return false when Shizuku is missing', () async {
      final service = ShizukuService();
      expect(await service.isWatchdogRunning(), isFalse);
      expect(await service.startWatchdog(), isFalse);
      await service.stopWatchdog(); // must not throw
    });

    test('permission request degrades to unavailable', () async {
      final status = await ShizukuService().requestPermission();
      expect(status, isNot(ShizukuPermissionStatus.granted));
    });

    test('command result exposes success only for exit code 0', () {
      const ok = ShizukuCommandResult(
          exitCode: 0, stdout: 'ok', stderr: '', timedOut: false);
      const failed = ShizukuCommandResult(
          exitCode: 1, stdout: '', stderr: 'nope', timedOut: false);
      const timedOut = ShizukuCommandResult(
          exitCode: -1, stdout: '', stderr: '', timedOut: true);
      expect(ok.success, isTrue);
      expect(failed.success, isFalse);
      expect(timedOut.success, isFalse);
    });
  });
}
