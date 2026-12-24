import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:hive/hive.dart';
import 'package:privatelm/core/constants.dart';
import 'package:privatelm/services/app_log_service.dart';
import 'package:privatelm/services/cloud_service.dart';
import 'package:privatelm/services/hive_service.dart';

String _chunk(String token, {String? finish}) => 'data: ${jsonEncode({
          'choices': [
            {
              'delta': {'content': token},
              'finish_reason': finish,
            },
          ],
        })}\n\n';

void main() {
  late Directory dir;
  late HttpServer server;
  late CloudService cloud;
  late HiveService hive;
  String? requestPath;
  String? requestAuthorization;
  Map<String, dynamic>? requestBody;
  // What the fake provider streams back for the next request.
  late Future<void> Function(HttpResponse res) respond;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('cloud_test');
    Hive.init(dir.path);
    hive = await HiveService().init();
    requestPath = null;
    requestAuthorization = null;
    requestBody = null;
    Get.put(hive);
    Get.put(AppLogService());

    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      requestPath = req.uri.path;
      requestAuthorization = req.headers.value(HttpHeaders.authorizationHeader);
      requestBody = jsonDecode(
        await utf8.decoder.bind(req).join(),
      ) as Map<String, dynamic>;
      req.response.headers.contentType = ContentType(
        'text',
        'event-stream',
        charset: 'utf-8',
      );
      await respond(req.response);
    });

    await hive.setSetting(AppConstants.keyCloudProvider, 'custom');
    await hive.setSetting(
      AppConstants.keyCustomCloudBaseUrl,
      'http://127.0.0.1:${server.port}',
    );
    await hive.setSetting(AppConstants.keyCustomCloudKey, 'test-key');
    await hive.setSetting(AppConstants.keyCustomCloudModel, 'test-model');
    cloud = CloudService();
  });

  tearDown(() async {
    CloudService.streamIdleTimeout = const Duration(seconds: 60);
    await server.close(force: true);
    Get.reset();
    await Hive.deleteFromDisk();
    await dir.delete(recursive: true);
  });

  Future<String> send(List<String> tokens) => cloud.sendMessage(
        messages: [
          {'role': 'user', 'content': 'hi'},
        ],
        onToken: tokens.add,
      );

  test('a complete stream returns the text', () async {
    respond = (res) async {
      res.write(_chunk('Hello '));
      res.write(_chunk('world', finish: 'stop'));
      res.write('data: [DONE]\n\n');
      await res.close();
    };
    final tokens = <String>[];
    expect(await send(tokens), 'Hello world');
    expect(tokens.join(), 'Hello world');
  });

  test(
    'custom local server needs no API key and accepts a full endpoint',
    () async {
      await hive.setSetting(
        AppConstants.keyCustomCloudBaseUrl,
        'http://127.0.0.1:${server.port}/v1/chat/completions/',
      );
      await hive.setSetting(AppConstants.keyCustomCloudKey, '');
      respond = (res) async {
        res.write(_chunk('Local model', finish: 'stop'));
        res.write('data: [DONE]\n\n');
        await res.close();
      };
      expect(cloud.isConfigured, isTrue);
      expect(await send([]), 'Local model');
      expect(requestPath, '/v1/chat/completions');
      expect(requestAuthorization, isNull);
      expect(requestBody?['model'], 'test-model');
    },
  );

  test(
    'JSON response to stream request is reused without another generation',
    () async {
      var count = 0;
      respond = (res) async {
        count++;
        res.headers.contentType = ContentType.json;
        res.write(
          jsonEncode({
            'choices': [
              {
                'message': {'content': 'One response'},
              },
            ],
          }),
        );
        await res.close();
      };
      final tokens = <String>[];
      expect(await send(tokens), 'One response');
      expect(tokens, ['One response']);
      expect(count, 1);
    },
  );

  test('an error event mid-stream is reported, not shown as a reply', () async {
    respond = (res) async {
      res.write(_chunk('Partial '));
      res.write(
        'data: ${jsonEncode({
              'error': {'message': 'Rate limit exceeded'},
            })}\n\n',
      );
      await res.close();
    };
    final result = await send([]);
    expect(result, startsWith('Partial'));
    expect(result, contains('Rate limit exceeded'));
  });

  test('an error event before any text is an ERROR', () async {
    respond = (res) async {
      res.write('data: ${jsonEncode({'error': 'upstream failed'})}\n\n');
      await res.close();
    };
    expect(await send([]), startsWith('ERROR:'));
  });

  test('a stream that ends without [DONE] is marked as cut off', () async {
    respond = (res) async {
      res.write(_chunk('Half an answer'));
      await res.close();
    };
    final result = await send([]);
    expect(result, startsWith('Half an answer'));
    expect(result, contains('cut off'));
  });

  test('an empty stream is an ERROR, not a blank reply', () async {
    respond = (res) async {
      res.write('data: [DONE]\n\n');
      await res.close();
    };
    expect(await send([]), startsWith('ERROR:'));
  });

  test('a stalled stream times out instead of hanging', () async {
    CloudService.streamIdleTimeout = const Duration(milliseconds: 300);
    respond = (res) async {
      res.write(_chunk('Start'));
      await res.flush(); // ...then nothing more
      await Future.delayed(const Duration(seconds: 5));
    };
    final result = await send([]).timeout(const Duration(seconds: 3));
    expect(result, startsWith('ERROR:'));
    expect(result, contains("didn't respond in time"));
  });

  test('cancel() aborts the stream in progress', () async {
    respond = (res) async {
      res.write(_chunk('Start'));
      await res.flush();
      await Future.delayed(const Duration(seconds: 5));
    };
    final pending = send([]);
    await Future.delayed(const Duration(milliseconds: 200));
    cloud.cancel();
    expect(
      await pending.timeout(const Duration(seconds: 2)),
      startsWith('ERROR:'),
    );
  });
}
