// Standalone OpenAI-compatible Flint server on the PrivateLM bridge
// (libplm_bridge.so). Runs single-node OR as a self-recovering decentralized
// llama.cpp-RPC cluster member. Any node down -> keep running + self-recover;
// re-initialize + re-register only currently-reachable workers and retry.
//
//   LD_LIBRARY_PATH=<libdir> dart run flint_server.dart
//
// Env (all optional):
//   FLINT_MODEL, FLINT_MODEL_ID, FLINT_BRIDGE
//   FLINT_HOST (default 127.0.0.1; 0.0.0.0 for LAN), FLINT_PORT (8081)
//   FLINT_N_THREADS (9; 0=auto), FLINT_N_CTX (8192), FLINT_N_GPU_LAYERS (0; <=0 => -1 when GPU present)
//   FLINT_CLUSTER=ip:port,ip:port   (llama.cpp RPC workers, port 50052)
//   FLINT_CLUSTER_WEIGHTS=w1,w2     (per-worker tensor split weights)
//   FLINT_LOCAL_WEIGHT=1.0          (local share multiplier; bridge-patched)
//   FLINT_REQUIRE_CLUSTER=1         ("works only decentralized": require >=1 reachable worker)
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

typedef NativeProgress = NativeFunction<Void Function(Float)>;
typedef GenStartC = Int32 Function(Pointer<Pointer<Utf8>>, Pointer<Pointer<Utf8>>,
    Int32, Double, Double, Int32, Double, Double, Int32, Int32);
typedef GenStartD = int Function(Pointer<Pointer<Utf8>>, Pointer<Pointer<Utf8>>,
    int, double, double, int, double, double, int, int);
typedef GenTakeC = Int32 Function(Pointer<Utf8>, Int32);
typedef GenTakeD = int Function(Pointer<Utf8>, int);

String s(Pointer<Utf8> p) => p.toDartString();

String _env(String k, String d) => Platform.environment[k] ?? d;
int _envInt(String k, int d) => int.tryParse(Platform.environment[k] ?? '') ?? d;
double _envDouble(String k, double d) =>
    double.tryParse(Platform.environment[k] ?? '') ?? d;
bool _envBool(String k, bool d) {
  final v = Platform.environment[k];
  if (v == null) return d;
  return v == '1' || v.toLowerCase() == 'true' || v.toLowerCase() == 'yes';
}

class Bridge {
  final DynamicLibrary dylib;
  final int Function(Pointer<Utf8>, Pointer<Utf8>, int, int, int,
      Pointer<NativeProgress>) loadStart;
  final int Function() loadState;
  final Pointer<Utf8> Function() loadError;
  final int Function() contextSize;
  final GenStartD genStart;
  final int Function() genState;
  final GenTakeD genTake;
  final int Function() genTokens;
  final Pointer<Utf8> Function() genError;
  final void Function(int) setQuiet;
  final void Function(Pointer<Pointer<Utf8>>, Pointer<Float>, int, double)
      setCluster;
  final void Function() plmStop;
  final void Function() plmFree;
  final int Function() tokensUsed;
  final int Function() bridgeVersion;

  Bridge(this.dylib)
      : loadStart = dylib.lookupFunction<
            Int32 Function(Pointer<Utf8>, Pointer<Utf8>, Int32, Int32, Int32,
                Pointer<NativeProgress>),
            int Function(Pointer<Utf8>, Pointer<Utf8>, int, int, int,
                Pointer<NativeProgress>)>('plm_load_start'),
        loadState = dylib
            .lookupFunction<Int32 Function(), int Function()>('plm_load_state'),
        loadError = dylib
            .lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
                'plm_load_error'),
        contextSize = dylib
            .lookupFunction<Int32 Function(), int Function()>('plm_context_size'),
        genStart = dylib.lookupFunction<GenStartC, GenStartD>(
            'plm_generate_chat_start'),
        genState = dylib
            .lookupFunction<Int32 Function(), int Function()>('plm_generate_state'),
        genTake = dylib.lookupFunction<GenTakeC, GenTakeD>('plm_generate_take'),
        genTokens = dylib
            .lookupFunction<Int32 Function(), int Function()>('plm_generate_tokens'),
        genError = dylib
            .lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
                'plm_generate_error'),
        setQuiet = dylib
            .lookupFunction<Void Function(Int32), void Function(int)>('plm_set_quiet'),
        setCluster = dylib.lookupFunction<
            Void Function(Pointer<Pointer<Utf8>>, Pointer<Float>, Int32, Float),
            void Function(Pointer<Pointer<Utf8>>, Pointer<Float>, int,
                double)>('plm_set_cluster'),
        plmStop = dylib.lookupFunction<Void Function(), void Function()>('plm_stop'),
        plmFree = dylib.lookupFunction<Void Function(), void Function()>('plm_free'),
        tokensUsed = dylib
            .lookupFunction<Int32 Function(), int Function()>('plm_tokens_used'),
        bridgeVersion = dylib
            .lookupFunction<Int32 Function(), int Function()>('plm_version');
}

