import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/system_ai_service.dart';

const MethodChannel _channel =
    MethodChannel('com.orailnoor.privatelm/system_ai');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(_channel, null);
  });

  Future<void> sendNativeCall(String method, Object? arguments) async {
    final data = const StandardMethodCodec()
        .encodeMethodCall(MethodCall(method, arguments));
    await messenger.handlePlatformMessage(_channel.name, data, (_) {});
  }

  test('availability parses the native payload', () async {
    messenger.setMockMethodCallHandler(_channel, (call) async {
      expect(call.method, 'availability');
      return <String, Object?>{
        'available': true,
        'downloadable': false,
        'engineName': 'Gemini Nano',
        'status': 'available',
      };
    });

    final service = SystemAiService();
    final availability = await service.refreshAvailability();

    expect(availability.available, isTrue);
    expect(availability.engineName, 'Gemini Nano');
    expect(availability.label, 'Gemini Nano ready');
  });

  test('missing native bridge degrades to unavailable', () async {
    final service = SystemAiService();
    final availability = await service.refreshAvailability();

    expect(availability.available, isFalse);
    expect(availability.reason, contains('bridge'));
  });

  test('generate forwards streamed tokens and returns the full text', () async {
    messenger.setMockMethodCallHandler(_channel, (call) async {
      if (call.method == 'availability') {
        return <String, Object?>{
          'available': true,
          'engineName': 'Gemini Nano',
        };
      }
      if (call.method == 'generate') {
        expect(call.arguments['prompt'], 'Sag Hallo');
        expect(call.arguments['history'], isA<List<dynamic>>());
        await sendNativeCall('onToken', 'Hallo ');
        await sendNativeCall('onToken', 'Welt');
        return 'Hallo Welt';
      }
      return null;
    });

    final service = SystemAiService();
    service.onInit();
    await service.refreshAvailability();
    final tokens = <String>[];
    final text = await service.generate(
      prompt: 'Sag Hallo',
      conversationHistory: const [
        {'role': 'user', 'content': 'Hi'},
        {'role': 'assistant', 'content': 'Hallo!'},
      ],
      onToken: tokens.add,
    );

    expect(text, 'Hallo Welt');
    expect(tokens, ['Hallo ', 'Welt']);
    expect(service.isGenerating.value, isFalse);
  });

  test('generate refuses when the model is unavailable', () async {
    messenger.setMockMethodCallHandler(_channel, (call) async {
      return <String, Object?>{
        'available': false,
        'engineName': 'Gemini Nano',
        'reason': 'nicht unterstützt',
      };
    });

    final service = SystemAiService();
    await service.refreshAvailability();
    final text = await service.generate(prompt: 'Hallo');

    expect(text, startsWith('ERROR:'));
    expect(text, contains('nicht unterstützt'));
  });

  test('platform engine name follows the platform', () {
    final service = SystemAiService();
    expect(service.platformEngineName, 'Gemini Nano');

    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    expect(service.platformEngineName, 'Apple Intelligence');
  });
}
