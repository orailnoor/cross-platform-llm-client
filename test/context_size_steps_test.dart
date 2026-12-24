import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/core/constants.dart';

void main() {
  test('GGUF context stops reach a 1M window', () {
    expect(AppConstants.ggufContextSizeSteps.first, 512);
    expect(AppConstants.ggufContextSizeSteps.last, 1048576);
    expect(AppConstants.ggufContextSizeSteps, contains(8192));
    expect(AppConstants.ggufContextSizeSteps, contains(131072));
  });

  test('LiteRT stays capped at 4096', () {
    final steps = AppConstants.contextSizeSteps(liteRt: true);
    expect(steps.last, AppConstants.liteRtMaxContextSize);
    expect(
      AppConstants.closestContextSize(1048576, liteRt: true),
      4096,
    );
  });

  test('max token steps mirror the context steps', () {
    expect(AppConstants.maxTokensSteps(liteRt: false),
        AppConstants.ggufContextSizeSteps);
    expect(AppConstants.maxTokensSteps(liteRt: true),
        AppConstants.contextSizeSteps(liteRt: true));
    expect(AppConstants.maxTokensSteps(liteRt: false).last, 1048576);
    expect(AppConstants.maxTokensSteps(liteRt: true).last,
        AppConstants.liteRtMaxContextSize);
  });

  test('closest stop prefers the larger value on a tie', () {
    // 12288 sits halfway between 8192 and 16384.
    expect(AppConstants.closestContextSize(12288, liteRt: false), 16384);
    expect(AppConstants.closestContextSize(20000, liteRt: false), 16384);
    expect(AppConstants.closestContextSize(100000, liteRt: false), 131072);
    expect(AppConstants.closestContextSize(2000000, liteRt: false), 1048576);
  });

  test('formats context stops', () {
    expect(AppConstants.formatContextTokens(512), '512');
    expect(AppConstants.formatContextTokens(8192), '8K');
    expect(AppConstants.formatContextTokens(131072), '128K');
    expect(AppConstants.formatContextTokens(1048576), '1M');
  });
}
