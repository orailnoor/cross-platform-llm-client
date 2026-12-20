import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/tarkh_model_files.dart';

void main() {
  test('finds PLE table and DFLASH-2 drafter next to the model', () {
    final files = TarkhModelFiles.resolve(
      modelPath: '/models/Qwen4-35B-A3B-Tarkh-v2-M.tarkh',
      siblingPaths: const [
        '/models/Qwen4-35B-A3B-Tarkh-v2-M.tarkh',
        '/models/qwen4_ple.tarkh',
        '/models/qwen4-35b-dflash2-tarkh-v2.5.pack',
        '/models/mmproj-Qwen4-35B-A3B-Q8_0.gguf',
        '/models/Bonsai-1.7B-Q1_0.gguf',
      ],
    );
    expect(files.modelPath, '/models/Qwen4-35B-A3B-Tarkh-v2-M.tarkh');
    expect(files.plePath, '/models/qwen4_ple.tarkh');
    expect(files.draftPath, '/models/qwen4-35b-dflash2-tarkh-v2.5.pack');
    expect(files.hasDrafter, isTrue);
  });

  test('falls back to an EAGLE-3 drafter', () {
    final files = TarkhModelFiles.resolve(
      modelPath: '/models/MiniCPM5-15B.tarkh',
      siblingPaths: const [
        '/models/MiniCPM5-15B.tarkh',
        '/models/minicpm5-eagle3.bin',
      ],
    );
    expect(files.plePath, isNull);
    expect(files.draftPath, '/models/minicpm5-eagle3.bin');
  });

  test('never attaches a drafter from another model family', () {
    final files = TarkhModelFiles.resolve(
      modelPath: '/models/Qwen4-35B-A3B-Tarkh-v2-M.tarkh',
      siblingPaths: const [
        '/models/Qwen4-35B-A3B-Tarkh-v2-M.tarkh',
        '/models/inkling2-mini-dflash2-tarkh-v2.pack',
        '/models/qwen4-35b-dflash2-tarkh-v2.5.pack',
      ],
    );
    expect(files.draftPath, '/models/qwen4-35b-dflash2-tarkh-v2.5.pack');
  });

  test('never picks the main model or unrelated files as companions', () {
    final files = TarkhModelFiles.resolve(
      modelPath: '/models/Inkling-2-Mini-Tarkh-v2.tarkh',
      siblingPaths: const [
        '/models/Inkling-2-Mini-Tarkh-v2.tarkh',
        '/models/taesd.safetensors',
        '/models/mmproj-Qwen4-35B-A3B-Q8_0.gguf',
      ],
    );
    expect(files.plePath, isNull);
    expect(files.draftPath, isNull);
    expect(files.hasDrafter, isFalse);
  });
}
