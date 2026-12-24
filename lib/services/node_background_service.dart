import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:get/get.dart';
import 'package:permission_handler/permission_handler.dart';

import 'app_log_service.dart';
import 'hive_service.dart';

/// Keeps the app process (mesh node, API server, cluster worker) alive while
/// PrivateLM is in the background or the screen is off, using a foreground
/// service.
///
/// Note on the detached worker: the llama.cpp RPC worker on Android is not a
/// standalone executable. It lives inside this APK (libplm_bridge.so, served
/// from the ":cluster" process by the llama plugin), so it cannot be run from
/// a Shizuku shell as its own process. Keeping the whole app process alive
/// (this service + the Shizuku watchdog) is the closest achievable thing.
///
/// flutter_background_service has a single background isolate per app. The
/// image-generation service uses the same isolate, so [nodeBackgroundStart]
/// also handles its "progress" events. While either service runs, both share
/// the foreground notification; that is a limitation of the plugin, not of
/// the node itself.
class NodeBackgroundService extends GetxService {
  static const String _channelId = 'mesh_node';
  static const String _channelName = 'Mesh node';
  static const int _notificationId = 4302;
  static const String _enabledKey = 'node_background_enabled';

  final enabled = false.obs;
  final isRunning = false.obs;

  final FlutterLocalNotificationsPlugin _notifications =
      FlutterLocalNotificationsPlugin();
  bool _notificationsReady = false;

  Future<NodeBackgroundService> init() async {
    if (!_isAndroid) return this;
    try {
      final hive = Get.isRegistered<HiveService>() ? Get.find<HiveService>() : null;
      final wanted = hive?.getSetting<bool>(_enabledKey) ?? false;
      enabled.value = wanted;
      isRunning.value = await FlutterBackgroundService().isRunning();
      if (wanted && !isRunning.value) {
        // Restored after a reboot/restart. No permission prompts here: the
        // app was just started by the user or by BootReceiver.
        await start(requestPermissions: false);
      }
    } catch (e) {
      _log('Background node init failed', e);
    }
    return this;
  }

  static bool get _isAndroid => !kIsWeb && Platform.isAndroid;

  /// Starts the foreground service that keeps the node process alive.
  Future<bool> start({
    String title = 'Mesh node running',
    String content = 'The mesh node keeps running in the background.',
    bool requestPermissions = true,
  }) async {
    if (!_isAndroid) return false;
    try {
      await _ensureNotifications();
      if (requestPermissions) {
        await _notifications
            .resolvePlatformSpecificImplementation<
                AndroidFlutterLocalNotificationsPlugin>()
            ?.requestNotificationsPermission();
        await Permission.notification.request();
        await Permission.ignoreBatteryOptimizations.request();
      }
      await FlutterBackgroundService().configure(
        androidConfiguration: AndroidConfiguration(
          onStart: nodeBackgroundStart,
          autoStart: false,
          autoStartOnBoot: false,
          isForegroundMode: true,
          notificationChannelId: _channelId,
          initialNotificationTitle: title,
          initialNotificationContent: content,
          foregroundServiceNotificationId: _notificationId,
          foregroundServiceTypes: const [AndroidForegroundType.dataSync],
        ),
        iosConfiguration: IosConfiguration(autoStart: false),
      );
      final service = FlutterBackgroundService();
      if (!await service.isRunning()) {
        final started = await service.startService();
        if (!started) {
          _log('Background node service could not be started');
          return false;
        }
      }
      service.invoke('nodeStatus', {'title': title, 'content': content});
      enabled.value = true;
      isRunning.value = true;
      await _persist(true);
      _log('Background node service started');
      return true;
    } catch (e) {
      _log('Background node start failed', e);
      return false;
    }
  }

  /// Updates the foreground notification text while the service runs.
  void setStatus(String content, {String title = 'Mesh node running'}) {
    if (!_isAndroid) return;
    FlutterBackgroundService().invoke('nodeStatus', {
      'title': title,
      'content': content,
    });
  }

  Future<void> stop() async {
    enabled.value = false;
    isRunning.value = false;
    await _persist(false);
    if (!_isAndroid) return;
    try {
      FlutterBackgroundService().invoke('stopService');
      await _notifications.cancel(_notificationId);
      _log('Background node service stopped');
    } catch (e) {
      _log('Background node stop failed', e);
    }
  }

  /// Asks for the battery optimization exemption without starting the
  /// service (the system dialog is the normal, non-Shizuku route).
  Future<void> requestBatteryExemption() async {
    if (!_isAndroid) return;
    await Permission.ignoreBatteryOptimizations.request();
  }

  Future<void> _ensureNotifications() async {
    if (_notificationsReady) return;
    const android = AndroidInitializationSettings('@mipmap/ic_launcher');
    const settings = InitializationSettings(android: android);
    await _notifications.initialize(settings);
    await _notifications
        .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>()
        ?.createNotificationChannel(
          const AndroidNotificationChannel(
            _channelId,
            _channelName,
            description: 'Keeps the mesh node and API server running',
            importance: Importance.low,
          ),
        );
    _notificationsReady = true;
  }

  Future<void> _persist(bool value) async {
    if (!Get.isRegistered<HiveService>()) return;
    await Get.find<HiveService>().setSetting(_enabledKey, value);
  }

  void _log(String message, [Object? details]) {
    if (Get.isRegistered<AppLogService>()) {
      Get.find<AppLogService>().info(message, details: details);
    }
  }
}

/// Entry point of the background isolate. Must be a top-level function and
/// annotated for AOT builds.
@pragma('vm:entry-point')
void nodeBackgroundStart(ServiceInstance service) async {
  DartPluginRegistrant.ensureInitialized();

  if (service is AndroidServiceInstance) {
    await service.setAsForegroundService();
    service.on('nodeStatus').listen((event) async {
      final title = event?['title'] as String? ?? 'Mesh node running';
      final content = event?['content'] as String? ??
          'The mesh node keeps running in the background.';
      await service.setForegroundNotificationInfo(
          title: title, content: content);
    });
    // Image generation shares this isolate (see the class comment).
    service.on('progress').listen((event) async {
      final content = event?['content'] as String?;
      if (content == null || content.isEmpty) return;
      await service.setForegroundNotificationInfo(
          title: 'Image generation running', content: content);
    });
  }

  service.on('stopService').listen((event) {
    service.stopSelf();
  });
}
