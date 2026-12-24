import 'dart:async';
import 'dart:io' show Platform, File;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart' show kDebugMode, kIsWeb;
import 'package:get/get.dart';
import 'package:hive_flutter/hive_flutter.dart';
// import 'firebase_options.dart';
import 'controllers/settings_controller.dart';
import 'controllers/cloud_model_controller.dart';
import 'controllers/server_controller.dart';
import 'controllers/model_controller.dart';
import 'core/theme.dart';
//////
import 'core/routes.dart';
import 'services/hive_service.dart';
import 'services/inference_service.dart';
import 'services/cluster_service.dart';
import 'services/mesh_service.dart';
import 'services/agent_mesh_service.dart';
import 'services/cloud_service.dart';
import 'services/system_ai_service.dart';
import 'services/system_ai_notification_service.dart';
import 'services/t3_agent_service.dart';
import 'services/download_service.dart';
import 'services/update_service.dart';
import 'services/device_info_service.dart';
import 'services/local_image_service.dart';
import 'services/app_log_service.dart';
import 'services/crash_reporting_service.dart';
import 'services/lan_model_share_service.dart';
import 'services/shared_storage_service.dart';
import 'services/image_generation_notification_service.dart';
import 'services/node_background_service.dart';
import 'services/shizuku_service.dart';
import 'services/workspace_service.dart';
import 'services/runtimes/runtime_manager.dart';
import 'services/tarkh_local_engine_service.dart';
import 'services/tps_optimizer_service.dart';
import 'core/constants.dart';

