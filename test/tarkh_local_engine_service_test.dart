import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/tarkh_local_engine_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.orailnoor.privatelm/tarkh_engine');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(channel, null);
  });

  test('start returns the native port and marks the engine running', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'start');
      final args = call.arguments as Map;
      expect(args['modelPath'], '/models/test.gguf');
      expect(args['threads'], 2);
      return {'port': 8091, 'binary': 'libquanta_core.so'};
    });
    final service = TarkhLocalEngineService();
    final port =
        await service.start(modelPath: '/models/test.gguf', threads: 2);
    expect(port, 8091);
    expect(service.running.value, isTrue);
    expect(service.port.value, 8091);
  });

  test('refresh reads the running state and engine output', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'status');
      return {'running': false, 'port': null, 'output': 'letzte Zeile'};
    });
    final service = TarkhLocalEngineService();
    await service.refresh();
    expect(service.running.value, isFalse);
    expect(service.port.value, isNull);
    expect(service.lastOutput.value, 'letzte Zeile');
  });

  test('stop clears the running state', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'stop');
      return true;
    });
    final service = TarkhLocalEngineService();
    await service.stop();
    expect(service.running.value, isFalse);
    expect(service.port.value, isNull);
  });

  test('platform errors are surfaced', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(code: 'tarkh_start_failed', message: 'kaputt');
    });
    final service = TarkhLocalEngineService();
    final port = await service.start(modelPath: '/x');
    expect(port, isNull);
    expect(service.running.value, isFalse);
    expect(service.lastError.value, 'kaputt');
  });
}