// ── configuration ──────────────────────────────────────────────────────────
final bridgePath = _env('FLINT_BRIDGE',
    'build/linux/x64/debug/bundle/lib/libplm_bridge.so');
final modelPath = _env('FLINT_MODEL',
    '/home/jonas/Documents/models/Flint-40B-A2.5B-8GB-REAP50-UD-IQ2_XXS.gguf');
final modelId = _env('FLINT_MODEL_ID',
    File(modelPath).uri.pathSegments.last.replaceAll('.gguf', ''));
final nThreads = _envInt('FLINT_N_THREADS', 9); // 0=auto; 9 best on 12c/24t
final nCtx = _envInt('FLINT_N_CTX', 8192);
final nGpuLayers = _envInt('FLINT_N_GPU_LAYERS', 0); // <=0 => -1 when GPU present
final host = _env('FLINT_HOST', '127.0.0.1');
final port = _envInt('FLINT_PORT', 8081);
final localWeight = _envDouble('FLINT_LOCAL_WEIGHT', 1.0);
final requireCluster = _envBool('FLINT_REQUIRE_CLUSTER', false);

final clusterEndpoints = _env('FLINT_CLUSTER', '')
    .split(',')
    .map((e) => e.trim())
    .where((e) => e.isNotEmpty)
    .toList();
final clusterWeights = _env('FLINT_CLUSTER_WEIGHTS', '')
    .split(',')
    .where((e) => e.trim().isNotEmpty)
    .map((e) => double.tryParse(e.trim()) ?? 1.0)
    .toList();

late final Bridge bridge;
bool loaded = false;
bool recovering = false;
List<String> activeWorkers = []; // currently-reachable workers
int recoveries = 0;

// ── cluster helpers ────────────────────────────────────────────────────────
Future<bool> reachable(String endpoint,
    {Duration timeout = const Duration(milliseconds: 400)}) async {
  final hp = endpoint.split(':');
  final h = hp[0];
  final p = hp.length > 1 ? (int.tryParse(hp[1]) ?? 50052) : 50052;
  try {
    final sock = await Socket.connect(h, p, timeout: timeout);
    await sock.close();
    return true;
  } catch (_) {
    return false;
  }
}

/// Re-register ONLY currently-reachable workers. Returns active list.
Future<List<String>> applyCluster() async {
  final reachableWorkers = <String>[];
  final weights = <double>[];
  for (var i = 0; i < clusterEndpoints.length; i++) {
    if (await reachable(clusterEndpoints[i])) {
      reachableWorkers.add(clusterEndpoints[i]);
      weights.add(i < clusterWeights.length ? clusterWeights[i] : 1.0);
    }
  }
  final n = reachableWorkers.length;
  Pointer<Pointer<Utf8>> epPtr = nullptr;
  Pointer<Float> wPtr = nullptr;
  final native = <Pointer<Utf8>>[];
  if (n > 0) {
    epPtr = calloc<Pointer<Utf8>>(n);
    wPtr = calloc<Float>(n);
    for (var i = 0; i < n; i++) {
      final p = reachableWorkers[i].toNativeUtf8();
      native.add(p);
      epPtr[i] = p;
      wPtr[i] = weights[i];
    }
  }
  bridge.setCluster(epPtr, wPtr, n, localWeight);
  for (final p in native) {
    calloc.free(p);
  }
  if (epPtr != nullptr) calloc.free(epPtr);
  if (wPtr != nullptr) calloc.free(wPtr);
  activeWorkers = reachableWorkers;
  return reachableWorkers;
}

Future<bool> loadModel() async {
  final ok = await applyCluster();
  if (requireCluster && clusterEndpoints.isNotEmpty && ok.isEmpty) {
    // "works only decentralized": no reachable worker -> don't claim loaded
    loaded = false;
    return false;
  }
  final pathPtr = modelPath.toNativeUtf8();
  final rc = bridge.loadStart(pathPtr, nullptr, nCtx, nThreads, nGpuLayers, nullptr);
  calloc.free(pathPtr);
  if (rc != 0) {
    loaded = false;
    return false;
  }
  final sw = Stopwatch()..start();
  var st = bridge.loadState();
  while (st == 1 && sw.elapsed.inSeconds < 240) {
    await Future.delayed(const Duration(milliseconds: 100));
    st = bridge.loadState();
  }
  loaded = st == 2;
  if (!loaded) {
    stderr.writeln('[flint-server] load failed state=$st: ${s(bridge.loadError())}');
  }
  return loaded;
}

