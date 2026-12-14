import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/core/platform_caps.dart';

void main() {
  group('desktop and mobile', () {
    test('desktop is linux, macos and windows', () {
      for (final p in ['linux', 'macos', 'windows']) {
        expect(PlatformCaps.isDesktop(p), isTrue, reason: p);
        expect(PlatformCaps.isMobile(p), isFalse, reason: p);
      }
      for (final p in ['android', 'ios', 'web']) {
        expect(PlatformCaps.isDesktop(p), isFalse, reason: p);
      }
    });

    test('mobile is android and ios', () {
      expect(PlatformCaps.isMobile('android'), isTrue);
      expect(PlatformCaps.isMobile('ios'), isTrue);
      expect(PlatformCaps.isMobile('linux'), isFalse);
      expect(PlatformCaps.isMobile('web'), isFalse);
    });
  });

  group('LiteRT', () {
    test('runs on Android only', () {
      expect(PlatformCaps.canRunLiteRt('android'), isTrue);
      for (final p in ['ios', 'linux', 'macos', 'windows', 'web']) {
        expect(PlatformCaps.canRunLiteRt(p), isFalse, reason: p);
      }
    });
  });

  group('unkernel shell', () {
    test('is offered on desktop only', () {
      for (final p in ['linux', 'macos', 'windows']) {
        expect(PlatformCaps.canRunUnkernelShell(p), isTrue, reason: p);
      }
      for (final p in ['android', 'ios', 'web']) {
        expect(PlatformCaps.canRunUnkernelShell(p), isFalse, reason: p);
      }
    });
  });

  group('QR scanning', () {
    test('follows mobile_scanner: android, ios, macos, web', () {
      for (final p in ['android', 'ios', 'macos', 'web']) {
        expect(PlatformCaps.canScanQr(p), isTrue, reason: p);
      }
      for (final p in ['linux', 'windows']) {
        expect(PlatformCaps.canScanQr(p), isFalse, reason: p);
      }
    });
  });

  group('POSIX tools', () {
    test('can be spawned on Android, Linux and macOS only', () {
      for (final p in ['android', 'linux', 'macos']) {
        expect(PlatformCaps.canRunPosixTools(p), isTrue, reason: p);
      }
      // iOS sandbox forbids exec; Windows has no df.
      for (final p in ['ios', 'windows', 'web']) {
        expect(PlatformCaps.canRunPosixTools(p), isFalse, reason: p);
      }
    });

    test('nvidia-smi exists on Linux and Windows only', () {
      expect(PlatformCaps.hasNvidiaSmi('linux'), isTrue);
      expect(PlatformCaps.hasNvidiaSmi('windows'), isTrue);
      for (final p in ['android', 'ios', 'macos', 'web']) {
        expect(PlatformCaps.hasNvidiaSmi(p), isFalse, reason: p);
      }
    });
  });

  group('desktop cluster bridge', () {
    test('is Linux and Windows (macOS has no phone cluster)', () {
      expect(PlatformCaps.usesDesktopClusterBridge('linux'), isTrue);
      expect(PlatformCaps.usesDesktopClusterBridge('windows'), isTrue);
      for (final p in ['macos', 'android', 'ios', 'web']) {
        expect(PlatformCaps.usesDesktopClusterBridge(p), isFalse, reason: p);
      }
    });
  });

  group('reusePort', () {
    test('is skipped where Dart rejects it (Android, Windows)', () {
      expect(PlatformCaps.supportsReusePort('linux'), isTrue);
      expect(PlatformCaps.supportsReusePort('macos'), isTrue);
      expect(PlatformCaps.supportsReusePort('ios'), isTrue);
      expect(PlatformCaps.supportsReusePort('android'), isFalse);
      expect(PlatformCaps.supportsReusePort('windows'), isFalse);
      expect(PlatformCaps.supportsReusePort('web'), isFalse);
    });
  });
}
