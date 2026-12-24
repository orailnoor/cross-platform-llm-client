import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/resources/metrics_parsers.dart';

void main() {
  group('parseProcStatCpu + cpuUsagePct', () {
    test('parses aggregate cpu line', () {
      const s = 'cpu  100 10 50 800 5 0 5 0 0 0\ncpu0 1 2 3 4 5 6 7 8\n';
      final c = parseProcStatCpu(s)!;
      expect(c.user, 100);
      expect(c.idle, 800);
      expect(c.total, 100 + 10 + 50 + 800 + 5 + 0 + 5);
      expect(c.busy, c.total - 800 - 5);
    });
    test('usage between samples', () {
      final a = CpuSample(user: 100, idle: 800);
      final b = CpuSample(user: 150, idle: 850); // +50 busy, +50 idle
      expect(cpuUsagePct(a, b), closeTo(50, 0.001));
      expect(cpuUsagePct(a, a), isNull);
    });
  });

  test('parseMeminfo', () {
    const s = 'MemTotal:       16000000 kB\nMemFree:         4000000 kB\nMemAvailable:    8000000 kB\nBuffers:          100000 kB\nCached:          2000000 kB\n';
    final m = parseMeminfo(s);
    expect(m.totalMb, closeTo(16000000 ~/ 1024, 1));
    expect(m.effectiveFreeMb, closeTo(8000000 ~/ 1024, 1)); // prefers MemAvailable
  });

  test('parseLoadavg1', () {
    expect(parseLoadavg1('0.52 0.58 0.59 1/234 5678'), closeTo(0.52, 0.001));
    expect(parseLoadavg1(''), isNull);
  });

  test('parseUptimeMs', () {
    expect(parseUptimeMs('12345.67 99999.0'), 12345670);
  });

  test('parseDf', () {
    const s = '''Filesystem     1024-blocks    Used Available Capacity Mounted on
/dev/sda1        100000000 40000000  60000000      40% /
//nas/share       50000000 10000000  40000000      20% /mnt/nas''';
    final d = parseDf(s);
    expect(d.length, 2);
    expect(d[0].mount, '/');
    expect(d[0].totalMb, 100000000 ~/ 1024);
    expect(d[0].freeMb, 60000000 ~/ 1024);
    expect(d[1].mount, '/mnt/nas');
  });

  test('parseNvidiaSmiCsv', () {
    const s = 'NVIDIA GeForce RTX 4090, 24564, 20000, 35, 52\n';
    final g = parseNvidiaSmiCsv(s).single;
    expect(g.name, 'NVIDIA GeForce RTX 4090');
    expect(g.vramTotalMb, 24564);
    expect(g.vramFreeMb, 20000);
    expect(g.usagePct, 35);
    expect(g.tempC, 52);
  });

  test('diskKindFor', () {
    expect(diskKindFor('//nas/share', '/mnt/x'), 'nas-smb');
    expect(diskKindFor('nas:/export', '/mnt/x'), 'nas-nfs');
    expect(diskKindFor('/dev/sda1', '/mnt/data'), 'nas');
    expect(diskKindFor('/dev/sda1', '/'), 'local');
  });
}
