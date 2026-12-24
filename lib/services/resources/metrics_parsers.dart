/// Pure parsers for OS metric sources (no I/O) — unit-testable.
/// Linux `/proc`, `df`, `nvidia-smi` output, etc.
library;

/// Snapshot of CPU counters from `/proc/stat` first `cpu ` line.
class CpuSample {
  final int user, nice, system, idle, iowait, irq, softirq, steal;

  const CpuSample({
    this.user = 0,
    this.nice = 0,
    this.system = 0,
    this.idle = 0,
    this.iowait = 0,
    this.irq = 0,
    this.softirq = 0,
    this.steal = 0,
  });

  int get total =>
      user + nice + system + idle + iowait + irq + softirq + steal;
  int get busy => total - idle - iowait;
}

/// Parse the aggregate `cpu ` line of `/proc/stat`. Returns null if absent.
CpuSample? parseProcStatCpu(String content) {
  for (final line in content.split('\n')) {
    if (line.startsWith('cpu ')) {
      final parts = line.trim().split(RegExp(r'\s+'));
      // parts[0]=='cpu', then user nice system idle iowait irq softirq steal
      int at(int i) => i < parts.length ? (int.tryParse(parts[i]) ?? 0) : 0;
      return CpuSample(
        user: at(1),
        nice: at(2),
        system: at(3),
        idle: at(4),
        iowait: at(5),
        irq: at(6),
        softirq: at(7),
        steal: at(8),
      );
    }
  }
  return null;
}

/// CPU usage % between two samples (0..100); null if totals didn't advance.
double? cpuUsagePct(CpuSample prev, CpuSample cur) {
  final dt = cur.total - prev.total;
  if (dt <= 0) return null;
  final db = cur.busy - prev.busy;
  return (db / dt * 100).clamp(0, 100).toDouble();
}

/// `/proc/meminfo` → MB. Keys are kB. Returns total + available + free.
class MemInfo {
  final int totalMb;
  final int freeMb; // MemFree
  final int availableMb; // MemAvailable if present else MemFree
  final int buffersMb;
  final int cachedMb;

  const MemInfo({
    this.totalMb = 0,
    this.freeMb = 0,
    this.availableMb = 0,
    this.buffersMb = 0,
    this.cachedMb = 0,
  });

  /// What we report as "free": MemAvailable when known (kernel's estimate).
  int get effectiveFreeMb => availableMb > 0 ? availableMb : freeMb;
}

MemInfo parseMeminfo(String content) {
  int kb(String key) {
    final re = RegExp('^$key:\\s+(\\d+)', multiLine: true);
    final m = re.firstMatch(content);
    return m == null ? 0 : (int.tryParse(m.group(1)!) ?? 0);
  }

  final total = kb('MemTotal') ~/ 1024;
  final free = kb('MemFree') ~/ 1024;
  final avail = kb('MemAvailable') ~/ 1024;
  return MemInfo(
    totalMb: total,
    freeMb: free,
    availableMb: avail > 0 ? avail : free,
    buffersMb: kb('Buffers') ~/ 1024,
    cachedMb: kb('Cached') ~/ 1024,
  );
}

/// `/proc/loadavg` first field.
double? parseLoadavg1(String content) {
  final s = content.trim();
  if (s.isEmpty) return null;
  return double.tryParse(s.split(RegExp(r'\s+')).first);
}

/// `/proc/uptime` first field → ms.
int? parseUptimeMs(String content) {
  final s = content.trim();
  if (s.isEmpty) return null;
  final sec = double.tryParse(s.split(RegExp(r'\s+')).first);
  return sec == null ? null : (sec * 1000).round();
}

class DiskSample {
  final String mount;
  final String device;
  final int totalMb;
  final int freeMb;

  const DiskSample({
    required this.mount,
    required this.device,
    required this.totalMb,
    required this.freeMb,
  });
}

/// Parse `df -P -k` output (POSIX, 1024-byte blocks). Skips header; one
/// entry per filesystem. Fields: device, blocks, used, available, cap%, mount.
List<DiskSample> parseDf(String content) {
  final out = <DiskSample>[];
  final lines = content.split('\n');
  for (var i = 1; i < lines.length; i++) {
    final line = lines[i].trim();
    if (line.isEmpty) continue;
    final f = line.split(RegExp(r'\s+'));
    if (f.length < 6) continue;
    final totalKb = int.tryParse(f[1]) ?? 0;
    final availKb = int.tryParse(f[3]) ?? 0;
    // mount may contain spaces → rejoin tail
    final mount = f.sublist(5).join(' ');
    out.add(DiskSample(
      device: f[0],
      mount: mount,
      totalMb: totalKb ~/ 1024,
      freeMb: availKb ~/ 1024,
    ));
  }
  return out;
}

/// Parse `nvidia-smi --query-gpu=name,memory.total,memory.free,utilization.gpu,temperature.gpu
/// --format=csv,noheader,nounits`. Missing numeric fields → null.
class NvidiaGpu {
  final String name;
  final int? vramTotalMb;
  final int? vramFreeMb;
  final double? usagePct;
  final double? tempC;

  const NvidiaGpu({
    required this.name,
    this.vramTotalMb,
    this.vramFreeMb,
    this.usagePct,
    this.tempC,
  });
}

List<NvidiaGpu> parseNvidiaSmiCsv(String content) {
  final out = <NvidiaGpu>[];
  for (final raw in content.split('\n')) {
    final line = raw.trim();
    if (line.isEmpty) continue;
    final f = line.split(',').map((s) => s.trim()).toList();
    if (f.isEmpty) continue;
    num? numAt(int i) => i < f.length ? num.tryParse(f[i]) : null;
    out.add(NvidiaGpu(
      name: f[0],
      vramTotalMb: numAt(1)?.round(),
      vramFreeMb: numAt(2)?.round(),
      usagePct: numAt(3)?.toDouble(),
      tempC: numAt(4)?.toDouble(),
    ));
  }
  return out;
}

/// Mount-kind heuristic for `df` device strings.
String diskKindFor(String device, String mount) {
  final d = device.toLowerCase();
  final m = mount.toLowerCase();
  if (d.startsWith('//') || d.contains('smb') || m.contains('cifs') || m.contains('smb')) {
    return 'nas-smb';
  }
  if (d.contains('nfs') || m.contains('nfs') || d.contains(':')) return 'nas-nfs';
  if (m.startsWith('/mnt/') || m.startsWith('/media/') || m.startsWith('/run/media/') ||
      m.startsWith('/share/') || m.startsWith('/volume') || m.contains('cachedev')) {
    return 'nas'; // unknown removable/mounted share / NAS volume
  }
  return 'local';
}
