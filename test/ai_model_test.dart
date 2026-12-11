import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/core/constants.dart';
import 'package:privatelm/models/ai_model.dart';

void main() {
  group('Nanbeige model catalog', () {
    test('ships Nanbeige 4.2 3B GGUFs with the nanbeige template', () {
      final models = AppConstants.availableModels
          .where((m) => (m['name'] ?? '').contains('Nanbeige'))
          .toList();
      expect(models.length, greaterThanOrEqualTo(4));
      expect(
        models.any((m) => (m['filename'] ?? '').contains('Nanbeige4.3-3B')),
        isTrue,
      );
      expect(models.every((m) => m['template'] == 'nanbeige'), isTrue);
      expect(
        models.every(
          (m) => (m['url'] ?? '').contains('Nanbeige_Nanbeige4.2-3B-GGUF'),
        ),
        isTrue,
      );
    });
  });

  group('AiModel.hasVisionMarker', () {
    test('does not classify text-only Gemma 4 bundles as vision models', () {
      expect(
        AiModel.hasVisionMarker('Gemma-4-E2B-Abliterated.litertlm'),
        isFalse,
      );
    });

    test('recognizes unambiguous vision model markers', () {
      expect(AiModel.hasVisionMarker('Qwen2-VL-Instruct.litertlm'), isTrue);
      expect(AiModel.hasVisionMarker('LLaVA-Next.litertlm'), isTrue);
      expect(AiModel.hasVisionMarker('mobile-vision-model.litertlm'), isTrue);
    });
  });
}
