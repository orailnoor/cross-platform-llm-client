import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';
import 'package:get/get.dart';

import 'app_log_service.dart';
import 'hive_service.dart';

/// Outcome of a Shizuku permission request.
enum ShizukuPermissionStatus {
  granted,
  denied,

  /// The user denied before and the UI should explain why first (pre-v11).
  rationale,

  /// Shizuku is not installed/running on this device.
  unavailable,
}

/// Result of a shell command run through Shizuku.
class ShizukuCommandResult {
  final int exitCode;
  final String stdout;
  final String stderr;
  final bool timedOut;

  /// False when Shizuku could not run the command at all.
  final bool available;

  const ShizukuCommandResult({
    required this.exitCode,
    required this.stdout,
    required this.stderr,
    required this.timedOut,
    this.available = true,
  });

  const ShizukuCommandResult.unavailable(String reason)
      : exitCode = -1,
        stdout = '',
        stderr = reason,
        timedOut = false,
        available = false;

  bool get success => available && !timedOut && exitCode == 0;

  @override
  String toString() =>
      'ShizukuCommandResult(exit=$exitCode, timedOut=$timedOut, '
      'stdout=${stdout.trim()}, stderr=${stderr.trim()})';
}

class PrivilegedSetupStep {
  final String label;
  final ShizukuCommandResult result;

  const PrivilegedSetupStep(this.label, this.result);

  bool get ok => result.success;
}

class PrivilegedSetupReport {
  final bool shizukuReady;
  final String? message;
  final List<PrivilegedSetupStep> steps;

  const PrivilegedSetupReport({
    required this.shizukuReady,
    this.message,
    this.steps = const [],
  });

  int get succeeded => steps.where((s) => s.ok).length;
}

/// Talks to the native Shizuku bridge (Android only) and offers the
/// background/watchdog helpers built on top of it.
///
/// Everything here is a no-op on other platforms and when Shizuku is not
/// installed or not running - the app never crashes because of a missing
/// Shizuku.
class ShizukuService extends GetxService {
  static const MethodChannel _channel = MethodChannel('privatelm/shizuku');

  static const String fallbackPackageName = 'com.orailnoor.privatelm';
  static const String _watchdogEnabledKey = 'shizuku_watchdog_enabled';
  static const String _watchdogScriptPath =
      '/data/local/tmp/privatelm_watchdog.sh';
  static const String _watchdogPidFile = '/data/local/tmp/privatelm_watchdog.pid';

  /// Runtime permissions granted by [applyPrivilegedSetup] when declared.
  static const List<String> privilegedRuntimePermissions = [
    'android.permission.POST_NOTIFICATIONS',
    'android.permission.ACCESS_LOCAL_NETWORK',
    'android.permission.RECORD_AUDIO',
  ];

  final isRunning = false.obs;
  final hasPermission = false.obs;
  final isInstalled = false.obs;
  final version = (-1).obs;
  final watchdogEnabled = false.obs;

  bool _initialized = false;
  String? _packageName;

  static bool get isSupported => !kIsWeb && Platform.isAndroid;

  bool get isAvailable => isRunning.value && hasPermission.value;

  String get packageName => _packageName ?? fallbackPackageName;

  Future<ShizukuService> init() async {
    if (_initialized) return this;
    _initialized = true;
    if (!isSupported) return this;
    try {
      _channel.setMethodCallHandler(_handleNativeCall);
      _packageName =
          await _channel.invokeMethod<String>('packageName') ?? _packageName;
      await refresh();
      final hive = Get.isRegistered<HiveService>() ? Get.find<HiveService>() : null;
      final enabled = hive?.getSetting<bool>(_watchdogEnabledKey) ?? false;
      watchdogEnabled.value = enabled;
      // The watchdog survives app restarts, but not a reboot: BootReceiver
      // relaunches the app and this re-arms the shell loop if it is gone.
      if (enabled) {
        unawaited(_rearmWatchdog());
      } else {
        unawaited(_cleanupStaleWatchdog());
      }
    } catch (e) {
      _log('Shizuku init failed', e);
    }
    return this;
  }

  Future<void> refresh() async {
    if (!isSupported) return;
    try {
      isInstalled.value =
          await _channel.invokeMethod<bool>('isInstalled') ?? false;
      final running = await _channel.invokeMethod<bool>('isRunning') ?? false;
      isRunning.value = running;
      version.value = running
          ? (await _channel.invokeMethod<int>('getVersion') ?? -1)
          : -1;
      hasPermission.value = running &&
          (await _channel.invokeMethod<bool>('hasPermission') ?? false);
    } on PlatformException catch (e) {
      _log('Shizuku refresh failed: ${e.code}', e.message);
    } on MissingPluginException {
      // Desktop / tests without the Android channel.
    }
  }

