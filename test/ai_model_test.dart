import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/models/ai_model.dart';

void main() {
  group('AiModel.runtimeFromFilename', () {
    test('maps .tarkh to the Tarkh runtime', () {
      expect(
        AiModel.runtimeFromFilename('Inkling-2-Mini-Tarkh-v2.tarkh'),
        AiModel.runtimeTarkh,
      );
    });

    test('keeps GGUF on llama.cpp', () {
      expect(AiModel.runtimeFromFilename('model.gguf'), AiModel.runtimeLlama);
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