void main() {
  final appLogBuffer = <String>[];

  runZonedGuarded(() async {
    WidgetsFlutterBinding.ensureInitialized();

    // Register logger first so everything routes to it
    final appLog = AppLogService();
    Get.put(appLog);

    // Flush buffered prints
    for (final line in appLogBuffer) {
      appLog.info(line);
    }
    appLogBuffer.clear();

    appLog.info('App started');

    // Initialize Firebase before any Firebase-dependent services
    try {
      // await Firebase.initializeApp(
      //   options: DefaultFirebaseOptions.currentPlatform,
      // );
    } catch (e) {
      appLog.error('[Firebase] Initialization failed', details: e);
    }

    // Support phones and tablets in portrait or landscape.
    if (!kIsWeb) {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    }

    // Initialize Hive. A headless node can point PRIVATELM_DATA_DIR at an
    // absolute directory; otherwise use the platform documents directory.
    final dataDir = Platform.environment['PRIVATELM_DATA_DIR'];
    if (dataDir != null && dataDir.isNotEmpty) {
      Hive.init(dataDir);
    } else {
      await Hive.initFlutter();
    }

    // Register global services
    await Get.putAsync(() => HiveService().init().timeout(
          const Duration(seconds: 10),
          onTimeout: () {
            appLog.error('HiveService.init timed out');
            return HiveService();
          },
        ));
    Get.put(WorkspaceService(), permanent: true);
    Get.put(T3AgentService());
    Get.put(AgentMeshService());
    await Get.putAsync(() => DeviceInfoService().init().timeout(
          const Duration(seconds: 10),
          onTimeout: () {
            appLog.error('DeviceInfoService.init timed out');
            return DeviceInfoService();
          },
        ));

    // Settings controller must be initialized before runApp for theme support
    final settingsController = Get.put(SettingsController());
    Get.put(CloudModelController());

    if (ClusterService.isSupported) Get.put(ClusterService(), permanent: true);
    Get.put(InferenceService());
    // Live TPS optimizer: re-tunes threads/context when RAM or cluster
    // membership changes. Runs after the services it observes.
    await Get.putAsync(() => TpsOptimizerService().init().timeout(
          const Duration(seconds: 5),
          onTimeout: () {
            appLog.error('TpsOptimizerService.init timed out');
            return TpsOptimizerService();
          },
        ));
    if (MeshClusterService.isSupported) {
      Get.put(MeshClusterService(), permanent: true);
    }
    Get.put(CloudService());
    Get.put(SystemAiService());
    Get.put(DownloadService());
    Get.put(LanModelShareService(), permanent: true);
    Get.put(SharedStorageService(), permanent: true);
    if (UpdateService.isSupported) Get.put(UpdateService(), permanent: true);
    Get.put(LocalImageService());
    final crashReporting =
        await Get.putAsync(() => CrashReportingService().init().timeout(
              const Duration(seconds: 10),
              onTimeout: () {
                appLog.error('CrashReportingService.init timed out');
                return CrashReportingService();
              },
            ));
    FlutterError.onError = (details) {
      FlutterError.presentError(details);
      appLog.error(
        details.exceptionAsString(),
        details: details.stack?.toString() ?? 'No stack',
      );
      crashReporting.recordFlutterFatal(details);
    };
    ui.PlatformDispatcher.instance.onError = (error, stack) {
      appLog.error(
        error.toString(),
        details: stack.toString(),
      );
      crashReporting.recordFatal(error, stack, reason: 'platform_dispatcher');
      return true;
    };
    final imageNotifications = Get.put(ImageGenerationNotificationService());
    try {
      await imageNotifications.init().timeout(const Duration(seconds: 5));
      await imageNotifications
          .configureBackgroundService()
          .timeout(const Duration(seconds: 5));
    } catch (e) {
      appLog.error('[Notifications] Init failed', details: e);
    }
    appLog.info('Notifications initialized');
    Get.put(SystemAiNotificationService());
    // Android background node + Shizuku helpers (no-ops on other platforms).
    final shizuku = Get.put(ShizukuService());
    final nodeBackground = Get.put(NodeBackgroundService());
    unawaited(shizuku.init());
    unawaited(nodeBackground.init());
    Get.put(ServerController(), permanent: true);
    Get.put(ModelController());
    Get.put(RuntimeManager.instance);
    Get.put(TarkhLocalEngineService());
    appLog.info('All services initialized, launching app');

    // Auto-configure inference settings based on device RAM
    _autoConfigureForDevice();

    // Headless worker ("slave") start for desktop, e.g. a PC started with
    // PRIVATELM_WORKER=1 to lend its CPU/RAM/GPU to a phone master.
    if (Platform.environment['PRIVATELM_WORKER'] == '1' &&
        ClusterService.isSupported) {
      unawaited(Get.find<ClusterService>()
          .startWorker()
          .then((_) => Get.find<AppLogService>()
              .info('[Cluster] auto-started worker from PRIVATELM_WORKER=1'))
          .catchError((e) => Get.find<AppLogService>()
              .error('[Cluster] auto worker start failed', details: e)));
    }

    // Headless mesh node for multi-instance tests: PRIVATELM_CLUSTER=1 turns
    // the mesh on, PRIVATELM_AUTOLOAD=<path> loads a GGUF right away.
    if (_isPairingModeRequested() && Get.isRegistered<MeshClusterService>()) {
      unawaited(() async {
        final mesh = Get.find<MeshClusterService>();
        await mesh.enableCluster();
        final autoLoad = Platform.environment['PRIVATELM_AUTOLOAD'];
        if (autoLoad != null && autoLoad.isNotEmpty) {
          final result = await Get.find<InferenceService>().loadModel(autoLoad);
          Get.find<AppLogService>().info('[Mesh] autoload $autoLoad → $result');
        }
      }());
    }

    // Keep last model as a quick-load option, but do not auto-load on startup.
    _validateLastModel();

    // Debug hook: SYSTEM_AI_AUTO_PREPARE=true starts the Gemini Nano download
    // on launch (used for automated device runs).
    if (const bool.fromEnvironment('SYSTEM_AI_AUTO_PREPARE')) {
      unawaited(() async {
        try {
          final service = Get.find<SystemAiService>();
          final availability = await service.prepare();
          appLog.info('[SystemAi] auto prepare → ${availability.label}');
          if (availability.available) {
            final reply = await service.generate(
                prompt: 'Sag Hallo in einem kurzen Satz.');
            appLog.info('[SystemAi] smoke test → $reply');
          }
        } catch (e) {
          appLog.error('[SystemAi] auto prepare failed', details: e);
        }
      }());
    }

    runApp(const PrivateLMApp());
    unawaited(_debugAutoScreenshot());

    // Apply system UI after frame is rendered so Get.mediaQuery is available
    WidgetsBinding.instance.addPostFrameCallback((_) {
      settingsController.setThemeMode(settingsController.themeMode.value);
    });
  }, (error, stack) async {
    if (Get.isRegistered<AppLogService>()) {
      Get.find<AppLogService>().error(
        'Uncaught zone error: $error',
        details: stack.toString(),
      );
    }
    if (Get.isRegistered<CrashReportingService>()) {
      await Get.find<CrashReportingService>()
          .recordFatal(error, stack, reason: 'run_zoned_guarded');
    }
  }, zoneSpecification: ZoneSpecification(
    print: (self, parent, zone, line) {
      if (Get.isRegistered<AppLogService>()) {
        Get.find<AppLogService>().info(line);
      } else {
        appLogBuffer.add(line);
      }
      parent.print(zone, line);
    },
  ));
}

