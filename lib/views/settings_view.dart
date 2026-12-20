import 'dart:async';
import 'dart:io' show File;

import 'package:flutter/material.dart';
import 'package:get/get.dart';
import '../controllers/settings_controller.dart';
import '../core/constants.dart';
import '../core/platform_caps.dart';
import '../core/ui.dart';
import '../widgets/home_empty_state.dart' show providerLabel;
import '../services/inference_service.dart';
import '../services/system_ai_service.dart';
import '../services/hive_service.dart';
import '../services/local_image_service.dart';
import '../services/update_service.dart';
import '../services/device_info_service.dart';
import '../services/device_info_native.dart' as platform_info;
import '../ffi/sd_ffi_bindings.dart';
import '../services/cluster_service.dart';
import '../services/agent_mesh_service.dart';
import '../services/node_background_service.dart';
import '../services/shizuku_service.dart';
import '../models/agent_mesh_host.dart';
import '../services/t3_agent_service.dart';
import '../services/runtimes/engines/tarkh_engine.dart';
import '../services/tarkh_discovery_service.dart';
import '../services/tarkh_local_engine_service.dart';
import '../services/tarkh_model_files.dart';
import '../services/tarkh_apple_engine_service.dart';
import '../services/download_service.dart';
import 'cluster_view.dart';
import 'resources_view.dart';
import 'log_view.dart';
import 'debug_dashboard_view.dart';
import '../core/haptics.dart';

const _tabular = [FontFeature.tabularFigures()];

