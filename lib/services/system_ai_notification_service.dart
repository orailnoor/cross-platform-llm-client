import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:permission_handler/permission_handler.dart';

/// Live progress notifications while the on-device system AI answers:
/// Gemini Nano on Android (AICore) or Apple Intelligence on iPadOS/iOS.
///
/// Mirrors [ImageGenerationNotificationService] but is scoped to the
/// platform built-in model, so the user gets a live notification while the
/// (on-device) generation is running – e.g. on the iPad while Apple
/// Intelligence streams its answer.
class SystemAiNotificationService {
  static const int _progressNotificationId = 4301;
  static const String _channelId = 'system_ai_progress';
  static const String _channelName = 'System AI progress';

  final FlutterLocalNotificationsPlugin _notifications =
      FlutterLocalNotificationsPlugin();
  bool _initialized = false;

  Future<void> init() async {
    if (_initialized) return;
    const android = AndroidInitializationSettings('@mipmap/ic_launcher');
    const darwin = DarwinInitializationSettings(
      requestAlertPermission: false,
      requestBadgePermission: false,
      requestSoundPermission: false,
    );
    const settings = InitializationSettings(android: android, iOS: darwin);
    await _notifications.initialize(settings);
    await _notifications
        .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>()
        ?.createNotificationChannel(
      const AndroidNotificationChannel(
        _channelId,
        _channelName,
        description: 'Live progress updates for on-device system AI',
        importance: Importance.low,
      ),
    );
    _initialized = true;
  }

  /// Makes sure the app is allowed to post notifications on the current
  /// platform (Android runtime permission + iOS alert permission).
  Future<void> ensurePermission() async {
    if (kIsWeb) return;
    if (defaultTargetPlatform == TargetPlatform.android) {
      final impl = _notifications
          .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
      if (impl != null) {
        await impl.requestNotificationsPermission();
      }
      await Permission.notification.request();
      return;
    }
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      final impl = _notifications
          .resolvePlatformSpecificImplementation<IOSFlutterLocalNotificationsPlugin>();
      final granted = impl == null ? null : await impl.checkPermissions();
      if ((granted?.isEnabled ?? false) == false) {
        await impl?.requestPermissions(alert: true, badge: true, sound: true);
      }
    }
  }

  /// Posts the "generation started" notification.
  Future<void> start({required String engineName}) async {
    if (kIsWeb) return;
    if (defaultTargetPlatform != TargetPlatform.android &&
        defaultTargetPlatform != TargetPlatform.iOS) {
      return;
    }
    await init();
    await ensurePermission();
    await _show(
      title: '$engineName · generating',
      body: 'On-device generation started…',
      interruptionLevel: InterruptionLevel.passive,
    );
  }

  /// Live body update for the running generation (e.g. token count + elapsed).
  Future<void> update({required String body}) async {
    if (kIsWeb) return;
    if (defaultTargetPlatform != TargetPlatform.android &&
        defaultTargetPlatform != TargetPlatform.iOS) {
      return;
    }
    await _show(title: 'System AI', body: body, interruptionLevel: InterruptionLevel.passive);
  }

  /// Posted when the generation finished successfully (the answer itself is
  /// rendered in the chat).
  Future<void> complete() async {
    if (kIsWeb) return;
    if (defaultTargetPlatform != TargetPlatform.android &&
        defaultTargetPlatform != TargetPlatform.iOS) {
      return;
    }
    await cancel();
  }

  /// Posted when the generation failed.
  Future<void> failed({required String reason}) async {
    if (kIsWeb) return;
    if (defaultTargetPlatform != TargetPlatform.android &&
        defaultTargetPlatform != TargetPlatform.iOS) {
      return;
    }
    await _show(
      title: 'System AI · generation failed',
      body: 'On-device AI failed: $reason',
      interruptionLevel: InterruptionLevel.passive,
    );
  }

  /// Removes the live notification.
  Future<void> cancel() async {
    if (kIsWeb) return;
    if (defaultTargetPlatform != TargetPlatform.android &&
        defaultTargetPlatform != TargetPlatform.iOS) {
      return;
    }
    await _notifications.cancel(_progressNotificationId);
  }

  Future<void> _show({
    required String title,
    required String body,
    InterruptionLevel? interruptionLevel,
  }) async {
    try {
      await _notifications.show(
        _progressNotificationId,
        title,
        body,
        NotificationDetails(
          android: AndroidNotificationDetails(
            _channelId,
            _channelName,
            channelDescription: 'Live progress updates for on-device system AI',
            importance: Importance.low,
            priority: Priority.low,
            ongoing: true,
            autoCancel: false,
            onlyAlertOnce: true,
          ),
          iOS: DarwinNotificationDetails(
            presentAlert: false,
            presentBanner: true,
            presentList: true,
            interruptionLevel: interruptionLevel,
          ),
        ),
      );
    } catch (_) {
      // Notifications are best effort; never break the generation flow.
    }
  }
}
