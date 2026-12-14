/// Collect local [NodeMetrics]. Cross-platform best-effort; nothing invented.
///
/// Linux uses `/proc` + `df` + (when available) `nvidia-smi`; reuses
/// `LinuxLlamaEngine`'s Vulkan/RAM probing from the inference bridge.
/// Other platforms report what `dart:io` exposes and leave the rest null.
library;

import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;

import '../../core/platform_caps.dart';
import '../../models/node_metrics.dart';
import '../inference_linux_engine.dart';
import 'metrics_parsers.dart';

class MetricsCollector {
  final String nodeId;
  final String name;
  final NodeKind kind;
  final String? role;

  CpuSample? _prevCpu;
  final int Function() _nowMs;

  MetricsCollector({
    required this.nodeId,
    required this.name,
    this.kind = NodeKind.unknown,
    this.role,
    int Function()? nowMs,
  }) : _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  /// Android is Linux under the hood and exposes the same `/proc` data, but
  /// `dart:io` reports it as its own operating system.
  static bool get _hasProcFs =>
      !kIsWeb && (Platform.isLinux || Platform.isAndroid);

  String get _platform {
    if (kIsWeb) return 'web';
    return Platform.operatingSystem; // linux|windows|macos|android|ios|fuchsia
  }

  Future<NodeMetrics> collect() async {
    final now = _nowMs();
    final cpu = await _cpu();
    final ram = await _ram();
    final gpus = await _gpus();
    final disks = await _disks();
    final uptime = await _uptimeMs();

    var igpuMb = 0;
    for (final g in gpus.where((g) => g.integrated)) {
      igpuMb += g.vramTotalMb;
    }

    return NodeMetrics(
      nodeId: nodeId,
      name: name,
      kind: kind,
      role: role,
      capturedAtMs: now,
      uptimeMs: uptime,
      platform: _platform,
      cpu: cpu,
      ram: RamMetrics(
        totalMb: ram.totalMb,
        freeMb: ram.freeMb,
        integratedGpuMb: igpuMb,
      ),
      gpus: gpus,
      disks: disks,
    );
  }

  Future<CpuMetrics> _cpu() async {
    final cores = kIsWeb ? 0 : Platform.numberOfProcessors;
    String? model;
    double? usage;
    double? load1;
    double? temp;

    if (_hasProcFs) {
      // model name from /proc/cpuinfo
      try {
        final cpuinfo = await File('/proc/cpuinfo').readAsString();
        final m = RegExp(r'^model name\s*:\s*(.+)$', multiLine: true)
            .firstMatch(cpuinfo);
        model = m?.group(1)?.trim();
      } catch (_) {}
      // usage: two samples of /proc/stat
      try {
        final s1 = parseProcStatCpu(await File('/proc/stat').readAsString());
        if (s1 != null) {
          if (_prevCpu != null) {
            usage = cpuUsagePct(_prevCpu!, s1);
            _prevCpu = s1;
          } else {
            // first call: sample again after a short interval
            await Future.delayed(const Duration(milliseconds: 120));
            final s2 =
                parseProcStatCpu(await File('/proc/stat').readAsString());
            if (s2 != null) usage = cpuUsagePct(s1, s2);
            _prevCpu = s2 ?? s1;
          }
        }
      } catch (_) {}
      try {
        load1 = parseLoadavg1(await File('/proc/loadavg').readAsString());
      } catch (_) {}
      // CPU temp: first thermal zone in °C
      try {
        final zones = Directory('/sys/class/thermal').listSync();
        for (final z in zones) {
          if (z.path.contains('thermal_zone')) {
            final t = File('${z.path}/temp');
            if (t.existsSync()) {
              final raw = int.tryParse((await t.readAsString()).trim());
              if (raw != null) {
                temp = raw / 1000.0;
                break;
              }
            }
          }
        }
      } catch (_) {}
    }

    // Reuse native bridge CPU name when available (desktop).
    try {
      if (!kIsWeb && (Platform.isLinux || Platform.isWindows)) {
        if (LinuxLlamaEngine.bridgeAvailable &&
            LinuxLlamaEngine.cpuName.isNotEmpty) {
          model = LinuxLlamaEngine.cpuName;
        }
      }
    } catch (_) {}

    return CpuMetrics(
      model: model,
      cores: cores,
      usagePct: usage,
      tempC: temp,
      loadAvg1: load1,
      allocatedCores: 0,
    );
  }