class SettingsView extends GetView<SettingsController> {
  const SettingsView({super.key});

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    return Scaffold(
      backgroundColor: t.bg,
      appBar: appScreenBar(context, title: 'Settings'),
      body: Obx(() {
        final device = Get.find<DeviceInfoService>();
        final showUpdates =
            UpdateService.isSupported && Get.isRegistered<UpdateService>();
        return ListView(
          padding: kPagePadding,
          children: [
            const SectionHeader('General',
                padding: EdgeInsets.fromLTRB(4, 8, 4, 8)),
            AppGroup(dividerIndent: 60, children: [
              _navRow(
                context,
                icon: Icons.palette_outlined,
                title: 'Appearance',
                value: _themeLabel(),
                builder: (ctx) => _buildAppearanceGroup(ctx),
              ),
              AppRow(
                icon: Icons.vibration_rounded,
                title: 'Haptic feedback',
                trailing: Switch(
                  value: controller.hapticsEnabled.value,
                  onChanged: controller.setHapticsEnabled,
                ),
                onTap: () => controller
                    .setHapticsEnabled(!controller.hapticsEnabled.value),
              ),
            ]),
            const SectionHeader('Chat'),
            AppGroup(dividerIndent: 60, children: [
              _navRow(
                context,
                icon: Icons.memory_rounded,
                title: 'Inference mode',
                value: switch (controller.inferenceMode.value) {
                  'local' => 'Local',
                  'tarkh' => 'Tarkh',
                  't3code' => 'T3 Code',
                  'agentmesh' => 'Agent Mesh',
                  'system' => 'System AI',
                  _ => 'Cloud',
                },
                builder: (ctx) => _buildInferenceGroup(ctx),
              ),
              _navRow(
                context,
                icon: Icons.terminal_rounded,
                title: 'T3 Code server',
                value: _t3CodeSubtitle().isEmpty
                    ? 'Not configured'
                    : _t3CodeSubtitle(),
                builder: (ctx) => const _T3SettingsSection(),
                reactive: false,
              ),
              _navRow(
                context,
                icon: Icons.hub_rounded,
                title: 'Tarkh server',
                value: _tarkhSubtitle(),
                builder: (ctx) => const _TarkhSettingsSection(),
                reactive: false,
              ),
              _navRow(
                context,
                icon: Icons.chat_bubble_outline_rounded,
                title: 'System prompt',
                value: controller.globalSystemPrompt.value.trim().isEmpty
                    ? 'Default'
                    : 'Custom',
                builder: (ctx) => _buildSystemPromptGroup(ctx),
                reactive: false,
              ),
              _navRow(
                context,
                icon: Icons.tune_rounded,
                title: 'Model parameters',
                value: controller.temperature.value.toStringAsFixed(2),
                builder: (ctx) => Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _buildModelParametersGroup(ctx),
                      const SectionHeader('Stop sequences'),
                      _buildStopSequencesGroup(ctx),
                    ]),
              ),
            ]),
            const SectionHeader('Performance'),
            AppGroup(dividerIndent: 60, children: [
              // LiteRT runs through the Android FFI engine only, so its
              // performance modes are meaningless on iPad and desktop.
              if (PlatformCaps.canRunLiteRt(PlatformCaps.current))
                _navRow(
                  context,
                  icon: Icons.speed_rounded,
                  title: 'GGUF & LiteRT',
                  value: switch (controller.liteRtPerformanceMode.value) {
                    'gpu_fast' => 'GPU fast',
                    'cpu_safe' => 'CPU safe',
                    _ => 'Auto fast',
                  },
                  builder: (ctx) => _buildLiteRtGroup(ctx),
                ),
              _navRow(
                context,
                icon: Icons.image_outlined,
                title: 'Image generation',
                value: controller.imageGenBackend.value == Backend.cpu
                    ? 'CPU'
                    : 'GPU',
                builder: (ctx) => _buildImageGenerationGroup(ctx),
              ),
              if (Get.isRegistered<ClusterService>())
                AppRow(
                  icon: Icons.hub_outlined,
                  title: 'Phone cluster',
                  trailing: Text(
                      switch (Get.find<ClusterService>().role) {
                        ClusterRole.master => 'Master',
                        ClusterRole.worker => 'Worker',
                        ClusterRole.off => 'Off',
                      },
                      style:
                          AppTokens.of(context).caption.copyWith(fontSize: 14)),
                  chevron: true,
                  onTap: () => Get.to(() => const ClusterView()),
                ),
              if (Get.isRegistered<ClusterService>())
                AppRow(
                  icon: Icons.memory_rounded,
                  title: 'Ressourcen',
                  chevron: true,
                  onTap: () => Get.to(() => const ResourcesView()),
                ),
            ]),
            if (ShizukuService.isSupported) ...[
              const SectionHeader('Background & Shizuku'),
              _buildBackgroundGroup(context),
            ],
            const SectionHeader('About'),
            AppGroup(dividerIndent: 60, children: [
              if (showUpdates) _buildUpdatesRow(context),
              _navRow(
                context,
                icon: Icons.smartphone_rounded,
                title: 'Device',
                value: '${device.totalRamGB.value.toStringAsFixed(1)} GB RAM',
                builder: (ctx) => AppGroup(children: [_buildDeviceCard(ctx)]),
                reactive: false,
              ),
              AppRow(
                icon: Icons.article_outlined,
                title: 'Logs',
                chevron: true,
                onTap: () => Get.to(() => const LogView()),
              ),
              AppRow(
                icon: Icons.dashboard_outlined,
                title: 'Debug-Dashboard',
                subtitle: 'Runtime-Manager: Speed, Verkehr, Hosts',
                chevron: true,
                onTap: () => Get.to(() => const DebugDashboardView()),
              ),
              AppRow(
                leading: ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: Image.asset('assets/icons/appicon.png',
                      width: 32, height: 32),
                ),
                title: 'PrivateLM',
                subtitle: controller.appVersion.value.isEmpty
                    ? 'by orailnoor & techjarves'
                    : 'Version ${controller.appVersion.value} · by orailnoor & techjarves',
              ),
            ]),
          ],
        );
      }),
    );
  }

  /// Row on the main page: icon, title, current value and a chevron that
  /// opens the section on its own page.
  Widget _navRow(
    BuildContext context, {
    required IconData icon,
    required String title,
    required String value,
    required WidgetBuilder builder,
    bool reactive = true,
  }) {
    final t = AppTokens.of(context);
    return AppRow(
      icon: icon,
      title: title,
      trailing: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 140),
        child: Text(value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: t.caption.copyWith(fontSize: 14)),
      ),
      chevron: true,
      onTap: () => Get.to(() =>
          _SettingsPage(title: title, builder: builder, reactive: reactive)),
    );
  }

  String _themeLabel() => switch (controller.themeMode.value) {
        ThemeMode.light => 'Light',
        ThemeMode.dark => 'Dark',
        ThemeMode.system => 'System',
      };

  Widget _buildAppearanceGroup(BuildContext context) {
    final t = AppTokens.of(context);
    return AppGroup(children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('Theme', style: t.body),
          const SizedBox(height: 10),
          AppSegmented<ThemeMode>(
            items: const [
              (ThemeMode.light, 'Light'),
              (ThemeMode.dark, 'Dark'),
              (ThemeMode.system, 'System'),
            ],
            selected: controller.themeMode.value,
            onChanged: (mode) {
              if (mode != controller.themeMode.value) {
                controller.setThemeMode(mode);
              }
            },
          ),
        ]),
      ),
      _buildFontSizeRow(context),
    ]);
  }

  Widget _buildInferenceGroup(BuildContext context) {
    return Obx(() => AppGroup(dividerIndent: 60, children: [
          AppRow(
            icon: Icons.phone_iphone_rounded,
            title: 'Local (on-device)',
            subtitle: _localSubtitle(),
            selected: controller.inferenceMode.value == 'local',
            onTap: () => controller.setInferenceMode('local'),
          ),
          AppRow(
            icon: Icons.hub_rounded,
            title: 'Tarkh',
            subtitle: _tarkhInferenceSubtitle(),
            selected: controller.inferenceMode.value == 'tarkh',
            onTap: () => controller.setInferenceMode('tarkh'),
          ),
          AppRow(
            icon: Icons.cloud_outlined,
            title: 'Cloud API',
            subtitle: providerLabel(controller),
            selected: controller.inferenceMode.value == 'cloud',
            onTap: () => controller.setInferenceMode('cloud'),
          ),
          AppRow(
            icon: Icons.auto_awesome_rounded,
            title: 'System AI (built-in)',
            subtitle: _systemAiSubtitle(),
            selected: controller.inferenceMode.value == 'system',
            onTap: () {
              controller.setInferenceMode('system');
              // Downloads Gemini Nano when Android reports it as downloadable.
              Get.find<SystemAiService>().prepare();
            },
          ),
          AppRow(
            icon: Icons.terminal_rounded,
            title: 'T3 Code',
            subtitle: _t3CodeSubtitle(),
            selected: controller.inferenceMode.value == 't3code',
            onTap: () => controller.setInferenceMode('t3code'),
          ),
          AppRow(
            icon: Icons.link_rounded,
            title: 'Agent Mesh',
            subtitle: _agentMeshSubtitle(),
            chevron: true,
            onTap: () => _showAgentMeshSheet(context),
          ),
        ]));
  }

  String _agentMeshSubtitle() {
    if (!Get.isRegistered<AgentMeshService>()) return 'Not available';
    final mesh = Get.find<AgentMeshService>();
    final host = mesh.currentHost;
    if (mesh.isConnected.value) {
      return host == null
          ? 'Connected'
          : 'Connected · ${host.host}:${host.port}';
    }
    return mesh.status.value == 'connecting'
        ? 'Connecting…'
        : 'No host connected';
  }

  String _tarkhInferenceSubtitle() {
    final loaded = TarkhEngine.loadedModelName.value;
    if (loaded.isNotEmpty) return 'Loaded · $loaded';
    final hive = Get.find<HiveService>();
    final url =
        (hive.getSetting<String>(AppConstants.keyTarkhServerUrl) ?? '').trim();
    return url.isEmpty ? 'No server configured' : url;
  }

  String _systemAiSubtitle() {
    if (!Get.isRegistered<SystemAiService>()) return 'Not available';
    final service = Get.find<SystemAiService>();
    if (service.isGenerating.value) return 'Generating…';
    final availability = service.availability.value;
    if (availability == null) return 'Checking availability…';
    final progress = service.downloadProgress.value;
    if (availability.downloadable && progress > 0) {
      return 'Downloading ${service.platformEngineName} · '
          '${(progress * 100).round()}%';
    }
    if (availability.downloadable && service.downloadBytes.value > 0) {
      final mb = service.downloadBytes.value / (1024 * 1024);
      return 'Downloading ${service.platformEngineName} · '
          '${mb.toStringAsFixed(0)} MB';
    }
    return availability.label;
  }

  void _showAgentMeshSheet(BuildContext context) {
    Haptics.selectionClick();
    showAppSheet(context,
        title: 'Agent Mesh', builder: (ctx) => _AgentMeshSheet());
  }

  Widget _buildSystemPromptGroup(BuildContext context) {
    final t = AppTokens.of(context);
    return Column(children: [
      TextField(
        controller: controller.globalSystemPromptController,
        minLines: 5,
        maxLines: 12,
        style: t.body,
        decoration:
            appInputDecoration(context, hint: AppConstants.systemPrompt),
        onSubmitted: (v) => controller.setGlobalSystemPrompt(v),
      ),
      _fieldFooter(
        context,
        note: 'Applies to local and cloud models.',
        onSave: () async {
          await controller.setGlobalSystemPrompt(
              controller.globalSystemPromptController.text);
          if (context.mounted) {
            _confirmSaved(context, 'System prompt saved');
          }
        },
      ),
    ]);
  }

  Widget _buildStopSequencesGroup(BuildContext context) {
    final t = AppTokens.of(context);
    return Column(children: [
      TextField(
        controller: controller.stopSequencesController,
        minLines: 2,
        maxLines: 5,
        style: t.mono.copyWith(fontSize: 13.5),
        decoration: appInputDecoration(context, hint: '###\n\\nUser:'),
      ),
      _fieldFooter(
        context,
        note: 'Local models stop when they write one of these. '
            'One per line; use \\n for a newline.',
        onSave: () async {
          await controller
              .setStopSequences(controller.stopSequencesController.text);
          if (context.mounted) {
            _confirmSaved(context, 'Stop sequences saved');
          }
        },
      ),
    ]);
  }

  Widget _buildUpdatesRow(BuildContext context) {
    final updates = Get.find<UpdateService>();
    final t = AppTokens.of(context);
    final update = updates.availableUpdate.value;
    final downloading = updates.state.value == UpdateState.downloading;
    return AppRow(
      icon: Icons.system_update_rounded,
      title: 'App updates',
      trailing: update != null
          ? AppTag(
              downloading
                  ? '${(updates.progress.value * 100).round()}%'
                  : '${update.version} available',
              color: t.accent)
          : Text('Up to date', style: t.caption.copyWith(fontSize: 14)),
      chevron: true,
      onTap: () => Get.to(() => _SettingsPage(
          title: 'App updates', builder: (ctx) => _buildUpdatesGroup(ctx))),
    );
  }

  Widget _buildUpdatesGroup(BuildContext context) {
    final updates = Get.find<UpdateService>();
    final update = updates.availableUpdate.value;
    final checking = updates.state.value == UpdateState.checking;
    final checked = updates.lastCheck.value;
    final current = updates.currentVersion.value;
    final String status;
    if (update != null) {
      status = 'You have $current · see what\'s new';
    } else if (checked != null) {
      status = 'Up to date · checked ${_ago(checked)}';
    } else {
      status = 'Not checked yet';
    }
    return AppGroup(dividerIndent: 60, children: [
      AppRow(
        icon: update != null ? Icons.download_rounded : Icons.refresh_rounded,
        title: update != null
            ? 'Update to ${update.version}'
            : 'Check for updates',
        subtitle: status,
        trailing: checking
            ? const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2))
            : null,
        chevron: !checking,
        onTap: checking
            ? null
            : () async {
                if (update != null) {
                  updates.showUpdateSheet(context);
                  return;
                }
                final found = await updates.checkForUpdate(manual: true);
                if (found != null && context.mounted) {
                  updates.showUpdateSheet(context);
                }
              },
      ),
      AppRow(
        icon: Icons.schedule_rounded,
        title: 'Check automatically',
        subtitle: 'Look for a new release once a day',
        trailing: Switch(
          value: updates.autoCheck.value,
          onChanged: updates.setAutoCheck,
        ),
        onTap: () => updates.setAutoCheck(!updates.autoCheck.value),
      ),
    ]);
  }

  static String _ago(DateTime time) {
    final d = DateTime.now().difference(time);
    if (d.inMinutes < 1) return 'just now';
    if (d.inHours < 1) return '${d.inMinutes}m ago';
    if (d.inDays < 1) return '${d.inHours}h ago';
    return '${d.inDays}d ago';
  }

  // ── Building blocks ─────────────────────────────────────────────────────

  /// Note on the left, explicit Save on the right, under a text field.
  Widget _fieldFooter(BuildContext context,
      {required String note, required VoidCallback onSave}) {
    final t = AppTokens.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 8, 0, 0),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Expanded(
          child: Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(note, style: t.small),
          ),
        ),
        const SizedBox(width: 12),
        PillButton(label: 'Save', primary: true, onPressed: onSave),
      ]),
    );
  }

  void _confirmSaved(BuildContext context, String message) {
    FocusScope.of(context).unfocus();
    showToast('Saved', message, tone: ToastTone.success);
  }

  /// Consistent slider row: label left, value right, slider below, then an
  /// optional caption and trailing widget (e.g. a warning notice).
  Widget _sliderRow(
    BuildContext context, {
    required String label,
    required String valueLabel,
    required double value,
    required double min,
    required double max,
    int? divisions,
    required ValueChanged<double> onChanged,
    Color? color,
    String? caption,
    List<Widget> below = const [],
  }) {
    final t = AppTokens.of(context);
    final c = color ?? t.accent;
    return Padding(
      padding: const EdgeInsets.only(top: 14, bottom: 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(children: [
            Expanded(child: Text(label, style: t.body)),
            const SizedBox(width: 12),
            Text(valueLabel,
                style: t.body.copyWith(
                    color: color ?? t.muted,
                    fontWeight: color != null ? FontWeight.w600 : null,
                    fontFeatures: _tabular)),
          ]),
        ),
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 4,
            activeTrackColor: c,
            inactiveTrackColor: t.fill,
            thumbColor: Colors.white,
            overlayColor: c.withValues(alpha: 0.12),
            trackShape: const RoundedRectSliderTrackShape(),
            thumbShape: const RoundSliderThumbShape(
                enabledThumbRadius: 10, elevation: 2),
            overlayShape: const RoundSliderOverlayShape(overlayRadius: 16),
            tickMarkShape: SliderTickMarkShape.noTickMark,
            showValueIndicator: ShowValueIndicator.never,
          ),
          child: Slider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            divisions: divisions,
            onChanged: onChanged,
          ),
        ),
        if (caption != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text(caption, style: t.small),
          ),
        for (final w in below)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
            child: w,
          ),
      ]),
    );
  }

  // ── Sections ────────────────────────────────────────────────────────────

  String _localSubtitle() {
    final inf = Get.find<InferenceService>();
    final localImage = Get.find<LocalImageService>();
    if (inf.isModelLoaded.value) {
      return 'Active: ${inf.loadedModelName.value}';
    } else if (localImage.isModelLoaded.value) {
      return 'Active: ${localImage.loadedModelName.value}';
    }
    return 'No model loaded';
  }

  String _t3CodeSubtitle() {
    // Register a dependency so the row refreshes after the T3 settings page
    // saves something.
    Get.find<T3AgentService>().settingsRevision.value;
    final hive = Get.find<HiveService>();
    final agent = Get.find<T3AgentService>();
    final url =
        (hive.getSetting<String>(AppConstants.keyT3ServerUrl) ?? '').trim();
    if (url.isEmpty) return '';
    return agent.isConnected.value ? 'Connected · $url' : url;
  }

  String _tarkhSubtitle() {
    // Dependency, damit die Zeile nach dem Speichern im Tarkh-Bereich neu baut.
    TarkhEngine.settingsRevision.value;
    final hive = Get.find<HiveService>();
    final url =
        (hive.getSetting<String>(AppConstants.keyTarkhServerUrl) ?? '').trim();
    return url.isEmpty ? 'Not configured · ${TarkhEngine.defaultBaseUrl}' : url;
  }

  Widget _buildFontSizeRow(BuildContext context) {
    final t = AppTokens.of(context);
    const min = 0.8;
    const max = 1.4;
    final v = controller.fontScale.value;

    String scaleLabel(double v) {
      if (v <= 0.85) return 'XS';
      if (v <= 0.95) return 'Small';
      if (v <= 1.05) return 'Recommended';
      if (v <= 1.15) return 'Large';
      if (v <= 1.25) return 'XL';
      return 'XXL';
    }

    final isDefault = v >= 0.9 && v <= 0.95;
    Widget marker(String s, {bool on = false}) => Text(s,
        style: t.small.copyWith(
            fontSize: 11,
            color: on ? t.text : t.faint,
            fontWeight: on ? FontWeight.w600 : FontWeight.w400));

    return _sliderRow(
      context,
      label: 'Text size',
      valueLabel: scaleLabel(v),
      value: v,
      min: min,
      max: max,
      divisions: 12,
      onChanged: (v) => controller.setFontScale(v),
      below: [
        Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
          marker('XS'),
          marker('Small (default)', on: isDefault),
          marker('Large'),
        ]),
      ],
    );
  }

  Widget _buildDeviceCard(BuildContext context) {
    return Obx(() {
      final t = AppTokens.of(context);
      final device = Get.find<DeviceInfoService>();
      final ram = device.totalRamGB.value.toStringAsFixed(1);
      final (String tierName, String tierHint) =
          switch (device.deviceTier.value) {
        'low' => ('Low RAM', 'Use small models only'),
        'mid' => ('Mid-range', 'Good for 1–3B models'),
        'high' => ('High-end', 'Can run 3–7B models'),
        'ultra' => ('Ultra', 'Full performance mode'),
        _ => ('', ''),
      };
      final isLow = device.deviceTier.value == 'low';

      final soc = device.socFamily.value;
      final quantWarning = soc.quantWarning;

      Widget kv(String k, String v, {Color? color}) => Padding(
            padding: const EdgeInsets.symmetric(vertical: 5),
            child: Row(children: [
              Text(k, style: t.caption.copyWith(fontSize: 14)),
              const SizedBox(width: 12),
              Expanded(
                child: Text(v,
                    textAlign: TextAlign.right,
                    overflow: TextOverflow.ellipsis,
                    style: t.body.copyWith(
                        fontSize: 14,
                        color: color ?? t.text,
                        fontFeatures: _tabular)),
              ),
            ]),
          );

      return Padding(
        padding: const EdgeInsets.all(16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            const IconBadge(Icons.smartphone_rounded),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('$ram GB RAM',
                        style: t.bodyStrong.copyWith(fontFeatures: _tabular)),
                    if (tierHint.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(tierHint, style: t.caption),
                    ],
                  ]),
            ),
            if (tierName.isNotEmpty) ...[
              const SizedBox(width: 10),
              AppTag(tierName, color: isLow ? t.orange : null),
            ],
          ]),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Container(height: 0.5, color: t.hairline),
          ),
          kv('Available memory',
              '${device.availableRamGB.value.toStringAsFixed(1)} GB'),
          kv('Recommended context', '${device.recommendedContextSize}'),
          kv('Recommended max tokens', '${device.recommendedMaxTokens}'),
          if (soc != platform_info.SocFamily.unknown) ...[
            kv('Chipset', soc.displayName),
            kv('Recommended quant', soc.recommendedQuant,
                color: quantWarning != null ? t.orange : null),
          ],
          if (quantWarning != null) ...[
            const SizedBox(height: 10),
            AppNotice(quantWarning,
                icon: Icons.warning_amber_rounded, color: t.orange),
          ],
        ]),
      );
    });
  }

  Widget _buildLiteRtGroup(BuildContext context) {
    final modes = [
      (
        value: 'auto_fast',
        title: 'Auto fast',
        subtitle:
            "Uses the GPU when supported, CPU if the GPU can't load the model",
        icon: Icons.auto_awesome_outlined
      ),
      (
        value: 'gpu_fast',
        title: 'GPU fast',
        subtitle: 'Always tries the GPU. Fastest, may crash on some devices',
        icon: Icons.bolt_rounded
      ),
      (
        value: 'cpu_safe',
        title: 'CPU safe',
        subtitle: 'CPU only. Most stable, slower',
        icon: Icons.shield_outlined
      ),
    ];
    final t = AppTokens.of(context);
    return AppGroup(dividerIndent: 60, children: [
      for (final m in modes)
        AppRow(
          icon: m.icon,
          title: m.title,
          subtitle: m.subtitle,
          selected: controller.liteRtPerformanceMode.value == m.value,
          onTap: () => controller.setLiteRtPerformanceMode(m.value),
        ),
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
        child: Text(
            'Applies to both GGUF and LiteRT models. Takes effect the next '
            'time a model is loaded.',
            style: t.small),
      ),
    ]);
  }

  double _safeStepIndex(List<int> steps, int safe) {
    var index = 0;
    for (var i = 0; i < steps.length; i++) {
      if (steps[i] <= safe) index = i;
    }
    return index.toDouble();
  }

  double _contextSafeIndex(List<int> steps) =>
      _safeStepIndex(steps, Get.find<DeviceInfoService>().maxSafeContextSize);

  Widget _buildModelParametersGroup(BuildContext context) {
    final inference = Get.find<InferenceService>();
    final savedRuntime = Get.find<HiveService>()
            .getSetting<String>(AppConstants.keyLocalModelRuntime) ??
        '';
    // A saved LiteRT runtime only counts on Android, where it can run: on
    // iPad it would wrongly cap context/tokens at the LiteRT limits.
    final isLiteRtActive = (inference.isModelLoaded.value &&
            inference.loadedModelRuntime.value == 'litert') ||
        (!inference.isModelLoaded.value &&
            PlatformCaps.canRunLiteRt(PlatformCaps.current) &&
            savedRuntime.toLowerCase() == 'litert');
    final tokenSteps = AppConstants.maxTokensSteps(liteRt: isLiteRtActive);
    final tokenSnapped = AppConstants.closestContextSize(
      controller.maxTokens.value,
      liteRt: isLiteRtActive,
    );
    final tokenIndex = tokenSteps.indexOf(tokenSnapped).toDouble();
    final tokenSafeIndex = _safeStepIndex(
      tokenSteps,
      Get.find<DeviceInfoService>().maxSafeTokens,
    );

    if (tokenSnapped != controller.maxTokens.value) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        controller.setMaxTokens(tokenSnapped);
      });
    }

    return AppGroup(children: [
      _modelParameterSlider(
        context,
        label: 'Temperature',
        value: controller.temperature.value,
        min: 0.0,
        max: 2.0,
        divisions: 20,
        safeMax: 1.0,
        onChanged: (v) => controller.setTemperature(v),
        warning: 'High temperature = unpredictable output!',
      ),
      _modelParameterSlider(
        context,
        label: 'Max tokens',
        value: tokenIndex,
        min: 0,
        max: (tokenSteps.length - 1).toDouble(),
        divisions: tokenSteps.length - 1,
        safeMax: tokenSafeIndex,
        onChanged: (v) => controller.setMaxTokens(
            tokenSteps[v.round().clamp(0, tokenSteps.length - 1)]),
        displayValue: AppConstants.formatContextTokens(tokenSnapped),
        recommendedLabel: AppConstants.formatContextTokens(
            tokenSteps[tokenSafeIndex.round()]),
        warning: isLiteRtActive
            ? 'Context capped at 4096 to prevent driver memory crash for LiteRT models.'
            : 'Context this large will eat all your RAM!',
        below: [
          Align(
            alignment: Alignment.centerRight,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: PillButton(
                label: 'Reset to default',
                onPressed: () =>
                    controller.setMaxTokens(AppConstants.defaultMaxTokens),
              ),
            ),
          ),
        ],
      ),
      (() {
        final steps = AppConstants.contextSizeSteps(liteRt: isLiteRtActive);
        final snapped = AppConstants.closestContextSize(
          controller.contextSize.value,
          liteRt: isLiteRtActive,
        );
        final index = steps.indexOf(snapped).toDouble();
        final safeIndex = _contextSafeIndex(steps);

        if (snapped != controller.contextSize.value) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            controller.setContextSize(snapped);
          });
        }

        return _modelParameterSlider(
          context,
          label: 'Context size',
          value: index,
          min: 0,
          max: (steps.length - 1).toDouble(),
          divisions: steps.length - 1,
          safeMax: safeIndex,
          recommendedLabel:
              AppConstants.formatContextTokens(steps[safeIndex.round()]),
          onChanged: (v) => controller
              .setContextSize(steps[v.round().clamp(0, steps.length - 1)]),
          displayValue: AppConstants.formatContextTokens(snapped),
          warning: isLiteRtActive
              ? 'Context capped at 4096 to prevent driver memory crash for LiteRT models.'
              : 'Context this large will eat all your RAM!',
          below: [
            Align(
              alignment: Alignment.centerRight,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                child: PillButton(
                  label: 'Reset to default',
                  onPressed: () => controller
                      .setContextSize(AppConstants.defaultContextSize),
                ),
              ),
            ),
          ],
        );
      })(),
    ]);
  }

  Widget _modelParameterSlider(
    BuildContext context, {
    required String label,
    required double value,
    required double min,
    required double max,
    required int divisions,
    required double safeMax,
    required ValueChanged<double> onChanged,
    required String warning,
    String? displayValue,
    String? recommendedLabel,
    final List<Widget>? below,
  }) {
    final t = AppTokens.of(context);
    final isOver = value > safeMax;
    final danger = safeMax < max
        ? ((value - safeMax) / (max - safeMax)).clamp(0.0, 1.0)
        : 0.0;
    final warnColor = isOver ? Color.lerp(t.orange, t.red, danger)! : null;

    return _sliderRow(
      context,
      label: label,
      valueLabel: displayValue ?? value.toStringAsFixed(2),
      value: value,
      min: min,
      max: max,
      divisions: divisions,
      color: warnColor,
      caption: safeMax < max
          ? 'Recommended max: ${recommendedLabel ?? (safeMax.toInt() > 0 ? safeMax.toInt().toString() : safeMax.toStringAsFixed(1))}'
          : null,
      onChanged: (v) {
        if (v > safeMax && value <= safeMax) {
          Haptics.heavyImpact();
          showToast('Above recommended', warning, tone: ToastTone.warning);
        } else if (v > safeMax) {
          Haptics.mediumImpact();
        }
        onChanged(v);
      },
      below: below ??
          [
            if (isOver)
              AppNotice(warning,
                  icon: Icons.warning_amber_rounded, color: warnColor),
          ],
    );
  }

  Widget _buildImageGenerationGroup(BuildContext context) {
    final t = AppTokens.of(context);
    final stepsValue = controller.imageSteps.value.toDouble();
    const safeMax = 8.0;
    final isOver = stepsValue > safeMax;
    final selectedBackend = controller.imageGenBackend.value;
    final gpuBackend = controller.recommendedImageGpuBackend();
    final gpuAvailable = gpuBackend != Backend.cpu;
    final size = controller.imageGenSize.value;
    final guard = controller.imageGenGpuGuardMb.value;

    return AppGroup(children: [
      // Steps
      _sliderRow(
        context,
        label: 'Steps',
        valueLabel: controller.imageSteps.value.toString(),
        value: stepsValue.clamp(1, 50),
        min: 1,
        max: 50,
        divisions: 49,
        color: isOver ? t.orange : null,
        caption: 'Recommended: 15-20 steps',
        onChanged: (v) => controller.setImageSteps(v.toInt()),
        below: [
          if (isOver)
            AppNotice('More steps = better quality but MUCH slower!',
                icon: Icons.warning_amber_rounded, color: t.orange),
        ],
      ),

      // Size
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(child: Text('Image size', style: t.body)),
            Text(size == 0 ? 'Auto' : '${size}px',
                style: t.body.copyWith(color: t.muted, fontFeatures: _tabular)),
          ]),
          const SizedBox(height: 12),
          AppChips<int>(
            items: const [
              (0, 'Auto'),
              (256, '256'),
              (320, '320'),
              (384, '384'),
              (512, '512'),
            ],
            selected: size,
            onSelected: (v) => controller.setImageGenSize(v),
          ),
          const SizedBox(height: 10),
          Text(
              'Auto recommended. Bigger size = better detail, but much slower and more memory use.',
              style: t.small),
          if (size >= 512) ...[
            const SizedBox(height: 10),
            AppNotice(
                '512 gives more detail but can be MUCH slower, heat the phone, and may fail on some devices.',
                icon: Icons.warning_amber_rounded,
                color: t.orange),
          ],
        ]),
      ),

      // GPU safety
      _sliderRow(
        context,
        label: 'GPU safety',
        valueLabel: guard <= 0 ? 'Off' : '$guard MB',
        value: guard.toDouble().clamp(0, 4096),
        min: 0,
        max: 4096,
        divisions: 16,
        caption:
            'Models at or above this size use CPU. Smaller models can use GPU Experimental.',
        onChanged: (v) => controller.setImageGenGpuGuardMb(v.toInt()),
        below: [
          if (guard <= 0 || guard >= 2048)
            AppNotice(
                guard <= 0
                    ? 'GPU Safety is off. Large models may crash or freeze on GPU.'
                    : 'High GPU Safety allows larger models on GPU and may crash, freeze, or overheat some phones.',
                icon: Icons.warning_amber_rounded,
                color: t.orange),
        ],
      ),

      // Backend
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('Backend', style: t.body),
          const SizedBox(height: 2),
          Text(controller.imageGpuLabel(), style: t.caption),
          const SizedBox(height: 12),
          AppSegmented<bool>(
            items: const [(false, 'CPU'), (true, 'GPU')],
            selected: selectedBackend != Backend.cpu,
            onChanged: (useGpu) {
              if (useGpu == (selectedBackend != Backend.cpu)) return;
              if (useGpu && !gpuAvailable) return;
              controller.setImageBackendMode(useGpu);
            },
          ),
          if (selectedBackend != Backend.cpu) ...[
            const SizedBox(height: 10),
            Text('GPU is experimental and only used below GPU Safety size.',
                style: t.small.copyWith(color: t.orange)),
          ],
        ]),
      ),
    ]);
  }

  // ── Background & Shizuku ───────────────────────────────────────────────

  Widget _buildBackgroundGroup(BuildContext context) {
    final t = AppTokens.of(context);
    final shizuku = Get.find<ShizukuService>();
    final node = Get.find<NodeBackgroundService>();
    final installed = shizuku.isInstalled.value;
    final running = shizuku.isRunning.value;
    final permitted = shizuku.hasPermission.value;
    final status = running
        ? (permitted ? 'Ready' : 'No permission')
        : (installed ? 'Not running' : 'Not installed');
    final statusColor =
        permitted ? t.green : (installed || running ? t.orange : null);

    return AppGroup(dividerIndent: 60, children: [
      AppRow(
        icon: Icons.extension_rounded,
        title: 'Shizuku',
        subtitle: 'Shell access for background work and permission automation',
        trailing: AppTag(status, color: statusColor),
        chevron: running && !permitted,
        onTap: _requestShizukuPermission,
      ),
      AppRow(
        icon: Icons.notifications_active_outlined,
        title: 'Run node in background',
        subtitle:
            'Keeps the mesh node and API server alive while in background',
        trailing: Switch(
          value: node.enabled.value,
          onChanged: _toggleNodeBackground,
        ),
        onTap: () => _toggleNodeBackground(!node.enabled.value),
      ),
      AppRow(
        icon: Icons.verified_user_outlined,
        title: 'Auto-grant permissions',
        subtitle: 'Notifications, local network, microphone, storage, battery',
        trailing: PillButton(
          label: 'Apply',
          onPressed: permitted ? _applyPrivilegedSetup : null,
        ),
        onTap: permitted ? _applyPrivilegedSetup : null,
      ),
      AppRow(
        icon: Icons.restart_alt_rounded,
        title: 'Watchdog',
        subtitle: 'Restarts the app and node after Android kills it',
        trailing: Switch(
          value: shizuku.watchdogEnabled.value,
          onChanged: permitted ? _toggleWatchdog : null,
        ),
        onTap: permitted
            ? () => _toggleWatchdog(!shizuku.watchdogEnabled.value)
            : null,
      ),
      if (!permitted)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
          child: Text(
              running
                  ? 'Grant Shizuku permission to automate permissions and enable the watchdog.'
                  : 'Install and start Shizuku (wireless debugging or root) to use these features.',
              style: t.small),
        ),
    ]);
  }

  Future<void> _requestShizukuPermission() async {
    final shizuku = Get.find<ShizukuService>();
    await shizuku.refresh();
    if (!shizuku.isRunning.value) {
      if (!shizuku.isInstalled.value) {
        showToast('Shizuku', 'Install Shizuku first (shizuku.rikka.app).',
            tone: ToastTone.warning);
      } else {
        showToast(
            'Shizuku', 'Start Shizuku first (wireless debugging or root).',
            tone: ToastTone.warning);
      }
      return;
    }
    final status = await shizuku.requestPermission();
    switch (status) {
      case ShizukuPermissionStatus.granted:
        showToast('Shizuku', 'Permission granted.', tone: ToastTone.success);
      case ShizukuPermissionStatus.rationale:
        showToast('Shizuku', 'Allow Shizuku access in the dialog to continue.',
            tone: ToastTone.warning);
      case ShizukuPermissionStatus.denied:
        showToast('Shizuku', 'Permission denied.', tone: ToastTone.error);
      case ShizukuPermissionStatus.unavailable:
        showToast('Shizuku', 'Shizuku is not available.',
            tone: ToastTone.warning);
    }
  }

  Future<void> _toggleNodeBackground(bool value) async {
    final node = Get.find<NodeBackgroundService>();
    if (value) {
      final started = await node.start();
      showToast(
          'Background node',
          started
              ? 'The node keeps running while the app is in background.'
              : 'Could not start the background service.',
          tone: started ? ToastTone.success : ToastTone.error);
    } else {
      await node.stop();
      showToast('Background node', 'Background node stopped.');
    }
  }

  Future<void> _applyPrivilegedSetup() async {
    final shizuku = Get.find<ShizukuService>();
    final report = await shizuku.applyPrivilegedSetup();
    if (!report.shizukuReady) {
      showToast('Shizuku', report.message ?? 'Shizuku is not ready.',
          tone: ToastTone.warning);
      return;
    }
    showToast(
        'Permissions',
        '${report.succeeded} of ${report.steps.length} applied. '
            'The rest is already granted or not supported.',
        tone: ToastTone.success);
  }

  Future<void> _toggleWatchdog(bool value) async {
    final shizuku = Get.find<ShizukuService>();
    if (!value) {
      await shizuku.stopWatchdog();
      showToast('Watchdog', 'Watchdog stopped.');
      return;
    }
    final started = await shizuku.startWatchdog();
    showToast(
        'Watchdog',
        started
            ? 'The app restarts itself if Android kills it.'
            : 'Could not start the watchdog. Is Shizuku permitted?',
        tone: started ? ToastTone.success : ToastTone.error);
  }
}

