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
    String? ple;
    String? dflash2;
    String? eagle3;
    for (final sibling in siblingPaths) {
      if (_normalize(sibling) == normalizedModel) continue;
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

  static String _normalize(String path) =>
      path.replaceAll('\\', '/').toLowerCase();

  static String _basename(String path) {
    final cleaned = path.replaceAll('\\', '/');
    final index = cleaned.lastIndexOf('/');
    return index < 0 ? cleaned : cleaned.substring(index + 1);
  }
}