/// THE RECOVER FUNCTION. Stop + free + re-init + re-register reachable
/// workers + reload model. Safe to call anytime; idempotent.
Future<bool> recover() async {
  if (recovering) return loaded;
  recovering = true;
  recoveries++;
  try {
    bridge.plmStop();
    bridge.plmFree();
    loaded = false;
    return await loadModel();
  } catch (e) {
    stderr.writeln('[flint-server] recover error: $e');
    loaded = false;
    return false;
  } finally {
    recovering = false;
  }
}

// ── generation ──────────────────────────────────────────────────────────────
class GenResult {
  final bool ok;
  final String text;
  final int promptTokens;
  final int completionTokens;
  final String error;
  GenResult(this.ok, this.text, this.promptTokens, this.completionTokens,
      this.error);
}

Future<GenResult> generate(List<Map<String, String>> msgs, int maxTokens,
    {double temperature = 0.7,
    double topP = 0.95,
    int topK = 40,
    double minP = 0.05,
    double repeatPenalty = 1.1}) async {
  if (!loaded) return GenResult(false, '', 0, 0, 'no model loaded');
  final n = msgs.length;
  final rolesPtr = calloc<Pointer<Utf8>>(n);
  final contentsPtr = calloc<Pointer<Utf8>>(n);
  final native = <Pointer<Utf8>>[];
  for (var i = 0; i < n; i++) {
    final r = (msgs[i]['role'] ?? 'user').toNativeUtf8();
    final c = (msgs[i]['content'] ?? '').toNativeUtf8();
    native.add(r);
    native.add(c);
    rolesPtr[i] = r;
    contentsPtr[i] = c;
  }
  final rc = bridge.genStart(rolesPtr, contentsPtr, n, temperature, topP, topK,
      minP, repeatPenalty, 64, maxTokens);
  for (final p in native) {
    calloc.free(p);
  }
  calloc.free(rolesPtr);
  calloc.free(contentsPtr);
  if (rc != 0) {
    return GenResult(false, '', 0, 0, s(bridge.genError()));
  }
  final out = calloc<Uint8>(8192);
  final pieces = <String>[];
  // FIX: never spin forever if the native generation stalls; hard timeout.
  const maxGenMs = 120000;
  final sw = Stopwatch()..start();
  while (true) {
    final len = bridge.genTake(out.cast<Utf8>(), 8192);
    if (len > 0) {
      pieces.add(utf8.decode(out.asTypedList(len), allowMalformed: true));
      continue;
    }
    if (len < 0) break;
    if (bridge.genState() != 1) break; // done (2) or failed (3)
    if (sw.elapsedMilliseconds > maxGenMs) {
      bridge.plmStop();
      break;
    }
    await Future.delayed(const Duration(milliseconds: 10));
  }
  calloc.free(out);
  final genTokens = bridge.genTokens();
  final st = bridge.genState();
  final err = s(bridge.genError());
  final used = bridge.tokensUsed();
  final prompt = used - genTokens;
  if (st == 3) {
    return GenResult(false, pieces.join(), 0, genTokens, err);
  }
  return GenResult(true, pieces.join(), prompt < 0 ? 0 : prompt, genTokens, '');
}

/// generate + on failure: recover() once + retry. Self-healing.
Future<GenResult> generateWithRecovery(
    List<Map<String, String>> msgs, int maxTokens,
    {double temperature = 0.7,
    double topP = 0.95,
    int topK = 40,
    double minP = 0.05,
    double repeatPenalty = 1.1}) async {
  var r = await generate(msgs, maxTokens,
      temperature: temperature,
      topP: topP,
      topK: topK,
      minP: minP,
      repeatPenalty: repeatPenalty);
  if (!r.ok) {
    stderr.writeln('[flint-server] generation failed (${r.error}); recovering…');
    final ok = await recover();
    if (ok) {
      r = await generate(msgs, maxTokens,
          temperature: temperature,
          topP: topP,
          topK: topK,
          minP: minP,
          repeatPenalty: repeatPenalty);
    }
  }
  return r;
}

// ── HTTP ────────────────────────────────────────────────────────────────────
Future<void> main() async {
  bridge = Bridge(DynamicLibrary.open(bridgePath));
  bridge.setQuiet(1);
  stdout.writeln('[flint-server] bridge version: ${bridge.bridgeVersion()}');
  stdout.writeln('[flint-server] model=$modelPath');
  stdout.writeln('[flint-server] cluster=${clusterEndpoints.isEmpty ? "off" : clusterEndpoints} '
      'requireCluster=$requireCluster localWeight=$localWeight');
  await recover(); // initial load (+cluster), through same recover path

  final server = await HttpServer.bind(host, port);
  stdout.writeln('[flint-server] listening on http://$host:$port/v1 '
      'loaded=$loaded workers=$activeWorkers');
  await for (final req in server) {
    _handle(req); // concurrent; native bridge serializes generation; /health never blocked
  }
}