// ── T3 Code settings ───────────────────────────────────────────────────────

/// Server connection and launch target for T3 Code. Reads and writes the Hive
/// settings directly (the T3 service reads them), so it does not depend on
/// SettingsController.
class _T3SettingsSection extends StatefulWidget {
  const _T3SettingsSection();

  @override
  State<_T3SettingsSection> createState() => _T3SettingsSectionState();
}

class _T3SettingsSectionState extends State<_T3SettingsSection> {
  late final HiveService _hive;
  late final T3AgentService _agent;
  late final TextEditingController _url;
  late final TextEditingController _token;
  late final TextEditingController _project;
  late final TextEditingController _provider;
  late final TextEditingController _model;
  bool _showToken = false;
  bool _busy = false;
  T3ServerConfig? _config;
  String? _configError;

  @override
  void initState() {
    super.initState();
    _hive = Get.find<HiveService>();
    _agent = Get.find<T3AgentService>();
    _url = TextEditingController(
      text: _hive.getSetting<String>(AppConstants.keyT3ServerUrl) ?? '',
    );
    _token = TextEditingController(
      text: _hive.getSetting<String>(AppConstants.keyT3Token) ?? '',
    );
    _project = TextEditingController(
      text: _hive.getSetting<String>(AppConstants.keyT3ProjectId) ?? '',
    );
    _provider = TextEditingController(
      text:
          _hive.getSetting<String>(AppConstants.keyT3ProviderInstanceId) ?? '',
    );
    _model = TextEditingController(
      text: _hive.getSetting<String>(AppConstants.keyT3ModelId) ?? '',
    );
    WidgetsBinding.instance.addPostFrameCallback((_) => _autoStart());
  }