bool _isPairingModeRequested() {
  final value = Platform.environment['PRIVATELM_CLUSTER']?.trim().toLowerCase();
  return value == '1' || value == 'true' || value == 'yes' || value == 'on';
}

/// Debug helper: when PRIVATELM_AUTO_SHOT is set to a file path, captures the
/// rendered UI as a PNG shortly after the first frame. Used by automated runs
/// on Wayland setups where no external screenshot tool can reach the app.
Future<void> _debugAutoScreenshot() async {
  if (!kDebugMode) return;
  final path = Platform.environment['PRIVATELM_AUTO_SHOT'];
  if (path == null || path.isEmpty) return;
  try {
    final binding = WidgetsBinding.instance;
    await binding.endOfFrame;
    await Future<void>.delayed(const Duration(seconds: 2));
    await binding.endOfFrame;
    final renderView = binding.renderViews.first;
    final layer = renderView.debugLayer! as OffsetLayer;
    final dpr = binding.platformDispatcher.views.first.devicePixelRatio;
    final image = await layer.toImage(renderView.paintBounds, pixelRatio: dpr);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    if (bytes != null) {
      await File(path).writeAsBytes(bytes.buffer.asUint8List(), flush: true);
      debugPrint('[AutoShot] wrote $path');
    }
  } catch (e) {
    debugPrint('[AutoShot] failed: $e');
  }
}

/// Validates that remembered models still exist on disk.
/// Does NOT auto-load — the HomeView will ask the user on first launch.
void _validateLastModel() async {
  final hive = Get.find<HiveService>();
  final downloadService = Get.find<DownloadService>();

  // Validate last text/LLM model
  final textModelName = hive.getSetting<String>(AppConstants.keyLocalModelName);
  final textModelPath = hive.getSetting<String>(AppConstants.keyLocalModelPath);
  if (textModelName != null &&
      textModelName.isNotEmpty &&
      textModelPath != null &&
      textModelPath.isNotEmpty) {
    if (!await downloadService.isModelDownloaded(textModelName)) {
      await hive.setSetting(AppConstants.keyLocalModelPath, '');
      await hive.setSetting(AppConstants.keyLocalModelName, '');
    }
  }

  // Validate last image model
  final imageModelName =
      hive.getSetting<String>(AppConstants.keyImageModelName);
  final imageModelPath =
      hive.getSetting<String>(AppConstants.keyImageModelPath);
  if (imageModelName != null &&
      imageModelName.isNotEmpty &&
      imageModelPath != null &&
      imageModelPath.isNotEmpty) {
    if (!await downloadService.isModelDownloaded(imageModelName)) {
      await hive.setSetting(AppConstants.keyImageModelPath, '');
      await hive.setSetting(AppConstants.keyImageModelName, '');
    }
  }
}

/// Auto-set optimized inference params based on device RAM (only on first launch).
void _autoConfigureForDevice() {
  final hive = Get.find<HiveService>();
  final device = Get.find<DeviceInfoService>();

  // Only auto-configure if user hasn't already set values (first launch)
  final hasConfigured =
      hive.getSetting<bool>('device_auto_configured') ?? false;
  if (hasConfigured) return;

  hive.setSetting(AppConstants.keyContextSize, device.recommendedContextSize);
  hive.setSetting(AppConstants.keyMaxTokens, device.recommendedMaxTokens);
  hive.setSetting(AppConstants.keyTemperature, 0.3);
  hive.setSetting('device_auto_configured', true);

  Get.find<AppLogService>().info(
      '[AutoConfig] Set context=${device.recommendedContextSize}, '
      'maxTokens=${device.recommendedMaxTokens} for ${device.totalRamGB.value.toStringAsFixed(1)}GB RAM');
}

class PrivateLMApp extends StatelessWidget {
  const PrivateLMApp({super.key});

  @override
  Widget build(BuildContext context) {
    final settings = Get.find<SettingsController>();
    return Obx(() {
      final themeMode = settings.themeMode.value;
      final scale = settings.fontScale.value; // read here → Obx tracks it
      return GetMaterialApp(
        title: 'PrivateLM',
        debugShowCheckedModeBanner: false,
        theme: AppTheme.lightTheme,
        darkTheme: AppTheme.darkTheme,
        themeMode: themeMode,
        initialRoute: AppRoutes.home,
        getPages: AppPages.pages,
        builder: (ctx, child) {
          return MediaQuery(
            data: MediaQuery.of(ctx).copyWith(
              textScaler: TextScaler.linear(scale),
            ),
            child: child!,
          );
        },
      );
    });
  }
}