Future<void> _handle(HttpRequest req) async {
  final path = req.uri.path;
  try {
    // health (always available, even if model temporarily down)
    if (path == '/health') {
      await _json(req, 200, {
        'status': loaded ? 'ok' : 'recovering',
        'model': modelId,
        'loaded': loaded,
        'cluster': clusterEndpoints,
        'active_workers': activeWorkers,
        'require_cluster': requireCluster,
        'recoveries': recoveries,
      });
      return;
    }
    if (path == '/v1/cluster') {
      await _json(req, 200, {
        'cluster': clusterEndpoints,
        'active_workers': activeWorkers,
        'require_cluster': requireCluster,
        'local_weight': localWeight,
        'weights': clusterWeights,
        'loaded': loaded,
        'recoveries': recoveries,
        'n_ctx': bridge.contextSize(),
      });
      return;
    }
    // explicit recover trigger (recover function over HTTP)
    if ((path == '/v1/recover' || path == '/recover') && req.method == 'POST') {
      final ok = await recover();
      await _json(req, ok ? 200 : 503, {'recovered': ok, 'loaded': loaded,
          'active_workers': activeWorkers, 'recoveries': recoveries});
      return;
    }
    if (path == '/v1/models') {
      await _json(req, 200, {
        'object': 'list',
        'data': [
          {
            'id': modelId,
            'object': 'model',
            'owned_by': 'flint',
            'created': 0,
            'context_window': nCtx,
            'max_completion_tokens': 2048,
          }
        ],
      });
      return;
    }
    if (path == '/v1/chat/completions' && req.method == 'POST') {
      final body = jsonDecode(await utf8.decoder.bind(req).join())
          as Map<String, dynamic>;
      final rawMsgs = (body['messages'] as List? ?? []);
      final msgs = rawMsgs
          .map((m) => {
                'role': '${(m as Map)['role'] ?? 'user'}',
                'content': '${m['content'] ?? ''}',
              })
          .toList();
      final maxTokens = ((body['max_tokens'] as num?)?.toInt()) ?? 512;
      final stream = body['stream'] == true;
      final temperature = ((body['temperature'] as num?)?.toDouble()) ?? 0.7;
      final topP = ((body['top_p'] as num?)?.toDouble()) ?? 0.95;
      final topK = ((body['top_k'] as num?)?.toInt()) ?? 40;

      if (msgs.isEmpty) {
        await _json(req, 400, {'error': 'messages must not be empty'});
        return;
      }
      // concurrency guard: bridge serializes generation; don't recover into a live run
      if (bridge.genState() == 1) {
        await _json(req, 503, {'error': 'busy: another generation is running'});
        return;
      }

      final r = await generateWithRecovery(msgs, maxTokens,
          temperature: temperature, topP: topP, topK: topK);

      if (!r.ok) {
        await _json(req, 503, {'error': 'generation failed: ${r.error}'});
        return;
      }

      final usage = {
        'prompt_tokens': r.promptTokens,
        'completion_tokens': r.completionTokens,
        'total_tokens': r.promptTokens + r.completionTokens,
      };
      if (stream) {
        req.response.headers.contentType =
            ContentType.parse('text/event-stream');
        req.response.write('data: ${jsonEncode({
              'id': 'chatcmpl-flint',
              'object': 'chat.completion.chunk',
              'model': modelId,
              'choices': [
                {'index': 0, 'delta': {'content': r.text}, 'finish_reason': null}
              ],
            })}\n\n');
        req.response.write('data: ${jsonEncode({
              'id': 'chatcmpl-flint',
              'object': 'chat.completion.chunk',
              'model': modelId,
              'choices': [
                {'index': 0, 'delta': {}, 'finish_reason': 'stop'}
              ],
              'usage': usage,
            })}\n\n');
        req.response.write('data: [DONE]\n\n');
        await req.response.close();
      } else {
        await _json(req, 200, {
          'id': 'chatcmpl-flint',
          'object': 'chat.completion',
          'model': modelId,
          'choices': [
            {
              'index': 0,
              'message': {'role': 'assistant', 'content': r.text},
              'finish_reason': 'stop',
            }
          ],
          'usage': usage,
        });
      }
      return;
    }
    await _json(req, 404, {'error': 'not found'});
  } catch (e) {
    await _json(req, 500, {'error': '$e'});
  }
}

Future<void> _json(HttpRequest req, int status, Map<String, dynamic> body) async {
  req.response.statusCode = status;
  req.response.headers.contentType = ContentType.json;
  req.response.write(jsonEncode(body));
  await req.response.close(); // FIX: await close so response is flushed
}
