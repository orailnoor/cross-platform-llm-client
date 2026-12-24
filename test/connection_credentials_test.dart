import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:hive/hive.dart';
import 'package:privatelm/controllers/cloud_model_controller.dart';
import 'package:privatelm/controllers/settings_controller.dart';
import 'package:privatelm/core/constants.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/runtimes/engines/tarkh_engine.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // These integration tests use only an HTTP server bound to localhost.
  // Flutter's widget test override intentionally returns 400 for every HTTP
  // request, so restore the platform client for this test isolate.
  final widgetHttpOverride = HttpOverrides.current;
  setUpAll(() {
    HttpOverrides.global = null;
  });
  tearDownAll(() {
    HttpOverrides.global = widgetHttpOverride;
  });
  late Directory dir;
  late HiveService hive;
  late SettingsController settings;
  late CloudModelController cloud;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('connection_credentials_test');
    Hive.init(dir.path);
    Get.testMode = true;
    hive = Get.put(await HiveService().init());
    settings = Get.put(SettingsController());
    cloud = Get.put(CloudModelController());
  });

  tearDown(() async {
    Get.reset();
    await Hive.close();
    await dir.delete(recursive: true);
  });

  test('unsaved API key remains only with the same canonical draft base', () {
    cloud.beginNewCustomProfile();
    cloud.customBaseUrlController.text = 'http://example.test/first/v1';
    cloud.customApiKeyController.text = 'fresh-unsaved-key';
    cloud.customModelController.text = 'first-model';
    cloud.customBaseUrlController.text =
        'http://example.test/first/v1/chat/completions/';
    expect(cloud.customApiKeyController.text, 'fresh-unsaved-key');
    expect(cloud.customModelController.text, 'first-model');

    // Reverse proxies may serve unrelated providers at different paths.
    cloud.customBaseUrlController.text = 'http://example.test/second/v1';
    expect(cloud.customApiKeyController.text, isEmpty);
    expect(cloud.customModelController.text, isEmpty);
  });

  test('changing an unsaved endpoint cannot send its token to another server',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    String? authorization;
    server.listen((request) async {
      authorization = request.headers.value(HttpHeaders.authorizationHeader);
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({
        'data': [
          {'id': 'second-model'}
        ]
      }));
      await request.response.close();
    });
    cloud.beginNewCustomProfile();
    cloud.customBaseUrlController.text = 'http://example.test/first/v1';
    cloud.customApiKeyController.text = 'fresh-unsaved-key';
    cloud.customBaseUrlController.text = 'http://127.0.0.1:${server.port}/v1';
    await cloud.discoverCustomModels();
    expect(authorization, isNull);
    expect(cloud.customDiscoveredModels, ['second-model']);
  });

  test('saved custom profile switches URL and key together', () async {
    await settings.setCustomCloudConfig(
        name: 'A', baseUrl: 'http://a.test/v1', apiKey: 'key-a', model: 'a');
    settings.beginNewCustomCloudProfile();
    await settings.setCustomCloudConfig(
        name: 'B', baseUrl: 'http://b.test/v1', apiKey: 'key-b', model: 'b');

    final seen = <(String?, String?)>[];
    void readCurrent() => seen.add((
          hive.getSetting<String>(AppConstants.keyCustomCloudBaseUrl),
          hive.getSetting<String>(AppConstants.keyCustomCloudKey),
        ));
    final subscription = hive.settingsBox.watch().listen((_) => readCurrent());
    final switchProfile = settings.selectCustomCloudProfile(0);
    readCurrent();
    await switchProfile;
    readCurrent();
    await Future<void>.delayed(Duration.zero);
    await subscription.cancel();
    expect(seen, isNotEmpty);
    expect(
        seen.every((pair) =>
            pair == ('http://a.test/v1', 'key-a') ||
            pair == ('http://b.test/v1', 'key-b')),
        isTrue);
    expect(seen.last, ('http://a.test/v1', 'key-a'));
  });

  test('Tarkh model list keeps its captured credential during server switch',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final arrived = Completer<void>();
    final releaseResponse = Completer<void>();
    String? authorization;
    server.listen((request) async {
      authorization = request.headers.value(HttpHeaders.authorizationHeader);
      arrived.complete();
      await releaseResponse.future;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({
        'data': [
          {'id': 'a'}
        ]
      }));
      await request.response.close();
    });
    final url = 'http://127.0.0.1:${server.port}';
    await hive.settingsBox.putAll({
      AppConstants.keyTarkhServerUrl: url,
      AppConstants.keyTarkhServerKey: 'key-a',
      AppConstants.keyTarkhModelId: 'a',
    });
    final initial = TarkhEngine.shared.connectionSnapshot;
    final probe = TarkhEngine(baseUrl: initial.baseUrl, apiKey: initial.apiKey);
    final listRequest = probe.models();
    await arrived.future.timeout(const Duration(seconds: 2));
    await hive.settingsBox.putAll({
      AppConstants.keyTarkhServerUrl: 'http://other.test:8080',
      AppConstants.keyTarkhServerKey: 'key-b',
      AppConstants.keyTarkhModelId: 'b',
    });
    releaseResponse.complete();
    expect(await listRequest, ['a']);
    expect(authorization, 'Bearer key-a');
    expect(TarkhEngine.shared.connectionSnapshot, isNot(initial));
    expect(TarkhEngine.savedRemoteConnection(hive).apiKey, 'key-b');
  });
}