  Future<ShizukuPermissionStatus> requestPermission() async {
    if (!isSupported) return ShizukuPermissionStatus.unavailable;
    try {
      final result = await _channel.invokeMethod<Object>('requestPermission');
      if (result == true) {
        hasPermission.value = true;
        return ShizukuPermissionStatus.granted;
      }
      if (result == 'rationale') return ShizukuPermissionStatus.rationale;
      return ShizukuPermissionStatus.denied;
    } on PlatformException catch (e) {
      _log('Shizuku permission request failed: ${e.code}', e.message);
      return ShizukuPermissionStatus.denied;
    } on MissingPluginException {
      return ShizukuPermissionStatus.unavailable;
    }
  }

  /// Runs [command] with `sh -c` as the Shizuku user (shell/root).
  Future<ShizukuCommandResult> runCommand(
    String command, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    if (!isSupported) {
      return const ShizukuCommandResult.unavailable('Not an Android device');
    }
    if (!isAvailable) await refresh();
    if (!isAvailable) {
      return const ShizukuCommandResult.unavailable(
          'Shizuku is not running or permission was not granted');
    }
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>(
        'runCommand',
        {'command': command, 'timeoutMs': timeout.inMilliseconds},
      );
      if (raw == null) {
        return const ShizukuCommandResult.unavailable('No result');
      }
      return ShizukuCommandResult(
        exitCode: (raw['exitCode'] as num?)?.toInt() ?? -1,
        stdout: raw['stdout'] as String? ?? '',
        stderr: raw['stderr'] as String? ?? '',
        timedOut: raw['timedOut'] as bool? ?? false,
      );
    } on PlatformException catch (e) {
      return ShizukuCommandResult.unavailable(e.message ?? e.code);
    } on MissingPluginException {
      return const ShizukuCommandResult.unavailable('Shizuku channel missing');
    }
  }

  // ── Convenience wrappers ────────────────────────────────────────────────

  Future<ShizukuCommandResult> grantRuntimePermission(String permission) =>
      runCommand('pm grant $packageName $permission');

  Future<ShizukuCommandResult> allowBatteryUnrestricted() async {
    final result =
        await runCommand('dumpsys deviceidle whitelist +$packageName');
    if (!result.success) {
      // Newer Android versions only accept the "cmd" form.
      return runCommand('cmd deviceidle whitelist +$packageName');
    }
    return result;
  }

  Future<ShizukuCommandResult> appopsAllow(String op, {String mode = 'allow'}) =>
      runCommand('appops set $packageName $op $mode');

  /// One-shot preparation: grants the runtime permissions that matter for
  /// background work, allows all-files access and whitelists the app from
  /// battery optimization. Every step is best-effort and logged.
  Future<PrivilegedSetupReport> applyPrivilegedSetup() async {
    if (!isSupported) {
      return const PrivilegedSetupReport(
          shizukuReady: false, message: 'Only available on Android');
    }
    await refresh();
    if (!isRunning.value) {
      return const PrivilegedSetupReport(
          shizukuReady: false, message: 'Shizuku is not running');
    }
    if (!hasPermission.value) {
      final status = await requestPermission();
      if (status != ShizukuPermissionStatus.granted) {
        return const PrivilegedSetupReport(
            shizukuReady: false, message: 'Shizuku permission was not granted');
      }
    }

    final steps = <PrivilegedSetupStep>[];
    for (final permission in privilegedRuntimePermissions) {
      final result = await grantRuntimePermission(permission);
      steps.add(PrivilegedSetupStep('Grant ${permission.split('.').last}', result));
    }
    steps.add(PrivilegedSetupStep(
        'Allow all-files access',
        await appopsAllow('MANAGE_EXTERNAL_STORAGE')));
    steps.add(PrivilegedSetupStep(
        'Ignore battery optimization', await allowBatteryUnrestricted()));

    for (final step in steps) {
      _log('[Shizuku] ${step.label}: '
          '${step.ok ? 'ok' : 'failed (${step.result.stderr.trim()})'}');
    }
    return PrivilegedSetupReport(shizukuReady: true, steps: steps);
  }

  // ── Watchdog ────────────────────────────────────────────────────────────

  /// Shell script that relaunches the app whenever its process is gone.
  /// It runs detached from the app (started through Shizuku), so it survives
  /// the app being killed. Double quotes only: the script is written through
  /// a quoted heredoc and must not be expanded on the way.
  static const String _watchdogScript = r'''#!/system/bin/sh
# PrivateLM watchdog: relaunches the app when Android kills it.
PIDFILE=/data/local/tmp/privatelm_watchdog.pid
PKG=com.orailnoor.privatelm
echo $$ > "$PIDFILE"
app_alive() {
  # Main process only: the ":cluster" worker process can outlive the UI, and
  # pidof matches the truncated comm name for both, so inspect cmdline.
  for f in /proc/[0-9]*/cmdline; do
    c=$(tr '\0' ' ' < "$f" 2>/dev/null)
    # Android pads cmdline with NULs (spaces here), so match a prefix.
    case "$c" in "$PKG"*) return 0;; esac
  done
  return 1
}
while true; do
  if ! app_alive; then
    am start -n "$PKG/.MainActivity" >/dev/null 2>&1
    sleep 20
  fi
  sleep 10
done
''';

  /// Shell snippet that is true when the pid file points at our watchdog
  /// script. Guards against a stale pid file whose pid was reused by another
  /// process after a reboot.
  static const String _watchdogProbe = 'pid=\$(cat $_watchdogPidFile 2>/dev/null); '
      'kill -0 "\$pid" 2>/dev/null && '
      'grep -q privatelm_watchdog /proc/\$pid/cmdline 2>/dev/null';

  Future<bool> startWatchdog() async {
    if (!isSupported) return false;
    await refresh();
    if (!isAvailable) {
      _log('[Watchdog] Shizuku is not running or not permitted');
      return false;
    }
    const startCommand = "cat > $_watchdogScriptPath <<'PLM_EOF'\n"
        '$_watchdogScript'
        'PLM_EOF\n'
        'chmod 755 $_watchdogScriptPath\n'
        'if [ -f $_watchdogPidFile ]; then '
        '$_watchdogProbe && kill "\$pid" 2>/dev/null; rm -f $_watchdogPidFile; fi\n'
        'nohup sh $_watchdogScriptPath >/dev/null 2>&1 &\n'
        'sleep 1\n'
        'if [ -f $_watchdogPidFile ] && '
        'kill -0 "\$(cat $_watchdogPidFile)" 2>/dev/null; '
        'then echo started; else echo failed; fi';
    final result =
        await runCommand(startCommand, timeout: const Duration(seconds: 20));
    final started = result.stdout.contains('started');
    if (started) {
      watchdogEnabled.value = true;
      await _persistWatchdogFlag(true);
      _log('[Watchdog] started (pid file $_watchdogPidFile)');
    } else {
      _log('[Watchdog] start failed: $result');
    }
    return started;
  }

  Future<void> stopWatchdog() async {
    watchdogEnabled.value = false;
    await _persistWatchdogFlag(false);
    if (!isSupported) return;
    final result = await runCommand(
      'if [ -f $_watchdogPidFile ]; then '
      '$_watchdogProbe && kill "\$pid" 2>/dev/null; rm -f $_watchdogPidFile; fi\n'
      'echo stopped',
    );
    if (!result.available) {
      _log('[Watchdog] stop skipped: ${result.stderr}');
    } else {
      _log('[Watchdog] stopped');
    }
  }

  Future<bool> isWatchdogRunning() async {
    if (!isSupported || !isAvailable) return false;
    final result = await runCommand(
      'if [ -f $_watchdogPidFile ] && $_watchdogProbe; '
      'then echo running; else echo stopped; fi',
    );
    return result.stdout.contains('running');
  }

  Future<void> _rearmWatchdog() async {
    try {
      await refresh();
      if (!isAvailable) return;
      if (await isWatchdogRunning()) return;
      await startWatchdog();
    } catch (e) {
      _log('[Watchdog] re-arm failed', e);
    }
  }

  /// Kills a watchdog left over from a previous run when the user has
  /// disabled it in the meantime (the flag could not be applied while
  /// Shizuku was down).
  Future<void> _cleanupStaleWatchdog() async {
    try {
      await refresh();
      if (!isAvailable) return;
      if (await isWatchdogRunning()) {
        _log('[Watchdog] stopping stale watchdog (disabled in settings)');
        await stopWatchdog();
      }
    } catch (e) {
      _log('[Watchdog] cleanup failed', e);
    }
  }

  Future<void> _persistWatchdogFlag(bool enabled) async {
    if (!Get.isRegistered<HiveService>()) return;
    await Get.find<HiveService>().setSetting(_watchdogEnabledKey, enabled);
  }

  // ── Native → Dart ───────────────────────────────────────────────────────

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    switch (call.method) {
      case 'onBinderState':
        final running = (call.arguments as Map?)?['running'] == true;
        isRunning.value = running;
        if (running) {
          hasPermission.value =
              await _channel.invokeMethod<bool>('hasPermission') ?? false;
          if (watchdogEnabled.value) unawaited(_rearmWatchdog());
        } else {
          hasPermission.value = false;
        }
        break;
    }
    return null;
  }

  void _log(String message, [Object? details]) {
    if (Get.isRegistered<AppLogService>()) {
      Get.find<AppLogService>().info(message, details: details);
    }
  }
}