  @override
  void dispose() {
    _url.dispose();
    _token.dispose();
    _project.dispose();
    _provider.dispose();
    _model.dispose();
    super.dispose();
  }

  Future<void> _persist() async {
    await _hive.setSetting(AppConstants.keyT3ServerUrl, _url.text.trim());
    await _hive.setSetting(AppConstants.keyT3Token, _token.text.trim());
    await _hive.setSetting(AppConstants.keyT3ProjectId, _project.text.trim());
    await _hive.setSetting(
      AppConstants.keyT3ProviderInstanceId,
      _provider.text.trim(),
    );
    await _hive.setSetting(AppConstants.keyT3ModelId, _model.text.trim());
    _agent.notifySettingsChanged();
  }

  Future<void> _refreshConfig({bool save = false}) async {
    if (save) await _persist();
    if (_url.text.trim().isEmpty || _token.text.trim().isEmpty) return;
    try {
      final config = await _agent.fetchServerConfig();
      if (!mounted) return;
      setState(() {
        _config = config;
        _configError = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _configError = '$e');
    }
  }

  /// Connects (or searches when unconfigured) in the background as soon as
  /// the page opens; nothing here blocks the UI.
  Future<void> _autoStart() async {
    if (!_agent.autoConnectEnabled) {
      await _refreshConfig();
      return;
    }
    if (_url.text.trim().isEmpty) {
      await _searchNetwork(silent: true);
      return;
    }
    if (_token.text.trim().isNotEmpty) {
      unawaited(_agent.maybeAutoConnect());
    }
    await _refreshConfig();
  }

  /// Searches the LAN, fills and saves the URL, then refreshes the server
  /// lists and applies defaults for empty launch settings.
  Future<void> _searchNetwork({bool silent = false}) async {
    if (_agent.discoveryState.value == 'searching') return;
    final found = await _agent.discoverServers();
    if (!mounted) return;
    if (found.isEmpty) {
      if (!silent) {
        showToast('T3 Code', 'No T3 Code server found on this network.',
            tone: ToastTone.warning);
      }
      return;
    }
    setState(() => _url.text = found.first);
    await _persist();
    if (_token.text.trim().isNotEmpty) {
      unawaited(_agent.maybeAutoConnect());
    }
    await _refreshConfig();
    if (!mounted) return;
    final config = _config;
    if (config != null) {
      setState(() => _applyDefaults(config));
      await _persist();
    }
    if (!silent) {
      showToast('T3 Code', 'Found server at ${found.first}',
          tone: ToastTone.success);
    }
  }

  Future<void> _test() async {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _configError = null;
    });
    try {
      await _persist();
      final config = await _agent.testConnection();
      if (!mounted) return;
      setState(() {
        _config = config;
        _applyDefaults(config);
      });
      await _persist();
      if (!mounted) return;
      showToast(
        'T3 Code',
        'Connected · ${config.projects.length} projects, '
            '${config.models.length} models',
        tone: ToastTone.success,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _configError = '$e');
      showToast('T3 Code', 'Connection failed: $e', tone: ToastTone.error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _applyDefaults(T3ServerConfig config) {
    if (_project.text.trim().isEmpty && config.projects.isNotEmpty) {
      _project.text = config.projects.first.id;
    }
    if (_provider.text.trim().isEmpty && config.providers.isNotEmpty) {
      _provider.text = config.providers.first.id;
    }
    final models = config.modelsForProvider(_provider.text.trim());
    if (_model.text.trim().isEmpty && models.isNotEmpty) {
      _model.text = models.first.selectionId;
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    final config = _config;
    final projects = config?.projects ?? const <T3ProjectOption>[];
    final providers = config?.providers ?? const <T3ProviderOption>[];
    final providerModels = config?.modelsForProvider(_provider.text.trim()) ??
        const <T3ModelOption>[];
    // A provider instance id does not always equal the model's provider id;
    // fall back to every model so the picker still works.
    final models = providerModels.isNotEmpty
        ? providerModels
        : (config?.models ?? const <T3ModelOption>[]);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Obx(() {
          final connected = _agent.isConnected.value;
          final resuming = _agent.status.value == 'resuming';
          final label = connected
              ? 'Connected'
              : resuming
                  ? 'Connecting…'
                  : 'Disconnected';
          final color = connected
              ? t.green
              : resuming
                  ? t.orange
                  : t.muted;
          final error = _agent.lastError.value;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
                child: Row(
                  children: [
                    Container(
                      width: 9,
                      height: 9,
                      decoration: BoxDecoration(
                        color: color,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(child: Text(label, style: t.bodyStrong)),
                    PillButton(
                      label: _busy ? 'Testing…' : 'Test',
                      primary: true,
                      onPressed: _busy ? null : _test,
                    ),
                  ],
                ),
              ),
              if (error.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                  child: AppNotice(
                    error,
                    icon: Icons.error_outline_rounded,
                    color: t.red,
                  ),
                ),
            ],
          );
        }),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Auto-connect', style: t.bodyStrong),
                        const SizedBox(height: 2),
                        Text(
                          'Find and connect to the server in the background.',
                          style: t.small,
                        ),
                      ],
                    ),
                  ),
                  Switch(
                    value: _agent.autoConnectEnabled,
                    onChanged: (value) async {
                      await _agent.setAutoConnect(value);
                      if (mounted) setState(() {});
                    },
                  ),
                ],
              ),
              const SizedBox(height: 14),
              AppField(
                label: 'Server URL',
                helper: 'The T3 Code server, e.g. http://192.168.1.149:3773',
                child: TextField(
                  controller: _url,
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  decoration: appInputDecoration(
                    context,
                    hint: 'http://host:3773',
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Obx(() {
                final state = _agent.discoveryState.value;
                final found = _agent.discoveredServers;
                final searching = state == 'searching';
                final text = searching
                    ? 'Searching this network for a T3 server…'
                    : state == 'found' && found.isNotEmpty
                        ? 'Found: ${found.first}'
                        : state == 'none'
                            ? 'No T3 Code server found on this network.'
                            : 'Scans Wi-Fi, LAN and Tailscale on port '
                                '${T3AgentService.defaultPort}.';
                return Row(
                  children: [
                    Expanded(child: Text(text, style: t.small)),
                    const SizedBox(width: 12),
                    PillButton(
                      label: searching ? 'Searching…' : 'Search the network',
                      icon: Icons.wifi_find_rounded,
                      onPressed: searching ? null : () => _searchNetwork(),
                    ),
                  ],
                );
              }),
              const SizedBox(height: 14),
              AppField(
                label: 'Access token',
                helper: 'Bearer token from the T3 Code server.',
                child: TextField(
                  controller: _token,
                  obscureText: !_showToken,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: appInputDecoration(
                    context,
                    hint: 'Token',
                    suffix: IconButton(
                      tooltip: _showToken ? 'Hide token' : 'Show token',
                      onPressed: () => setState(() => _showToken = !_showToken),
                      icon: Icon(
                        _showToken
                            ? Icons.visibility_off_rounded
                            : Icons.visibility_rounded,
                        size: 18,
                        color: t.accent,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              _picker(
                context,
                label: 'Project',
                controller: _project,
                hint: 'Project id',
                options: [
                  for (final project in projects)
                    (id: project.id, label: project.title),
                ],
              ),
              const SizedBox(height: 14),
              _picker(
                context,
                label: 'Provider instance',
                controller: _provider,
                hint: 'Instance id',
                options: [
                  for (final provider in providers)
                    (id: provider.id, label: provider.name),
                ],
              ),
              const SizedBox(height: 14),
              _picker(
                context,
                label: 'Model',
                controller: _model,
                hint: 'Model id',
                options: [
                  for (final model in models)
                    (id: model.selectionId, label: model.name),
                ],
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      config == null
                          ? 'Set URL and token, then fetch the server list.'
                          : '${config.projects.length} projects · '
                              '${config.providers.length} providers · '
                              '${config.models.length} models',
                      style: t.small,
                    ),
                  ),
                  const SizedBox(width: 12),
                  PillButton(
                    label: 'Refresh',
                    onPressed: _busy ? null : () => _refreshConfig(save: true),
                  ),
                ],
              ),
              if (_configError != null) ...[
                const SizedBox(height: 10),
                AppNotice(
                  _configError!,
                  icon: Icons.cloud_off_rounded,
                  color: t.orange,
                ),
              ],
              const SizedBox(height: 12),
              PillButton(
                label: 'Save',
                primary: true,
                onPressed: () async {
                  FocusScope.of(context).unfocus();
                  await _persist();
                  showToast(
                    'Saved',
                    'T3 Code settings saved',
                    tone: ToastTone.success,
                  );
                },
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _picker(
    BuildContext context, {
    required String label,
    required TextEditingController controller,
    required String hint,
    required List<({String id, String label})> options,
  }) {
    final t = AppTokens.of(context);
    final current = controller.text.trim();
    final hasCurrent = options.any((option) => option.id == current);
    return AppField(
      label: label,
      helper: options.isEmpty
          ? 'Free text: paste the id from the T3 server.'
          : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: controller,
            autocorrect: false,
            decoration: appInputDecoration(context, hint: hint),
            onChanged: (_) => setState(() {}),
          ),
          if (options.isNotEmpty) ...[
            const SizedBox(height: 8),
            DropdownButtonFormField<String>(
              key: ValueKey('$label:${options.length}:$current'),
              initialValue: hasCurrent ? current : null,
              isExpanded: true,
              borderRadius: BorderRadius.circular(12),
              dropdownColor: t.isDark ? const Color(0xFF2C2C2E) : Colors.white,
              icon: Icon(Icons.expand_more_rounded, color: t.muted, size: 20),
              style: t.body,
              decoration: appInputDecoration(context, hint: 'From server'),
              items: [
                for (final option in options)
                  DropdownMenuItem(
                    value: option.id,
                    child: Text(
                      '${option.label} · ${option.id}',
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              onChanged: (value) {
                if (value == null) return;
                setState(() => controller.text = value);
              },
            ),
          ],
        ],
      ),
    );
  }
}

/// A settings section on its own page. Rebuilds with the controller state.
class _SettingsPage extends StatelessWidget {
  final String title;
  final WidgetBuilder builder;

  /// Rebuild on controller changes. Off for pages that read no observables
  /// (or manage their own Obx), which GetX would otherwise reject.
  final bool reactive;
  const _SettingsPage(
      {required this.title, required this.builder, this.reactive = true});

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    return Scaffold(
      backgroundColor: t.bg,
      appBar: appScreenBar(context, title: title, showBack: true),
      body: reactive ? Obx(() => _list(context)) : _list(context),
    );
  }

  Widget _list(BuildContext context) => ListView(
        padding: kPagePadding,
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        children: [const SizedBox(height: 8), builder(context)],
      );
}

// ── Agent Mesh Sheet ────────────────────────────────────────────────────────

class _AgentMeshSheet extends StatefulWidget {
  const _AgentMeshSheet({super.key});

  @override
  State<_AgentMeshSheet> createState() => _AgentMeshSheetState();
}

class _AgentMeshSheetState extends State<_AgentMeshSheet> {
  final _hostController = TextEditingController();
  final _portController = TextEditingController(text: '22');
  final _userController = TextEditingController();
  final _passwordController = TextEditingController();
  final _showPassword = false.obs;

  @override
  void dispose() {
    _hostController.dispose();
    _portController.dispose();
    _userController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  Future<void> _saveHost() async {
    final host = _hostController.text.trim();
    if (host.isEmpty) {
      showToast('Enter host', 'Enter the SSH host address.',
          tone: ToastTone.error);
      return;
    }
    await Get.find<SettingsController>().addAgentMeshHost(
        host: AgentMeshHost(
      id: '',
      host: host,
      port: int.tryParse(_portController.text.trim()) ?? 22,
      user: _userController.text.trim(),
      password: _passwordController.text.trim().isEmpty
          ? null
          : _passwordController.text,
    ));
    _hostController.clear();
    _portController.text = '22';
    _userController.clear();
    _passwordController.clear();
    showToast('Saved', 'Host added: $host', tone: ToastTone.success);
  }

  Future<void> _connect(String id) async {
    await Get.find<SettingsController>().connectAgentMeshHost(id);
    showToast('Connected', 'Connected.', tone: ToastTone.success);
  }

  Future<void> _remove(String id) async {
    await Get.find<SettingsController>().removeAgentMeshHost(id);
    showToast('Removed', 'Host removed.', tone: ToastTone.success);
  }

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    final controller = Get.find<SettingsController>();
    return Obx(() {
      final mesh = Get.find<AgentMeshService>();
      final hosts = controller.agentMeshHosts.toList();
      final currentId = mesh.currentHostId.value;
      final connected = controller.agentMeshConnected.value;
      final host = mesh.currentHost;
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (hosts.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: Text(
                  'No hosts yet. Add one to connect an SSH host that runs '
                  'tmux agents via agentctl.',
                  style: t.small),
            ),
          if (hosts.isNotEmpty)
            AppGroup(dividerIndent: 60, children: [
              for (final h in hosts)
                AppRow(
                  icon: Icons.link_rounded,
                  title: h.host,
                  subtitle: '${h.host}:${h.port} · ${h.user}',
                  selected: currentId == h.id,
                  trailing: IconButton(
                    tooltip: 'Remove',
                    icon: Icon(Icons.delete_outline_rounded,
                        size: 18, color: t.red),
                    onPressed: () => _remove(h.id),
                  ),
                  onTap: () => _connect(h.id),
                ),
            ]),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
            child: Row(children: [
              Expanded(
                child: Text(
                  connected && host != null
                      ? 'Connected to ${host.host}:${host.port}'
                      : 'No host connected',
                  style: t.caption,
                ),
              ),
              if (connected)
                PillButton(
                    label: 'Disconnect',
                    onPressed: controller.disconnectAgentMesh),
              const SizedBox(width: 8),
              if (currentId != null && currentId.isNotEmpty)
                PillButton(
                    label: 'Connect',
                    primary: true,
                    onPressed: () => _connect(currentId)),
            ]),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                AppField(
                  label: 'Host (SSH)',
                  child: TextField(
                    controller: _hostController,
                    textCapitalization: TextCapitalization.none,
                    decoration: appInputDecoration(context, hint: 'vm.lan'),
                  ),
                ),
                AppField(
                  label: 'Port',
                  child: TextField(
                    controller: _portController,
                    decoration: appInputDecoration(context, hint: '22'),
                  ),
                ),
                AppField(
                  label: 'User',
                  child: TextField(
                    controller: _userController,
                    decoration: appInputDecoration(context, hint: 'root'),
                  ),
                ),
                AppField(
                  label: 'Password (optional)',
                  helper: 'Used only when the host asks for a password.',
                  child: TextField(
                    controller: _passwordController,
                    obscureText: !_showPassword.value,
                    decoration: appInputDecoration(
                      context,
                      suffix: IconButton(
                        tooltip: _showPassword.value
                            ? 'Hide password'
                            : 'Show password',
                        onPressed: () =>
                            _showPassword.value = !_showPassword.value,
                        icon: Icon(
                          _showPassword.value
                              ? Icons.visibility_off_rounded
                              : Icons.visibility_rounded,
                          size: 18,
                          color: t.accent,
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                PillButton(
                    label: 'Save host', primary: true, onPressed: _saveHost),
              ],
            ),
          ),
        ],
      );
    });
  }
}

// ── Tarkh settings ────────────────────────────────────────────────────────

/// Verbindet die App mit einem Tarkh-(quanta_core-)Server. Das Modell liegt
/// nur auf dem Host-Gerät; iPad, Android und Desktop nutzen es über diese
/// Adresse, ohne es erneut herunterzuladen.
class _TarkhSettingsSection extends StatefulWidget {
  const _TarkhSettingsSection();

  @override
  State<_TarkhSettingsSection> createState() => _TarkhSettingsSectionState();
}

class _TarkhSettingsSectionState extends State<_TarkhSettingsSection> {
  late final HiveService _hive;
  late final TextEditingController _url;
  late final TextEditingController _key;
  late final TarkhLocalEngineService _local;
  late final TarkhAppleEngineService _apple;
  bool get _localSupported =>
      TarkhLocalEngineService.supported || TarkhAppleEngineService.supported;
  bool _busy = false;
  String? _status;
  String? _error;
  List<String> _models = const <String>[];
  List<String> _localModels = const <String>[];
  String? _selectedModel;
  List<TarkhPeer> _peers = const <TarkhPeer>[];
  bool _scanning = false;

  @override
  void initState() {
    super.initState();
    _hive = Get.find<HiveService>();
    _local = Get.find<TarkhLocalEngineService>();
    _apple = TarkhAppleEngineService();
    _url = TextEditingController(
      text: _hive.getSetting<String>(AppConstants.keyTarkhServerUrl) ?? '',
    );
    _key = TextEditingController(
      text: _hive.getSetting<String>(AppConstants.keyTarkhServerKey) ?? '',
    );
    if (_localSupported) {
      unawaited(_loadLocalModels());
    }
    // Tarkh-Server im Netz automatisch suchen, ohne eine konfigurierte
    // Adresse zu überschreiben.
    WidgetsBinding.instance.addPostFrameCallback((_) => _scan(silent: true));
  }

  Future<void> _loadLocalModels() async {
    final downloads = Get.find<DownloadService>();
    final models = await downloads.getDownloadedModels();
    final usable = models.where((name) {
      final lower = name.toLowerCase();
      return lower.endsWith('.gguf') || lower.endsWith('.tarkh');
    }).toList();
    // Tarkh-nativ zuerst: .tarkh läuft auf quanta_core am schnellsten.
    usable.sort((a, b) {
      final aNative = a.toLowerCase().endsWith('.tarkh') ? 0 : 1;
      final bNative = b.toLowerCase().endsWith('.tarkh') ? 0 : 1;
      if (aNative != bNative) return aNative.compareTo(bNative);
      return a.compareTo(b);
    });
    if (!mounted) return;
    setState(() {
      _localModels = usable;
      _selectedModel ??= usable.isEmpty ? null : usable.first;
    });
  }

  Future<void> _scan({bool silent = false}) async {
    if (_scanning) return;
    setState(() => _scanning = true);
    try {
      final peers = await TarkhDiscoveryService().scan();
      if (!mounted) return;
      setState(() => _peers = peers);
      if (_url.text.trim().isEmpty && peers.length == 1) {
        _url.text = peers.first.url;
        await _persist();
      }
      if (!silent) {
        showToast(
          'Tarkh',
          peers.isEmpty
              ? 'Kein Tarkh-Server im Netz gefunden.'
              : '${peers.length} Tarkh-Server gefunden.',
          tone: peers.isEmpty ? ToastTone.warning : ToastTone.success,
        );
      }
    } finally {
      if (mounted) setState(() => _scanning = false);
    }
  }

  Future<TarkhModelFiles> _tarkhFilesFor(String modelPath) async {
    final siblings = <String>[];
    try {
      for (final entity in File(modelPath).parent.listSync()) {
        if (entity is File) siblings.add(entity.path);
      }
    } catch (_) {
      // Ohne Verzeichnis-Listing bleibt nur das Hauptmodell.
    }
    return TarkhModelFiles.resolve(
        modelPath: modelPath, siblingPaths: siblings);
  }

  Future<void> _startLocal() async {
    final model = _selectedModel;
    if (model == null) {
      showToast('Tarkh', 'Kein Modell ausgewählt.', tone: ToastTone.warning);
      return;
    }
    final path = await Get.find<DownloadService>().modelPath(model);
    final files = await _tarkhFilesFor(path);
    int? port;
    String reason = '';
    if (TarkhLocalEngineService.supported) {
      port = await _local.start(
        modelPath: path,
        plePath: files.plePath,
        draftPath: files.draftPath,
      );
      reason = _local.lastError.value;
    } else if (TarkhAppleEngineService.supported) {
      port = await _apple.start(
        modelPath: path,
        plePath: files.plePath,
        draftPath: files.draftPath,
      );
      reason = _apple.lastError.value;
    }
    if (!mounted) return;
    if (port == null) {
      showToast('Tarkh', reason.isEmpty ? 'Start fehlgeschlagen.' : reason,
          tone: ToastTone.error);
      return;
    }
    _url.text = 'http://127.0.0.1:$port';
    await _persist();
    showToast('Tarkh', 'Lokal gestartet auf Port $port.',
        tone: ToastTone.success);
    setState(() {
      _busy = true;
      _status = 'Modell wird geladen…';
      _error = null;
    });
    final ready = await _waitUntilReady();
    if (!mounted) return;
    setState(() => _busy = false);
    if (!ready) {
      setState(() =>
          _error = 'Der Tarkh-Server antwortet nicht. Siehe Engine-Ausgabe.');
      showToast('Tarkh', 'Server antwortet nicht – Modell zu groß?',
          tone: ToastTone.error);
      return;
    }
    await _test();
  }

  Future<bool> _waitUntilReady(
      {Duration timeout = const Duration(minutes: 3)}) async {
    final engine = TarkhEngine();
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      final availability = await engine.checkAvailability();
      if (availability.available) return true;
      if (!mounted) return false;
      await Future.delayed(const Duration(seconds: 2));
    }
    return false;
  }

  Future<void> _stopLocal() async {
    await _local.stop();
    await _apple.stop();
    if (!mounted) return;
    showToast('Tarkh', 'Lokale Engine gestoppt.', tone: ToastTone.success);
  }

  @override
  void dispose() {
    _url.dispose();
    _key.dispose();
    super.dispose();
  }

  Future<void> _persist() async {
    await _hive.setSetting(AppConstants.keyTarkhServerUrl, _url.text.trim());
    await _hive.setSetting(AppConstants.keyTarkhServerKey, _key.text.trim());
    TarkhEngine.settingsRevision.value++;
  }

  Future<void> _test() async {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _error = null;
      _status = null;
      _models = const <String>[];
    });
    try {
      await _persist();
      final engine = TarkhEngine();
      Map<String, dynamic> health = const <String, dynamic>{};
      try {
        health = await engine.health();
      } catch (_) {
        // Ältere quanta_core-Versionen haben kein /health.
      }
      final models = await engine.models();
      if (!mounted) return;
      final loaded = health['loaded'] == true;
      final model = '${health['model'] ?? ''}'.trim();
      setState(() {
        _models = models;
        _status = '${loaded ? 'Verbunden' : 'Server erreichbar'}'
            '${model.isEmpty ? '' : ' · $model'}'
            ' · ${models.length} Modell(e)';
      });
      showToast('Tarkh', 'Server erreichbar.', tone: ToastTone.success);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '$e');
      showToast('Tarkh', 'Verbindung fehlgeschlagen: $e',
          tone: ToastTone.error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _useInChat(String model) async {
    await _persist();
    final settings = Get.find<SettingsController>();
    await _hive.setSetting(AppConstants.keyTarkhModelId, model);
    await settings.setInferenceMode('tarkh');
    if (!mounted) return;
    showToast('Tarkh', '„$model“ ist jetzt als Chat-Modell aktiv.',
        tone: ToastTone.success);
  }

  @override
  Widget build(BuildContext context) {
    final t = AppTokens.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
          child: Row(
            children: [
              Container(
                width: 9,
                height: 9,
                decoration: BoxDecoration(
                  color: _error != null
                      ? t.red
                      : _status != null
                          ? t.green
                          : t.muted,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _status ??
                      (_error != null ? 'Nicht erreichbar' : 'Nicht getestet'),
                  style: t.bodyStrong,
                ),
              ),
              PillButton(
                label: _busy ? 'Testing…' : 'Test',
                primary: true,
                onPressed: _busy ? null : _test,
              ),
            ],
          ),
        ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: AppNotice(
              _error!,
              icon: Icons.error_outline_rounded,
              color: t.red,
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              AppField(
                label: 'Server URL',
                helper: 'Tarkh/quanta_core auf diesem oder einem anderen '
                    'Gerät, z. B. http://192.168.1.109:8080',
                child: TextField(
                  controller: _url,
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  decoration: appInputDecoration(
                    context,
                    hint: TarkhEngine.defaultBaseUrl,
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      _scanning
                          ? 'Suche Tarkh-Server im Netzwerk…'
                          : _peers.isEmpty
                              ? 'Keine Tarkh-Server gefunden. Gleiches WLAN?'
                              : '${_peers.length} Tarkh-Server gefunden',
                      style: t.small,
                    ),
                  ),
                  const SizedBox(width: 12),
                  PillButton(
                    label: _scanning ? 'Suche…' : 'Netzwerk suchen',
                    icon: Icons.wifi_find_rounded,
                    onPressed: _scanning ? null : () => _scan(),
                  ),
                ],
              ),
              for (final peer in _peers)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '${peer.url}'
                          '${peer.model.isEmpty ? '' : ' · ${peer.model}'}'
                          '${peer.loaded ? '' : ' · nicht geladen'}',
                          style: t.small,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 8),
                      PillButton(
                        label: 'Übernehmen',
                        onPressed: () async {
                          _url.text = peer.url;
                          await _persist();
                          if (mounted) setState(() {});
                        },
                      ),
                    ],
                  ),
                ),
              const SizedBox(height: 10),
              AppField(
                label: 'API key (optional)',
                helper: 'Nur nötig, wenn der Tarkh-Server mit '
                    'LLAMA_API_KEY gestartet wurde.',
                child: TextField(
                  controller: _key,
                  obscureText: true,
                  autocorrect: false,
                  decoration: appInputDecoration(context, hint: 'tk-…'),
                ),
              ),
              const SizedBox(height: 14),
              if (_models.isNotEmpty) ...[
                Text('Modelle auf diesem Server', style: t.bodyStrong),
                const SizedBox(height: 6),
                for (final model in _models)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(model,
                              style: t.body, overflow: TextOverflow.ellipsis),
                        ),
                        const SizedBox(width: 8),
                        PillButton(
                          label: 'Im Chat nutzen',
                          icon: Icons.chat_bubble_outline_rounded,
                          onPressed: () => _useInChat(model),
                        ),
                      ],
                    ),
                  ),
                const SizedBox(height: 4),
              ],
              if (_localSupported) ...[
                const Divider(height: 28),
                Text(
                  TarkhLocalEngineService.supported
                      ? 'Lokal auf diesem Gerät (Android)'
                      : 'Lokal auf diesem Gerät (iPad/iPhone)',
                  style: t.bodyStrong,
                ),
                const SizedBox(height: 6),
                if (_localModels.isEmpty)
                  Text(
                    'Kein GGUF/.tarkh-Modell heruntergeladen. Lade zuerst ein '
                    'Modell in der Model-Ansicht.',
                    style: t.small,
                  )
                else
                  InputDecorator(
                    decoration: appInputDecoration(context),
                    child: DropdownButtonHideUnderline(
                      child: DropdownButton<String>(
                        isExpanded: true,
                        value: _selectedModel,
                        items: [
                          for (final model in _localModels)
                            DropdownMenuItem(
                              value: model,
                              child:
                                  Text(model, overflow: TextOverflow.ellipsis),
                            ),
                        ],
                        onChanged: (value) =>
                            setState(() => _selectedModel = value),
                      ),
                    ),
                  ),
                const SizedBox(height: 8),
                Obx(
                  () => Row(
                    children: [
                      Expanded(
                        child: Text(
                          TarkhLocalEngineService.supported
                              ? (_local.running.value
                                  ? 'Läuft auf Port ${_local.port.value}'
                                  : 'Gestoppt')
                              : (_apple.running.value
                                  ? 'Läuft auf Port ${_apple.port.value}'
                                  : 'Gestoppt'),
                          style: t.small,
                        ),
                      ),
                      PillButton(
                        label: 'Starten',
                        primary: true,
                        onPressed: _localModels.isEmpty ? null : _startLocal,
                      ),
                      const SizedBox(width: 8),
                      PillButton(label: 'Stoppen', onPressed: _stopLocal),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
              ],
              Text(
                'Das Modell bleibt auf dem Host-Gerät. iPad, Android und '
                'andere Geräte brauchen nur diese Adresse im selben Netzwerk '
                '– kein zweiter Download.',
                style: t.small,
              ),
            ],
          ),
        ),
      ],
    );
  }
}
