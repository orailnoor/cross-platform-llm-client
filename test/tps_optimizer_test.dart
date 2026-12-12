import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/tps_optimizer_service.dart';

void main() {
  TpsProfile profile({
    double localRamGb = 15,
    double workerRamGb = 0,
    int maxSafeContext = 16384,
    bool desktop = true,
    int cores = 8,
    bool gpuSelected = false,
  }) =>
      TpsOptimizerService.computeProfile(
        localRamGb: localRamGb,
        workerRamGb: workerRamGb,
        maxSafeContext: maxSafeContext,
        desktop: desktop,
        cores: cores,
        gpuSelected: gpuSelected,
        reason: 'test',
      );

  group('TpsOptimizer context policy', () {
    test('15 GB phone picks a 4K-step context within the safe cap', () {
      // 15 GB * 25% = 3.75 GB KV budget / 0.08 GB per 1K = ~46K -> capped.
      expect(profile(maxSafeContext: 16384).contextSize, 16384);
    });

    test('low-RAM device keeps a small context', () {
      // 4 GB * 25% = 1 GB -> ~12K, but the device caps at 2048.
      expect(profile(localRamGb: 4, maxSafeContext: 2048).contextSize, 2048);
    });

    test('context follows RAM pressure down', () {
      // 2 GB * 25% = 0.5 GB -> ~6K -> largest step <= 6K is 4096.
      expect(profile(localRamGb: 2, maxSafeContext: 32768).contextSize, 4096);
    });

    test('cluster workers raise the context the same way RAM does', () {
      final alone = profile(localRamGb: 2, maxSafeContext: 32768);
      final helped = profile(
          localRamGb: 2, workerRamGb: 14, maxSafeContext: 32768);
      expect(helped.contextSize, greaterThan(alone.contextSize));
      expect(helped.totalRamGb, closeTo(16, 1e-9));
    });

    test('never drops below the 1024 floor', () {
      expect(profile(localRamGb: 0.2, maxSafeContext: 32768).contextSize,
          greaterThanOrEqualTo(1024));
    });
  });

  group('TpsOptimizer threads / GPU policy', () {
    test('desktop threads follow the measured sweet spot', () {
      // 8 logical cores: 6 threads best (2.78 TPS), 8 collapses (0.29 TPS).
      expect(profile(desktop: true, cores: 8).threads, 6);
      // 12c/24t box: 9 threads best (32.8 TPS), 24 collapses.
      expect(profile(desktop: true, cores: 24).threads, 9);
      expect(profile(desktop: true, cores: 4).threads, 2);
    });

    test('phones keep the native auto choice', () {
      expect(profile(desktop: false, cores: 8).threads, 0);
    });

    test('GPU layers follow the user selection', () {
      expect(profile(gpuSelected: true).gpuLayers, -1);
      expect(profile(gpuSelected: false).gpuLayers, 0);
    });
  });

  group('TpsProfile serialization', () {
    test('round-trips the fields the UI needs', () {
      final p = profile(workerRamGb: 8, gpuSelected: true);
      final json = p.toJson();
      expect(json['contextSize'], p.contextSize);
      expect(json['threads'], p.threads);
      expect(json['gpuLayers'], -1);
      expect(json['ramGbWorkers'], 8);
      expect(p.toString(), contains('workers'));
    });
  });
}