  Future<({int totalMb, int freeMb})> _ram() async {
    // Native bridge first (desktop llama.cpp reads the OS directly).
    try {
      if (!kIsWeb && (Platform.isLinux || Platform.isWindows)) {
        if (LinuxLlamaEngine.bridgeAvailable) {
          final total = LinuxLlamaEngine.totalRamBytes;
          final free = LinuxLlamaEngine.freeRamBytes;
          if (total > 0) {
            return (
              totalMb: (total ~/ (1024 * 1024)),
              freeMb: (free.clamp(0, total) ~/ (1024 * 1024)),
            );
          }
        }
      }
    } catch (_) {}

    if (_hasProcFs) {
      try {
        final info = parseMeminfo(await File('/proc/meminfo').readAsString());
        return (totalMb: info.totalMb, freeMb: info.effectiveFreeMb);
      } catch (_) {}
    }
    return (totalMb: 0, freeMb: 0);
  }

  Future<List<GpuMetrics>> _gpus() async {
    // Prefer the native Vulkan enumeration from plm_bridge (desktop).
    try {
      if (!kIsWeb && (Platform.isLinux || Platform.isWindows)) {
        if (LinuxLlamaEngine.bridgeAvailable) {
          final names = LinuxLlamaEngine.gpuNames;
          final integrated = LinuxLlamaEngine.gpuIntegrated;
          final speeds = LinuxLlamaEngine.gpuMemorySpeeds;
          if (names.isNotEmpty) {
            return [
              for (var i = 0; i < names.length; i++)
                GpuMetrics(
                  index: i,
                  name: names[i],
                  integrated: i < integrated.length && integrated[i],
                  vramTotalMb:
                      (LinuxLlamaEngine.gpuTotalMemory(i)) ~/ (1024 * 1024),
                  vramFreeMb:
                      (LinuxLlamaEngine.gpuFreeMemoryBytes(i)) ~/ (1024 * 1024),
                  memorySpeedGbps: i < speeds.length ? speeds[i] : null,
                ),
            ];
          }
        }
      }
    } catch (_) {}

    // Fallback: nvidia-smi if present (Linux/Windows NVIDIA drivers only).
    if (PlatformCaps.hasNvidiaSmi(_platform)) {
      try {
        final res = await Process.run('nvidia-smi', [
          '--query-gpu=name,memory.total,memory.free,utilization.gpu,temperature.gpu',
          '--format=csv,noheader,nounits',
        ]);
        if (res.exitCode == 0) {
          final parsed = parseNvidiaSmiCsv(res.stdout.toString());
          return [
            for (var i = 0; i < parsed.length; i++)
              GpuMetrics(
                index: i,
                name: parsed[i].name,
                vramTotalMb: parsed[i].vramTotalMb ?? 0,
                vramFreeMb: parsed[i].vramFreeMb ?? 0,
                usagePct: parsed[i].usagePct,
                tempC: parsed[i].tempC,
              ),
          ];
        }
      } catch (_) {}
    }
    return const [];
  }

  Future<List<DiskMetrics>> _disks() async {
    // `df -P -k` is POSIX: Android/Linux/macOS have it, the iOS sandbox
    // forbids spawning binaries and Windows has no df. Keep it honest: empty
    // list rather than invented volumes.
    if (!PlatformCaps.canRunPosixTools(_platform)) return const [];
    try {
      final res = await Process.run('df', ['-P', '-k'], runInShell: false);
      if (res.exitCode != 0) return const [];
      final samples = parseDf(res.stdout.toString());
      // Skip pseudo filesystems; keep real + mounted network shares.
      const skipFs = {'tmpfs', 'devtmpfs', 'proc', 'sysfs', 'cgroup', 'overlay', 'squashfs', 'devpts', 'efivarfs'};
      final seen = <String>{};
      return [
        for (final s in samples)
          if (!skipFs.contains(s.device) && s.totalMb > 0 && seen.add(s.mount))
            DiskMetrics(
              mount: s.mount,
              device: s.device,
              totalMb: s.totalMb,
              freeMb: s.freeMb,
              kind: diskKindFor(s.device, s.mount),
            ),
      ];
    } catch (_) {
      return const [];
    }
  }

  Future<int?> _uptimeMs() async {
    if (_hasProcFs) {
      try {
        return parseUptimeMs(await File('/proc/uptime').readAsString());
      } catch (_) {}
    }
    return null;
  }
}
