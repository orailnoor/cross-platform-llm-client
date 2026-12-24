/// Zugehörige Dateien eines Tarkh-Modells (PLE-Tabelle, Draft-Modell).
///
/// Tarkh-Modelle bestehen oft aus mehreren Dateien:
///   - `*.tarkh`        Hauptmodell (Qwen4, Inkling, MiniCPM5, …)
///   - `qwen4_ple.tarkh` PLE-Tabelle für Qwen4
///   - `*.pack` / `*.bin` DFLASH-2- oder EAGLE-3-Drafter (Speed)
class TarkhModelFiles {
  final String modelPath;
  final String? plePath;
  final String? draftPath;

  const TarkhModelFiles({
    required this.modelPath,
    this.plePath,
    this.draftPath,
  });

  bool get hasDrafter => draftPath != null;

  /// Findet PLE-Tabelle und Drafter neben [modelPath].
  static TarkhModelFiles resolve({
    required String modelPath,
    required Iterable<String> siblingPaths,
  }) {
    final normalizedModel = _normalize(modelPath);
    final family = _family(modelPath);
    String? ple;
    String? dflash2;
    String? eagle3;
    for (final sibling in siblingPaths) {
      if (_normalize(sibling) == normalizedModel) continue;
      // Begleitdateien müssen zur selben Modellfamilie gehören – ein
      // Qwen4-Modell darf z. B. nie den Inkling-Drafter bekommen.
      final siblingFamily = _family(sibling);
      if (family != null && siblingFamily != null && family != siblingFamily) {
        continue;
      }
      final lower = _basename(sibling).toLowerCase();
      if (ple == null && lower.endsWith('.tarkh') && lower.contains('ple')) {
        ple = sibling;
      } else if (dflash2 == null &&
          lower.endsWith('.pack') &&
          lower.contains('dflash2')) {
        dflash2 = sibling;
      } else if (eagle3 == null &&
          (lower.endsWith('.pack') || lower.endsWith('.bin')) &&
          lower.contains('eagle3')) {
        eagle3 = sibling;
      }
    }
    return TarkhModelFiles(
      modelPath: modelPath,
      plePath: ple,
      draftPath: dflash2 ?? eagle3,
    );
  }

  /// Modellfamilie aus dem Dateinamen (qwen4, inkling, minicpm5, nanbeige).
  static String? _family(String path) {
    final lower = _basename(path).toLowerCase();
    if (lower.contains('qwen4') ||
        lower.contains('qwen-4') ||
        lower.contains('qwen_4')) {
      return 'qwen4';
    }
    if (lower.contains('minicpm5') ||
        lower.contains('minicpm-5') ||
        lower.contains('minicpm_5')) {
      return 'minicpm5';
    }
    if (lower.contains('inkling')) return 'inkling';
    if (lower.contains('nanbeige')) return 'nanbeige';
    return null;
  }

  static String _normalize(String path) =>
      path.replaceAll('\\', '/').toLowerCase();

  static String _basename(String path) {
    final cleaned = path.replaceAll('\\', '/');
    final index = cleaned.lastIndexOf('/');
    return index < 0 ? cleaned : cleaned.substring(index + 1);
  }
}
