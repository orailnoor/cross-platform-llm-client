/// Pure platform capability predicates.
///
/// Every rule takes the platform name (`dart:io`'s `Platform.operatingSystem`
/// or `'web'`) instead of reading the device itself, so each platform can be
/// unit-tested on any machine. Call sites ask [current] once and pass it in.
///
/// A platform is not a "desktop" or "phone" in general: the app has features
/// that exist on Android only (LiteRT), on desktop only (the unkernel shell)
/// or on the platforms with a camera plugin (QR scanning). Each predicate
/// names the one platform set its feature really supports.
library;

import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;

class PlatformCaps {
  PlatformCaps._();

  /// This device's platform: `dart:io`'s operating system name, or `'web'`
  /// where `dart:io` has no platform.
  static String get current => kIsWeb ? 'web' : Platform.operatingSystem;

  static const Set<String> desktopPlatforms = {'linux', 'macos', 'windows'};

  static bool isDesktop(String platform) => desktopPlatforms.contains(platform);

  static bool isMobile(String platform) =>
      platform == 'android' || platform == 'ios';

  /// LiteRT-LM runs through the Android FFI engine only. On every other
  /// platform the engine throws [UnsupportedError].
  static bool canRunLiteRt(String platform) => platform == 'android';

  /// The unkernel shell boots a PTY with python3 + npx: desktop only.
  static bool canRunUnkernelShell(String platform) => isDesktop(platform);

  /// QR codes can be scanned where `mobile_scanner` has an implementation
  /// (android/ios/macos/web); elsewhere the code is typed in as text or IP.
  static bool canScanQr(String platform) =>
      const {'android', 'ios', 'macos', 'web'}.contains(platform);

  /// POSIX command-line tools (`df`, …) can be spawned here. The iOS sandbox
  /// forbids running system binaries, and Windows has no POSIX tools.
  static bool canRunPosixTools(String platform) =>
      const {'android', 'linux', 'macos'}.contains(platform);

  /// `nvidia-smi` ships with NVIDIA drivers on Linux and Windows only.
  static bool hasNvidiaSmi(String platform) =>
      platform == 'linux' || platform == 'windows';

  /// llama.cpp's native RPC desktop bridge (plm_bridge) is built for Linux
  /// and Windows. Phones use the plugin worker instead.
  static bool usesDesktopClusterBridge(String platform) =>
      platform == 'linux' || platform == 'windows';

  /// Whether UDP sockets may bind with `reusePort`. Dart's Android runtime
  /// rejects it ("reusePort not supported on this platform"), which aborted
  /// LAN discovery there; Windows lacks it as well.
  static bool supportsReusePort(String platform) =>
      const {'linux', 'macos', 'ios'}.contains(platform);
}
