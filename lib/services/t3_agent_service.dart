import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:get/get.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import '../core/constants.dart';
import '../core/server_endpoint.dart';
import 'app_log_service.dart';
import 'hive_service.dart';
import 'runtimes/runtime_engine.dart' show TrafficStats;
import 't3_code_ws_io.dart' if (dart.library.html) 't3_code_ws_web.dart'
    as t3ws;
import 't3_lan_interfaces_io.dart'
    if (dart.library.html) 't3_lan_interfaces_web.dart' as t3lan;

/// Channel to the T3 Code server.
///
/// Inject one via [T3AgentService(connectSocket: ...)] in tests to fake the
/// WebSocket.
abstract class T3WsChannel {
  Future<void> get ready;
  Stream<String> get messages;
  void send(String message);
  Future<void> close();
}

typedef T3WsConnector = Future<T3WsChannel> Function(Uri url);

/// A project exposed by the server (`GET /api/projects`).
class T3ProjectOption {
  const T3ProjectOption({
    required this.id,
    required this.title,
    this.workspaceRoot = '',
  });

  final String id;
  final String title;
  final String workspaceRoot;
}

/// A provider instance exposed by the server (`GET /api/provider`).
class T3ProviderOption {
  const T3ProviderOption({required this.id, required this.name});

  final String id;
  final String name;
}

/// A model exposed by the server (`GET /api/model`).
class T3ModelOption {
  const T3ModelOption({
    required this.id,
    required this.providerId,
    required this.name,
  });

  final String id;
  final String providerId;
  final String name;

  /// Model id as the orchestration expects it: provider-prefixed when the
  /// server returned a bare model id.
  String get selectionId =>
      id.contains('/') ? id : (providerId.isEmpty ? id : '$providerId/$id');
}

/// What the T3 settings UI needs to pick a launch target.
class T3ServerConfig {
  const T3ServerConfig({
    this.projects = const [],
    this.providers = const [],
    this.models = const [],
  });

  final List<T3ProjectOption> projects;
  final List<T3ProviderOption> providers;
  final List<T3ModelOption> models;

  T3ProjectOption? projectById(String id) {
    for (final project in projects) {
      if (project.id == id) return project;
    }
    return null;
  }

  T3ProviderOption? providerById(String id) {
    for (final provider in providers) {
      if (provider.id == id) return provider;
    }
    return null;
  }

  T3ModelOption? modelById(String id) {
    for (final model in models) {
      if (model.id == id || model.selectionId == id) return model;
    }
    return null;
  }

  List<T3ModelOption> modelsForProvider(String providerId) => providerId.isEmpty
      ? models
      : models.where((model) => model.providerId == providerId).toList();
}

/// T3 Code agent — runs the user's messages on a T3 Code server through its
/// orchestration RPC.
class T3AgentService extends GetxService {
  T3AgentService({
    T3WsConnector? connectSocket,
    http.Client? httpClient,
    bool startAutomatically = true,
  })  : _connectSocket =
            connectSocket ?? ((url) async => t3ws.RealT3WsChannel(url)),
        _http = httpClient ?? http.Client(),
        _ownsHttpClient = httpClient == null,
        _startAutomatically = startAutomatically;

  final T3WsConnector _connectSocket;
  final http.Client _http;
  final bool _ownsHttpClient;

  /// Runs the startup auto-connect/discovery pass. Tests turn this off.
  final bool _startAutomatically;
  final HiveService _hive = Get.find<HiveService>();
  final AppLogService _log = Get.find<AppLogService>();
  final _uuid = const Uuid();

  /// Default port of the T3 Code server.
  static const int defaultPort = 3773;

  /// Per-host budget during LAN discovery; unreachable hosts must not stall
  /// the scan.
  static const Duration probeTimeout = Duration(milliseconds: 300);

  final status = 'disconnected'.obs; // 'connected', 'disconnected', 'resuming'
  final currentSessionTitle = ''.obs;
  final currentSessionState = ''.obs;
  final isConnected = false.obs;

  /// Last connection error, for the settings UI.
  final lastError = ''.obs;

  /// Bumped when the T3 settings in Hive change, so open UI can refresh.
  final settingsRevision = 0.obs;

  /// Background LAN search state: 'idle', 'searching', 'found' or 'none'.
  final discoveryState = 'idle'.obs;

  /// Base URLs found by the last [discoverServers] run, best first.
  final discoveredServers = <String>[].obs;

  void notifySettingsChanged() => settingsRevision.value++;

  static const Set<String> _terminalRunStatuses = {
    'completed',
    'failed',
    'cancelled',
    'interrupted',
    'rolled_back',
  };
  static const Duration _ticketTimeout = Duration(seconds: 10);
  static const Duration _httpTimeout = Duration(seconds: 15);
  static const Duration _connectTimeout = Duration(seconds: 20);
  static const Duration _sequenceWriteDelay = Duration(seconds: 1);
  static const Duration _minReconnectDelay = Duration(seconds: 2);
  static const Duration _maxReconnectDelay = Duration(seconds: 30);

  _T3WsRpc? _rpc;
  String? _connectedBase;
  String? _connectedToken;
  Future<void>? _connecting;
  Future<List<String>>? _discovery;
  DateTime? _lastAutoConnectAt;
  Object? _connectionToken;
  final List<_StreamSession> _sessions = [];

  /// Streaming text per turn item, keyed by `<threadId>/<itemId>`.
  final Map<String, String> _textByItemId = {};

  /// Last known status per run, keyed by thread then run id.
  final Map<String, Map<String, String>> _runStatusByThread = {};

  /// Last final assistant message text per thread, used when a run completes
  /// without any streamed turn-item text.
  final Map<String, String> _lastFinalTextByThread = {};

  /// Highest seen sequence per thread, mirrored to Hive (throttled).
  final Map<String, int> _sequenceByThreadId = {};
  final Map<String, int> _pendingSequenceWrites = {};
  Timer? _sequenceWriteTimer;

  Timer? _reconnectTimer;
  StreamSubscription? _settingsWatch;
  int _reconnectAttempts = 0;
  bool _disposed = false;
  bool _stopping = false;
  bool _savingSettings = false;
  int _targetGeneration = 0;

  int bytesSent = 0;
  int bytesReceived = 0;

  String get serverUrl =>
      (_hive.getSetting<String>(AppConstants.keyT3ServerUrl) ?? '').trim();
  String get token =>
      (_hive.getSetting<String>(AppConstants.keyT3Token) ?? '').trim();
  String? get cachedThreadId {
    final id = _hive.getSetting<String>(AppConstants.keyT3ThreadId);
    return id == null || id.isEmpty ? null : id;
  }

  String get projectId =>
      (_hive.getSetting<String>(AppConstants.keyT3ProjectId) ?? '').trim();
  String get providerInstanceId =>
      (_hive.getSetting<String>(AppConstants.keyT3ProviderInstanceId) ?? '')
          .trim();
  String get modelId =>
      (_hive.getSetting<String>(AppConstants.keyT3ModelId) ?? '').trim();

  /// Least privilege for new threads; full access is an explicit opt-in.
  String get runtimeMode =>
      _hive.getSetting<String>(AppConstants.keyT3RuntimeMode) == 'full-access'
          ? 'full-access'
          : 'approval-required';

  /// Whether T3 connects to an explicitly configured server in the background.
  /// LAN discovery only suggests addresses, never rebinds a credential.
  bool get autoConnectEnabled =>
      _hive.getSetting<bool>(AppConstants.keyT3AutoConnect) ?? true;

  Future<void> setAutoConnect(bool value) async {
    await _hive.setSetting(AppConstants.keyT3AutoConnect, value);
    if (!value) _cancelReconnectTimer();
    notifySettingsChanged();
  }

  /// Update the connection tuple together. Stop the old socket before changing
  /// endpoints, so a partially written setting cannot authenticate to a new
  /// host with the preceding host's credential.
  Future<void> saveConnectionSettings({
    required String url,
    required String accessToken,
    required String project,
    required String provider,
    required String model,
    required String mode,
  }) async {
    if (_savingSettings) throw StateError('Settings are already being saved.');
    final normalized = normalizeServerUrl(url);
    final newToken = accessToken.trim();
    if (normalized.isEmpty && newToken.isNotEmpty) {
      throw const FormatException('Set the server URL before its token.');
    }
    final newMode = mode == 'full-access' ? 'full-access' : 'approval-required';
    if (newMode == 'full-access' &&
        (project.trim().isEmpty || provider.trim().isEmpty || model.trim().isEmpty)) {
      throw const FormatException(
        'Choose a project, provider and model before enabling full access.',
      );
    }
    final endpointChanged = normalized != serverUrl || newToken != token;
    final targetChanged = endpointChanged ||
        project.trim() != projectId ||
        provider.trim() != providerInstanceId ||
        model.trim() != modelId ||
        newMode != runtimeMode;
    if (!targetChanged) return;
    _savingSettings = true;
    try {
      // A launch or projection RPC can be pending before a stream session
      // exists. Invalidate every asynchronous operation before any await.
      _targetGeneration++;
      await disconnect();
      try {
        await _connecting;
      } catch (_) {
        // A stopped attempt must not prevent saving the new settings.
      }
      _lastAutoConnectAt = null;
      _textByItemId.clear();
      _runStatusByThread.clear();
      _lastFinalTextByThread.clear();
      _sequenceByThreadId.clear();
      currentSessionTitle.value = '';
      currentSessionState.value = '';
      lastError.value = '';
      await _hive.settingsBox.putAll({
        AppConstants.keyT3ServerUrl: normalized,
        AppConstants.keyT3Token: newToken,
        AppConstants.keyT3ProjectId: project.trim(),
        AppConstants.keyT3ProviderInstanceId: provider.trim(),
        AppConstants.keyT3ModelId: model.trim(),
        AppConstants.keyT3RuntimeMode: newMode,
        AppConstants.keyT3ThreadId: '',
        AppConstants.keyT3ThreadRuntimeMode: '',
        AppConstants.keyT3Sequence: 0,
      });
      notifySettingsChanged();
    } finally {
      _savingSettings = false;
    }
  }

  @override
  void onInit() {
    super.onInit();
    if (!_startAutomatically) return;
    // The inference mode lives in Hive; watching the box lets the service
    // connect when the user switches to T3 without touching the controller.
    _settingsWatch = _hive.settingsBox.watch().listen((event) {
      if (event.key == AppConstants.keyInferenceMode &&
          event.value == 't3code') {
        unawaited(_autoConnectForMode());
      }
    });
    // Never block startup: discovery and the connection attempt run in the
    // background and report through the observables above.
    unawaited(_autoStartInBackground());
  }

  /// Connects (searching first when unconfigured) after T3 was selected.
  Future<void> _autoConnectForMode() async {
    try {
      if (!autoConnectEnabled) return;
      if (serverUrl.isEmpty) {
        await discoverServers();
        return;
      }
      if (await maybeAutoConnect()) await ensureLaunchDefaults();
    } catch (e) {
      _log.warning('T3 Code mode auto-connect failed', details: e);
    }
  }

  Future<void> _autoStartInBackground() async {
    try {
      if (!autoConnectEnabled) return;
      if (serverUrl.isNotEmpty && token.isNotEmpty) {
        if (await maybeAutoConnect()) await ensureLaunchDefaults();
        return;
      }
      if (serverUrl.isNotEmpty) return; // Token missing: the user must add it.
      // Only scan when T3 is actually the chosen inference mode, so local and
      // cloud users do not get a LAN scan on every start.
      final mode = _hive.getSetting<String>(AppConstants.keyInferenceMode);
      if (mode != 't3code') return;
      await discoverServers();
    } catch (e) {
      _log.warning('T3 Code background start failed', details: e);
    }
  }

  int get cachedSequence {
    final threadId = cachedThreadId;
    return threadId == null ? 0 : sequenceForThread(threadId);
  }

  /// Resume sequence for [threadId], seeded from its own Hive entry.
  int sequenceForThread(String threadId) {
    final inMemory = _sequenceByThreadId[threadId];
    if (inMemory != null) return inMemory;
    final stored = _hive.getSetting<int>(_sequenceKey(threadId));
    if (stored != null) return stored;
    // Backwards compatibility with the old app-wide sequence value.
    if (threadId == cachedThreadId) {
      return _hive.getSetting<int>(AppConstants.keyT3Sequence) ?? 0;
    }
    return 0;
  }

  String _sequenceKey(String threadId) =>
      '${AppConstants.keyT3Sequence}:$threadId';

  TrafficStats get traffic => TrafficStats(
        bytesSent: _rpc?.bytesSent ?? 0,
        bytesReceived: _rpc?.bytesReceived ?? 0,
        activeConnections: isConnected.value ? 1 : 0,
        lastActivityAt: isConnected.value ? DateTime.now() : null,
      );

  // ─── Connection ─────────────────────────────────

  /// Connects once; concurrent callers share the same attempt.
  Future<void> connect() {
    if (_savingSettings) {
      return Future<void>.error(StateError('T3 settings are being saved.'));
    }
    if (isConnected.value) return Future<void>.value();
    return _connecting ??= _connect().whenComplete(() => _connecting = null);
  }

  Future<void> _connect() async {
    _cancelReconnectTimer();
    _stopping = false;
    status.value = 'resuming';
    lastError.value = '';
    try {
      final base = _endpointBase;
      final accessToken = this.token;
      final ticket = await _issueTicket(base, accessToken);
      if (_disposed || _stopping) return;
      if (base != _endpointBase || accessToken != this.token) {
        throw StateError('T3 settings changed during connection.');
      }
      final token = Object();
      _connectionToken = token;
      final connecting = _T3WsRpc.connect(
        _connectSocket,
        wsUrlFor(base, ticket),
        onClosed: () => _onSocketClosed(token),
        onFrame: (frame) {
          if (identical(token, _connectionToken) && !_savingSettings) {
            _handleStreamFrame(frame);
          }
        },
      );
      _T3WsRpc? rpc;
      try {
        rpc = await connecting.timeout(_connectTimeout);
      } on TimeoutException {
        // The socket may still come up after the timeout: close it then.
        unawaited(connecting.then((late) => late.close(), onError: (_) {}));
        rethrow;
      }
      if (_disposed ||
          _stopping ||
          rpc.isClosed ||
          base != _endpointBase ||
          accessToken != this.token) {
        await rpc.close();
        if (!_disposed && !_stopping) {
          throw StateError('T3 WebSocket closed during connect.');
        }
        return;
      }
      _rpc = rpc;
      _connectedBase = base;
      _connectedToken = accessToken;
      isConnected.value = true;
      status.value = 'connected';
      _reconnectAttempts = 0;
    } catch (e) {
      _log.error('T3 Code connect failed', details: e);
      lastError.value = '$e';
      status.value = 'disconnected';
      isConnected.value = false;
      rethrow;
    }
  }

  Future<void> disconnect() async {
    _cancelReconnectTimer();
    _reconnectAttempts = 0;
    _connectionToken = null;
    _stopping = true;
    status.value = 'disconnected';
    isConnected.value = false;
    final sessions = List<_StreamSession>.of(_sessions);
    _sessions.clear();
    for (final session in sessions) {
      session.complete();
    }
    final rpc = _rpc;
    _rpc = null;
    _connectedBase = null;
    _connectedToken = null;
    if (rpc != null) await rpc.close();
    // Keep the resume cursor: never clobber a cached sequence with 0.
    await _flushSequenceWrites();
  }

  /// Reconnects to the server and resumes the cached thread at its cached
  /// sequence.
  Future<void> reconnect() async {
    final old = _rpc;
    _rpc = null;
    isConnected.value = false;
    if (old != null) await old.close();
    await connect();
    final rpc = _rpc;
    final threadId = cachedThreadId;
    if (rpc != null &&
        threadId != null &&
        _hive.getSetting<String>(AppConstants.keyT3ThreadRuntimeMode) ==
            runtimeMode) {
      final generation = _targetGeneration;
      final mode = runtimeMode;
      try {
        final projection = await rpc.request(
          'orchestration.getThreadProjection',
          {'threadId': threadId},
        );
        _requireCurrentTarget(rpc, generation, mode);
        _applyProjection(threadId, projection);
        subscribe(threadId: threadId, afterSequence: cachedSequence);
      } catch (e) {
        _log.error('T3 Code resume failed', details: e);
      }
    }
  }

  /// Connects in the background when auto-connect is on and URL plus token
  /// are configured. Returns whether a connection is open afterwards.
  ///
  /// Never throws: every caller is a UI or startup path. A failed attempt is
  /// retried after a cooldown instead of on every rebuild.
  Future<bool> maybeAutoConnect() async {
    if (!autoConnectEnabled || _savingSettings) return isConnected.value;
    if (isConnected.value) return true;
    if (serverUrl.isEmpty || token.isEmpty) return false;
    if (status.value == 'resuming') return false;
    final now = DateTime.now();
    final last = _lastAutoConnectAt;
    if (last != null && now.difference(last) < const Duration(seconds: 30)) {
      return false;
    }
    _lastAutoConnectAt = now;
    try {
      await connect();
      return isConnected.value;
    } catch (e) {
      _log.warning('T3 Code auto-connect failed', details: e);
      return false;
    }
  }

  void _onSocketClosed([Object? token]) {
    if (token != null && !identical(token, _connectionToken)) return;
    if (_stopping || _disposed) return;
    _connectionToken = null;
    isConnected.value = false;
    status.value = 'disconnected';
    final sessions = List<_StreamSession>.of(_sessions);
    _sessions.clear();
    for (final session in sessions) {
      session.fail(StateError('T3 Code connection lost.'));
    }
    _scheduleReconnect();
  }

  void _cancelReconnectTimer() {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
  }

  /// Backoff for reconnect attempt [attempt] (0-based): 2s, 4s, 8s, … 30s.
  @visibleForTesting
  static Duration reconnectDelayFor(int attempt) {
    final capped = attempt.clamp(0, 6);
    final delay = _minReconnectDelay * (1 << capped);
    return delay > _maxReconnectDelay ? _maxReconnectDelay : delay;
  }

  /// Exposed for tests: how many automatic reconnect attempts are pending.
  @visibleForTesting
  int get reconnectAttempts => _reconnectAttempts;

  void _scheduleReconnect() {
    if (_disposed || _stopping || !autoConnectEnabled) return;
    _reconnectTimer?.cancel();
    final delay = reconnectDelayFor(_reconnectAttempts);
    _reconnectAttempts++;
    _reconnectTimer = Timer(delay, () {
      _reconnectTimer = null;
      if (_disposed || _stopping || !autoConnectEnabled || isConnected.value) {
        return;
      }
      unawaited(
        reconnect().catchError((Object e, StackTrace st) {
          _log.error('T3 Code reconnect failed', details: e);
          _scheduleReconnect();
        }),
      );
    });
  }

  Future<String> _issueTicket(String base, String accessToken) async {
    if (base.isEmpty) {
      throw Exception('T3 Server-URL nicht konfiguriert.');
    }
    if (accessToken.isEmpty) {
      throw Exception('T3 Token nicht konfiguriert.');
    }
    final headers = {'Authorization': 'Bearer $accessToken'};
    try {
      final response = await _requestWithoutRedirect(
        'POST',
        '$base/api/auth/websocket-ticket/rpc',
        headers: headers,
        timeout: _ticketTimeout,
      );
      if (response.statusCode == 200) {
        final ticket = _ticketOf(response.body);
        if (ticket != null) return ticket;
        throw Exception('kein Ticket zurückgeliefert');
      }
    } catch (_) {
      // Older servers only expose the bare endpoint.
    }
    final response = await _requestWithoutRedirect(
      'POST',
      '$base/api/auth/websocket-ticket',
      headers: headers,
      timeout: _ticketTimeout,
    );
    if (response.statusCode != 200) {
      throw Exception('Ticket-Anfrage fehlgeschlagen: ${response.statusCode}');
    }
    final ticket = _ticketOf(response.body);
    if (ticket == null) throw Exception('kein Ticket zurückgeliefert');
    return ticket;
  }

  String? _ticketOf(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map) {
        final ticket = decoded['ticket'];
        if (ticket is String && ticket.isNotEmpty) return ticket;
      }
    } catch (_) {}
    return null;
  }

  /// Base address without a trailing slash, with `http://` assumed when the
  /// user leaves the scheme out.
  String get _endpointBase => normalizeServerUrl(serverUrl);

  static String normalizeServerUrl(String raw) => normalizeServerEndpoint(raw);

  /// WebSocket URL for [serverUrl], keeping any path prefix and the scheme
  /// (https → wss, ws/wss as given).
  @visibleForTesting
  static Uri wsUrlFor(String serverUrl, String ticket) {
    final httpUrl = serverUrl.trim().replaceFirstMapped(
      RegExp(r'^wss?://', caseSensitive: false),
      (match) => match[0]!.toLowerCase() == 'wss://' ? 'https://' : 'http://',
    );
    final base = normalizeServerUrl(httpUrl);
    final parsed = Uri.parse(base);
    final scheme = switch (parsed.scheme.toLowerCase()) {
      'https' || 'wss' => 'wss',
      _ => 'ws',
    };
    final prefix = parsed.path.replaceAll(RegExp(r'/+$'), '');
    return Uri(
      scheme: scheme,
      host: parsed.host,
      port: parsed.hasPort ? parsed.port : null,
      path: prefix.isEmpty ? '/ws' : '$prefix/ws',
      queryParameters: {'wsTicket': ticket, 'orchestrationProtocol': '2'},
    );
  }

  // ─── LAN discovery ──────────────────────────────

  /// Hosts of the /24 network around [address], excluding [address] itself.
  static List<String> subnetHostsOf(String address) {
    final parts = address.split('.');
    if (parts.length != 4) return const [];
    for (final part in parts) {
      final octet = int.tryParse(part);
      if (octet == null || octet < 0 || octet > 255) return const [];
    }
    return [
      for (var i = 1; i <= 254; i++)
        if ('${parts[0]}.${parts[1]}.${parts[2]}.$i' != address)
          '${parts[0]}.${parts[1]}.${parts[2]}.$i',
    ];
  }

  /// Probe order for discovery: the saved URL, loopback, then this device and
  /// its /24 neighbours on [port]. De-duplicated, saved URL first.
  static List<String> discoveryCandidates({
    String savedUrl = '',
    Iterable<String> localAddresses = const [],
    int port = defaultPort,
  }) {
    final result = <String>[];
    void add(String url) {
      if (url.isNotEmpty && !result.contains(url)) result.add(url);
    }

    try {
      add(normalizeServerUrl(savedUrl));
    } on FormatException {
      // Ignore an invalid saved address and continue unauthenticated probes.
    }
    add('http://127.0.0.1:$port');
    for (final address in localAddresses) {
      add('http://$address:$port');
      for (final host in subnetHostsOf(address)) {
        add('http://$host:$port');
      }
    }
    return result;
  }

  /// True when [baseUrl] answers `GET /` with HTTP 200 quickly, which is how
  /// the T3 Code server identifies itself on the LAN.
  Future<bool> probeT3Host(
    String baseUrl, {
    Duration timeout = probeTimeout,
  }) async {
    try {
      final base = normalizeServerUrl(baseUrl);
      if (base.isEmpty) return false;
      final response = await _requestWithoutRedirect(
        'GET',
        '$base/',
        timeout: timeout,
      );
      return response.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// Searches the saved URL, loopback and the local /24 subnets for a T3
  /// Code server on [defaultPort]. Concurrent calls share one scan.
  ///
  /// [localAddresses] overrides the interface lookup (tests); [batchSize]
  /// caps how many hosts are probed at once.
  Future<List<String>> discoverServers({
    Duration timeout = probeTimeout,
    int batchSize = 32,
    List<String>? localAddresses,
  }) {
    return _discovery ??= _discoverServers(
      timeout: timeout,
      batchSize: batchSize,
      localAddresses: localAddresses,
    ).whenComplete(() => _discovery = null);
  }

  Future<List<String>> _discoverServers({
    required Duration timeout,
    required int batchSize,
    List<String>? localAddresses,
  }) async {
    discoveryState.value = 'searching';
    discoveredServers.clear();
    final found = <String>[];
    final probed = <String>{};
    Future<bool> probe(String url) async {
      if (!probed.add(url)) return false;
      return probeT3Host(url, timeout: timeout);
    }

    try {
      // A broken saved address must not prevent unauthenticated discovery.
      final saved = discoveryCandidates(savedUrl: serverUrl).first;
      if (serverUrl.isNotEmpty && await probe(saved)) found.add(saved);
      const loopback = 'http://127.0.0.1:$defaultPort';
      if (found.isEmpty && await probe(loopback)) found.add(loopback);
      if (found.isEmpty) {
        final addresses = localAddresses ?? await t3lan.localIpv4Addresses();
        final targets = discoveryCandidates(localAddresses: addresses);
        final size = batchSize > 0 ? batchSize : targets.length;
        for (var i = 0; i < targets.length; i += size) {
          final batch = targets.skip(i).take(size).toList();
          final hits = await Future.wait(batch.map(probe));
          for (var j = 0; j < batch.length; j++) {
            if (hits[j]) found.add(batch[j]);
          }
          if (found.isNotEmpty) break;
          if (i + size < targets.length) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        }
      }
    } catch (e) {
      _log.warning('T3 Code LAN discovery failed', details: e);
    } finally {
      discoveredServers.assignAll(found);
      discoveryState.value = found.isEmpty ? 'none' : 'found';
    }
    return List<String>.unmodifiable(found);
  }

  // ─── Server discovery ───────────────────────────

  /// Reads projects, provider instances and models from the server.
  ///
  /// Projects are required; provider/model routes only exist on newer servers,
  /// so their absence just leaves the free-text pickers in place.
  Future<T3ServerConfig> fetchServerConfig() async {
    final generation = _targetGeneration;
    if (_savingSettings) throw StateError('T3 settings are being saved.');
    final base = _endpointBase;
    if (base.isEmpty) throw StateError('T3 Server-URL nicht konfiguriert.');
    final accessToken = token;
    if (accessToken.isEmpty) throw StateError('T3 Token nicht konfiguriert.');
    final projects = await _getJson('$base/api/projects', accessToken);
    final providers = await _getJsonOrNull('$base/api/provider', accessToken);
    final models = await _getJsonOrNull('$base/api/model', accessToken);
    if (generation != _targetGeneration ||
        _savingSettings ||
        base != _endpointBase ||
        accessToken != token) {
      throw StateError('T3 settings changed during discovery; refresh again.');
    }
    return T3ServerConfig(
      projects: _parseProjects(projects),
      providers: _parseProviders(providers),
      models: _parseModels(models),
    );
  }

  /// Fetches the server list when the launch target is incomplete and fills
  /// empty project/provider/model settings from it. Returns the fetched
  /// config, or null when nothing was fetched.
  Future<T3ServerConfig?> ensureLaunchDefaults() async {
    if (projectId.isNotEmpty &&
        providerInstanceId.isNotEmpty &&
        modelId.isNotEmpty) {
      return null;
    }
    if (serverUrl.isEmpty || token.isEmpty) return null;
    final generation = _targetGeneration;
    try {
      final config = await fetchServerConfig();
      if (_savingSettings || generation != _targetGeneration) return null;
      await applyServerDefaults(config);
      return config;
    } catch (e) {
      _log.warning('T3 Code server config fetch failed', details: e);
      return null;
    }
  }

  /// Fills empty launch settings with the first server entries and persists
  /// them. Existing values are never overwritten.
  Future<void> applyServerDefaults(T3ServerConfig config) async {
    if (_savingSettings) throw StateError('T3 settings are being saved.');
    // Full access is approved for the exact explicit launch target.
    if (runtimeMode == 'full-access') return;
    var project = projectId;
    var instance = providerInstanceId;
    var model = modelId;
    if (project.isEmpty && config.projects.isNotEmpty) {
      project = config.projects.first.id;
    }
    if (instance.isEmpty && config.providers.isNotEmpty) {
      instance = config.providers.first.id;
    }
    if (model.isEmpty) {
      final models = config.modelsForProvider(instance);
      if (models.isNotEmpty) {
        model = models.first.selectionId;
      } else if (config.models.isNotEmpty) {
        model = config.models.first.selectionId;
      }
    }
    final updates = <String, String>{
      if (project.isNotEmpty && project != projectId)
        AppConstants.keyT3ProjectId: project,
      if (instance.isNotEmpty && instance != providerInstanceId)
        AppConstants.keyT3ProviderInstanceId: instance,
      if (model.isNotEmpty && model != modelId)
        AppConstants.keyT3ModelId: model,
    };
    if (updates.isNotEmpty) {
      await _hive.settingsBox.putAll(updates);
      notifySettingsChanged();
    }
  }

  /// Saves nothing; connects with the current Hive settings and reads the
  /// server configuration. Used by the settings "Test" button.
  Future<T3ServerConfig> testConnection() async {
    if (isConnected.value || _connecting != null) {
      await disconnect();
      try {
        await _connecting;
      } catch (_) {}
    }
    await connect();
    return fetchServerConfig();
  }

  Future<http.Response> _requestWithoutRedirect(
    String method,
    String url, {
    Map<String, String> headers = const {},
    required Duration timeout,
  }) {
    final request = http.Request(method, Uri.parse(url))
      ..followRedirects = false
      ..headers.addAll(headers);
    return _http.send(request).then(http.Response.fromStream).timeout(timeout);
  }

  Future<dynamic> _getJson(String url, String accessToken) async {
    final response = await _requestWithoutRedirect(
      'GET',
      url,
      headers: {'Authorization': 'Bearer $accessToken'},
      timeout: _httpTimeout,
    );
    if (response.statusCode != 200) {
      throw Exception('T3 ${Uri.parse(url).path}: HTTP ${response.statusCode}');
    }
    return jsonDecode(response.body);
  }

  Future<dynamic> _getJsonOrNull(String url, String accessToken) async {
    try {
      return await _getJson(url, accessToken);
    } catch (_) {
      return null;
    }
  }

  List<T3ProjectOption> _parseProjects(dynamic decoded) => _wireList(decoded)
      .map(
        (project) => T3ProjectOption(
          id: project['id']?.toString() ?? '',
          title:
              project['title']?.toString() ?? project['id']?.toString() ?? '',
          workspaceRoot: project['workspaceRoot']?.toString() ?? '',
        ),
      )
      .where((project) => project.id.isNotEmpty)
      .toList();

  List<T3ProviderOption> _parseProviders(dynamic decoded) => _wireList(decoded)
      .map(
        (provider) => T3ProviderOption(
          id: provider['id']?.toString() ?? '',
          name:
              provider['name']?.toString() ?? provider['id']?.toString() ?? '',
        ),
      )
      .where((provider) => provider.id.isNotEmpty)
      .toList();

  List<T3ModelOption> _parseModels(dynamic decoded) => _wireList(decoded)
      .where((model) => model['enabled'] != false)
      .map((model) {
        final id =
            model['id']?.toString() ?? model['modelID']?.toString() ?? '';
        return T3ModelOption(
          id: id,
          providerId: model['providerID']?.toString() ?? '',
          name: model['name']?.toString() ?? id,
        );
      })
      .where((model) => model.id.isNotEmpty)
      .toList();

  /// Accepts a bare array, `{data: [...]}`, `{projects: [...]}` or
  /// `{data: {projects: [...]}}` — the server has used both shapes.
  List<Map<String, dynamic>> _wireList(dynamic decoded) {
    var value = decoded;
    for (var depth = 0; depth < 3; depth++) {
      if (value is! Map) break;
      if (value['data'] != null) {
        value = value['data'];
      } else {
        final listKey = const ['projects', 'providers', 'models'].firstWhere(
          (key) => value is Map && value[key] is List,
          orElse: () => '',
        );
        if (listKey.isEmpty) break;
        value = value[listKey];
      }
    }
    if (value is! List) return const [];
    return value
        .whereType<Map>()
        .map((entry) => Map<String, dynamic>.from(entry))
        .toList();
  }

  // ─── Threads & Messages ──────────────────────────

  /// Reject a launch, projection or dispatch whose settings/connection were
  /// replaced while waiting for an RPC reply. A stale operation must never
  /// repopulate the cache or send work with the new connection.
  ({String projectId, String providerInstanceId, String model})
      get _launchSettings => (
            projectId: projectId,
            providerInstanceId: providerInstanceId,
            model: modelId,
          );

  void _requireCurrentTarget(
    _T3WsRpc rpc,
    int generation,
    String mode, {
    ({String projectId, String providerInstanceId, String model})? target,
  }) {
    if (_savingSettings ||
        generation != _targetGeneration ||
        !identical(rpc, _rpc) ||
        rpc.isClosed ||
        _connectedBase != _endpointBase ||
        _connectedToken != token ||
        runtimeMode != mode ||
        (target != null && target != _launchSettings)) {
      throw StateError('T3 connection or settings changed. Please retry.');
    }
  }

  /// Thread the agent runs on. A cached [cachedThreadId] is verified with
  /// `orchestration.getThreadProjection`; otherwise a new thread is launched
  /// and its id cached in Hive only under the permissions that launched it.
  Future<String> openThread() async {
    final rpc = _rpc;
    if (rpc == null) {
      throw StateError('T3 Server nicht verbunden.');
    }
    final generation = _targetGeneration;
    final mode = runtimeMode;
    final opened = await _openThread(rpc, generation, mode);
    _requireCurrentTarget(rpc, generation, mode, target: opened.target);
    return opened.threadId;
  }

  Future<({
    String threadId,
    ({String projectId, String providerInstanceId, String model}) target
  })> _openThread(
    _T3WsRpc rpc,
    int generation,
    String mode,
  ) async {
    _requireCurrentTarget(rpc, generation, mode);
    final cached = cachedThreadId;
    if (cached != null) {
      final target = _launchSettings;
      dynamic projection;
      try {
        projection = await rpc.request(
          'orchestration.getThreadProjection',
          {'threadId': cached},
        );
      } catch (_) {
        // Cached thread is gone; launch a new one below only if this
        // connection and permission scope are still current.
      }
      _requireCurrentTarget(rpc, generation, mode, target: target);
      final thread = projection is Map ? projection['thread'] : null;
      final threadProject =
          thread is Map ? thread['projectId']?.toString() : null;
      final configured = target.projectId;
      final recordedMode =
          _hive.getSetting<String>(AppConstants.keyT3ThreadRuntimeMode);
      final actualMode = thread is Map
          ? thread['runtimeMode']?.toString() ?? recordedMode
          : recordedMode;
      // Do not infer the scope of a legacy cached thread or a missing project.
      if (thread is Map &&
          configured.isNotEmpty &&
          threadProject == configured &&
          actualMode == mode) {
        _applyProjection(cached, projection);
        return (threadId: cached, target: target);
      }
    }
    final target = await _resolveLaunchTarget();
    _requireCurrentTarget(rpc, generation, mode, target: target);
    final result = await rpc.request(
      'orchestration.launchThread',
      _launchPayload(target, mode),
    );
    _requireCurrentTarget(rpc, generation, mode, target: target);
    final threadId =
        (result is Map ? result['threadId']?.toString() : null) ?? '';
    if (threadId.isEmpty) throw StateError('T3 server returned no thread ID.');
    await _hive.settingsBox.putAll({
      AppConstants.keyT3ThreadId: threadId,
      AppConstants.keyT3ThreadRuntimeMode: mode,
      AppConstants.keyT3Sequence: 0,
    });
    _requireCurrentTarget(rpc, generation, mode, target: target);
    return (threadId: threadId, target: target);
  }

  /// Fills missing launch settings from the server and persists what it finds.
  Future<({String projectId, String providerInstanceId, String model})>
      _resolveLaunchTarget() async {
    var project = projectId;
    var instance = providerInstanceId;
    var model = modelId;
    if (project.isEmpty || instance.isEmpty || model.isEmpty) {
      try {
        final config = await fetchServerConfig();
        await applyServerDefaults(config);
        project = projectId;
        instance = providerInstanceId;
        model = modelId;
      } catch (e) {
        _log.warning('T3 Code discovery failed', details: e);
      }
    }
    if (project.isEmpty) {
      throw StateError(
        'T3: Kein Projekt konfiguriert. Bitte in den Einstellungen auswählen.',
      );
    }
    if (instance.isEmpty) {
      throw StateError(
        'T3: Kein Provider konfiguriert. Bitte in den Einstellungen auswählen.',
      );
    }
    if (model.isEmpty) {
      throw StateError(
        'T3: Kein Modell konfiguriert. Bitte in den Einstellungen auswählen.',
      );
    }
    return (projectId: project, providerInstanceId: instance, model: model);
  }

  Map<String, dynamic> _launchPayload(
    ({String projectId, String providerInstanceId, String model}) target,
    String mode,
  ) =>
      {
        'commandId': 'free-localai-${DateTime.now().microsecondsSinceEpoch}',
        'projectId': target.projectId,
        'title': 'Free LocalAI Chat',
        'modelSelection': {
          'instanceId': target.providerInstanceId,
          'model': target.model,
        },
        'runtimeMode': mode,
        'interactionMode': 'default',
        'workspaceStrategy': {'type': 'root'},
      };

  /// Subscribes to the thread and forwards assistant text tokens to [onToken].
  Stream<String> subscribe({
    required String threadId,
    int? afterSequence,
    void Function(String token)? onToken,
  }) =>
      _subscribeSession(
        threadId: threadId,
        afterSequence: afterSequence,
        onToken: onToken,
      ).stream;

  _StreamSession _subscribeSession({
    required String threadId,
    int? afterSequence,
    void Function(String token)? onToken,
  }) {
    final session = _StreamSession(threadId: threadId, onToken: onToken);
    _sessions.add(session);
    final rpc = _rpc;
    if (rpc == null) {
      _sessions.remove(session);
      session.fail(StateError('T3 Server nicht verbunden.'));
      return session;
    }
    final input = <String, dynamic>{'threadId': threadId};
    final after = afterSequence;
    if (after != null && after > 0) {
      input['afterSequence'] = after;
    }
    final stream = rpc.requestStream('orchestration.subscribeThread', input);
    session.onCancel = stream.cancel;
    unawaited(
        stream.opened.future.timeout(_T3WsRpc.requestTimeout, onTimeout: () {
      stream.cancel();
      throw TimeoutException(
          'T3 subscribeThread timed out', _T3WsRpc.requestTimeout);
    }).then(
      (_) => session.markSubscribed(),
      onError: (Object error, StackTrace stackTrace) {
        _sessions.remove(session);
        session.fail(error, stackTrace);
      },
    ));
    unawaited(stream.closed.future.then(
      (_) {
        _sessions.remove(session);
        session.complete();
      },
      onError: (Object error, StackTrace stackTrace) {
        _sessions.remove(session);
        session.fail(error, stackTrace);
      },
    ));
    return session;
  }

  /// Sends [text] as a `message.dispatch` on the current thread and returns the
  /// final assistant text. Tokens arrive via [onToken].
  Future<String> sendMessage(
      {required String text, void Function(String token)? onToken}) async {
    final generation = _targetGeneration;
    final mode = runtimeMode;
    if (_savingSettings) throw StateError('T3 settings are being saved.');
    await connect();
    final rpc = _rpc;
    if (rpc == null) throw StateError('T3 Server nicht verbunden.');
    _requireCurrentTarget(rpc, generation, mode);
    final opened = await _openThread(rpc, generation, mode);
    final threadId = opened.threadId;
    final launchTarget = opened.target;
    _requireCurrentTarget(rpc, generation, mode, target: launchTarget);
    final session = _subscribeSession(
        threadId: threadId, afterSequence: cachedSequence, onToken: onToken);
    try {
      await session.subscribed;
      _requireCurrentTarget(rpc, generation, mode, target: launchTarget);
      await rpc.request('orchestration.dispatchCommand',
          _dispatchPayload(threadId: threadId, text: text));
      _requireCurrentTarget(rpc, generation, mode, target: launchTarget);
      final reply = await session.done.future;
      _requireCurrentTarget(rpc, generation, mode, target: launchTarget);
      return reply;
    } catch (e) {
      session.fail(e);
      rethrow;
    } finally {
      session.complete();
      _sessions.remove(session);
    }
  }

  Map<String, dynamic> _dispatchPayload(
      {required String threadId, required String text}) {
    return {
      'type': 'message.dispatch',
      'commandId': 'free-localai-${DateTime.now().microsecondsSinceEpoch}',
      'threadId': threadId,
      'messageId': _uuid.v4(),
      'text': text,
      'attachments': <String>[],
      'dispatchMode': {'type': 'start_immediately'},
    };
  }

  // ─── Stream handling ─────────────────────────────

  void _handleStreamFrame(Map frame) {
    _handleStreamItem(frame);
  }

  void _handleStreamItem(Map item) {
    final kind = item['kind'];
    if (kind == 'snapshot') {
      final projection = item['projection'];
      final threadId =
          _threadIdOfProjection(projection) ?? cachedThreadId ?? '';
      final sequence = (item['snapshotSequence'] as num?)?.toInt() ?? 0;
      if (threadId.isNotEmpty) {
        _recordSequence(threadId, sequence);
        _seedTextFromProjection(threadId, projection);
        _applyProjection(threadId, projection);
      }
      return;
    }
    if (kind != 'event') return;
    final event = item['event'];
    if (event is! Map) return;
    final threadId = event['threadId']?.toString() ??
        (event['payload'] is Map
            ? (event['payload'] as Map)['threadId']?.toString()
            : null) ??
        '';
    final sequence = (item['sequence'] as num?)?.toInt();
    if (threadId.isNotEmpty && sequence != null) {
      _recordSequence(threadId, sequence);
    }
    _handleEvent(event);
  }

  void _recordSequence(String threadId, int sequence) {
    if (sequence <= 0) return;
    if (sequence <= sequenceForThread(threadId)) return;
    _sequenceByThreadId[threadId] = sequence;
    _pendingSequenceWrites[threadId] = sequence;
    // Throttle Hive writes: one write per thread per second, not per token.
    _sequenceWriteTimer ??= Timer(_sequenceWriteDelay, () {
      _sequenceWriteTimer = null;
      unawaited(_flushSequenceWrites());
    });
  }

  Future<void> _flushSequenceWrites() async {
    _sequenceWriteTimer?.cancel();
    _sequenceWriteTimer = null;
    if (_pendingSequenceWrites.isEmpty) return;
    final pending = Map<String, int>.of(_pendingSequenceWrites);
    _pendingSequenceWrites.clear();
    final cached = cachedThreadId;
    for (final entry in pending.entries) {
      await _hive.setSetting(_sequenceKey(entry.key), entry.value);
      if (entry.key == cached) {
        await _hive.setSetting(AppConstants.keyT3Sequence, entry.value);
      }
    }
  }

  void _handleEvent(Map event) {
    final type = event['type'];
    final payload = event['payload'];
    if (payload is! Map) return;
    final threadId =
        event['threadId']?.toString() ?? payload['threadId']?.toString() ?? '';
    if (threadId.isEmpty) return;
    switch (type) {
      case 'message.updated':
        if (payload['role'] != 'assistant') break;
        // `streaming: true` updates arrive while the answer is still growing;
        // completing there would end the chat on the first token.
        if (payload['streaming'] == true) break;
        // A run can emit several final messages (tool steps); the terminal run
        // event is the real end of the turn.
        final text = payload['text']?.toString();
        if (text != null && text.isNotEmpty) {
          _lastFinalTextByThread[threadId] = text;
        }
        if (_hasActiveRun(threadId)) break;
        _completeThreadSessions(threadId, text: text);
        break;
      case 'turn-item.updated':
        if (payload['type'] != 'assistant_message') break;
        final id = payload['id']?.toString();
        final text = payload['text']?.toString() ?? '';
        if (id == null) break;
        final key = '$threadId/$id';
        final previous = _textByItemId[key] ?? '';
        if (text.startsWith(previous)) {
          final delta = text.substring(previous.length);
          if (delta.isEmpty) break;
          _textByItemId[key] = text;
          _emitThread(threadId, delta);
        } else if (previous.isEmpty && text.isNotEmpty) {
          _textByItemId[key] = text;
          _emitThread(threadId, text);
        }
        break;
      case 'run.updated':
      case 'run.created':
        final runId = payload['id']?.toString();
        final runStatus = payload['status']?.toString() ?? '';
        if (runId != null && runId.isNotEmpty) {
          _runStatusByThread.putIfAbsent(threadId, () => {})[runId] = runStatus;
        }
        if (!_isTerminalRun(payload) || _hasActiveRun(threadId)) break;
        if (runStatus == 'failed') {
          _lastFinalTextByThread.remove(threadId);
          _failThreadSessions(threadId, StateError('T3 run failed.'));
        } else {
          _completeThreadSessions(threadId,
              text: _lastFinalTextByThread.remove(threadId));
        }
        break;
      case 'thread.settled':
        _runStatusByThread.remove(threadId);
        _completeThreadSessions(threadId,
            text: _lastFinalTextByThread.remove(threadId));
        break;
    }
  }

  void _emitThread(String threadId, String delta) {
    for (final session in List<_StreamSession>.of(_sessions)) {
      if (session.threadId == threadId) session.emit(delta);
    }
  }

  void _completeThreadSessions(String threadId, {String? text}) {
    final matching =
        _sessions.where((session) => session.threadId == threadId).toList();
    for (final session in matching) {
      _sessions.remove(session);
      session.complete(text: text);
    }
  }

  void _failThreadSessions(String threadId, Object error) {
    final matching =
        _sessions.where((session) => session.threadId == threadId).toList();
    for (final session in matching) {
      _sessions.remove(session);
      session.fail(error);
    }
  }

  bool _isTerminalRun(Map run) => _terminalRunStatuses.contains(run['status']);

  bool _hasActiveRun(String threadId) {
    final runs = _runStatusByThread[threadId];
    if (runs == null) return false;
    return runs.values.any((status) =>
        status.isNotEmpty && !_terminalRunStatuses.contains(status));
  }

  String? _threadIdOfProjection(Map? projection) {
    final thread = projection?['thread'];
    final id = thread is Map ? thread['id']?.toString() : null;
    return id == null || id.isEmpty ? null : id;
  }

  void _seedTextFromProjection(String threadId, Map? projection) {
    if (projection == null) return;
    for (final entry in [
      ('turnItems', 'assistant_message', 'type'),
      ('messages', 'assistant', 'role'),
    ]) {
      final items = projection[entry.$1];
      if (items is! List) continue;
      for (final item in items.whereType<Map>()) {
        if (item[entry.$3] != entry.$2) continue;
        final id = item['id']?.toString();
        final text = item['text']?.toString();
        if (id == null || text == null || text.isEmpty) continue;
        final key = '$threadId/$id';
        final existing = _textByItemId[key] ?? '';
        if (text.length > existing.length) _textByItemId[key] = text;
      }
    }
  }

  void _applyProjection(String threadId, Map? projection) {
    if (projection == null) return;
    final thread = projection['thread'];
    if (thread is Map) {
      currentSessionTitle.value = thread['title']?.toString() ?? '';
    }
    final runs = projection['runs'];
    if (runs is List && runs.isNotEmpty) {
      final statuses = <String, String>{};
      for (final run in runs.whereType<Map>()) {
        final id = run['id']?.toString();
        if (id == null || id.isEmpty) continue;
        statuses[id] = run['status']?.toString() ?? '';
      }
      _runStatusByThread[threadId] = statuses;
      final sorted = runs.whereType<Map>().toList()
        ..sort((a, b) => _ordinalOf(a).compareTo(_ordinalOf(b)));
      currentSessionState.value = sorted.last['status']?.toString() ?? '';
    } else {
      _runStatusByThread.remove(threadId);
      currentSessionState.value = 'idle';
    }
  }

  int _ordinalOf(Map run) => (run['ordinal'] as num?)?.toInt() ?? 0;

  @override
  void onClose() {
    _disposed = true;
    unawaited(_settingsWatch?.cancel());
    unawaited(disconnect());
    if (_ownsHttpClient) _http.close();
    super.onClose();
  }
}

/// One subscription's state: tokens plus the stream handed to callers.
class _StreamSession {
  _StreamSession({required this.threadId, void Function(String)? onToken})
      : _onToken = onToken {
    _controller = StreamController<String>.broadcast();
    // Fire-and-forget subscriptions may never await these futures; mark their
    // errors as handled while keeping them observable for real awaiters.
    done.future.then((_) {}, onError: (Object _, StackTrace __) {});
    _subscribed.future.then((_) {}, onError: (Object _, StackTrace __) {});
  }

  final String threadId;
  final void Function(String)? _onToken;
  final _text = StringBuffer();
  late final StreamController<String> _controller;
  final done = Completer<String>();
  final _subscribed = Completer<void>();
  void Function()? onCancel;

  Stream<String> get stream => _controller.stream;
  Future<void> get subscribed => _subscribed.future;

  void markSubscribed() {
    if (!_subscribed.isCompleted) _subscribed.complete();
  }

  void emit(String delta) {
    _text.write(delta);
    _onToken?.call(delta);
    if (!_controller.isClosed) _controller.add(delta);
  }

  void _cancelStream() {
    final cancel = onCancel;
    onCancel = null;
    cancel?.call();
  }

  void complete({String? text}) {
    if (!_subscribed.isCompleted) _subscribed.complete();
    _cancelStream();
    if (done.isCompleted) return;
    final finalText = text != null && text.isNotEmpty ? text : _text.toString();
    done.complete(finalText);
    if (!_controller.isClosed) _controller.close();
  }

  void fail(Object error, [StackTrace? stackTrace]) {
    if (!_subscribed.isCompleted) {
      _subscribed.completeError(error, stackTrace);
    }
    _cancelStream();
    if (done.isCompleted) return;
    done.completeError(error, stackTrace);
    if (!_controller.isClosed) {
      _controller.addError(error, stackTrace);
      _controller.close();
    }
  }
}

class _RpcCall {
  _RpcCall(this.completer);
  final Completer<dynamic> completer;
}

class _RpcStream {
  _RpcStream(this.cancel) {
    // The closed future is observed by the service; keep errors handled for
    // streams nobody listens to.
    closed.future.then((_) {}, onError: (Object _, StackTrace __) {});
  }

  final void Function() cancel;
  final opened = Completer<void>();
  final closed = Completer<void>();

  void onChunk() {
    if (!opened.isCompleted) opened.complete();
  }

  void onSuccess() {
    if (!opened.isCompleted) opened.complete();
    if (!closed.isCompleted) closed.complete();
  }

  void onError(Object error, [StackTrace? stackTrace]) {
    if (!opened.isCompleted) opened.completeError(error, stackTrace);
    if (!closed.isCompleted) closed.completeError(error, stackTrace);
  }
}

/// Minimal Effect RPC-over-WebSocket client. Frames use the same envelopes as
/// `RpcSerialization.layerJson` (see effect's `rpc/RpcMessage.ts`).
class _T3WsRpc {
  _T3WsRpc._(this._onFrame, this._onDisconnected);

  static const Duration _pingInterval = Duration(seconds: 5);
  static const Duration _pingTimeout = Duration(seconds: 30);
  static const Duration requestTimeout = Duration(seconds: 30);

  final void Function(Map frame) _onFrame;
  final void Function() _onDisconnected;

  T3WsChannel? _channel;
  StreamSubscription? _sub;
  Timer? _pingTimer;
  DateTime _lastActivity = DateTime.now();
  int _nextId = 0;
  final Map<int, _RpcCall> _pending = {};
  final Map<int, _RpcStream> _streams = {};
  bool _closed = false;
  bool _failed = false;

  int bytesSent = 0;
  int bytesReceived = 0;

  bool get isClosed => _closed;

  static Future<_T3WsRpc> connect(
    T3WsConnector connector,
    Uri url, {
    required void Function() onClosed,
    required void Function(Map frame) onFrame,
  }) async {
    final rpc = _T3WsRpc._(onFrame, onClosed);
    rpc._channel = await connector(url);
    await rpc._channel!.ready;
    rpc._sub = rpc._channel!.messages.listen(rpc._onFrames,
        onDone: rpc._onChannelClosed, onError: (_) => rpc._onChannelClosed());
    rpc._pingTimer = Timer.periodic(_pingInterval, (_) {
      if (rpc._closed) return;
      if (DateTime.now().difference(rpc._lastActivity) > _pingTimeout) {
        // Dead socket: fail pending work, close and let the service reconnect.
        unawaited(rpc.close().whenComplete(rpc._onDisconnected));
        return;
      }
      rpc._sendFrame({'_tag': 'Ping'});
    });
    return rpc;
  }

  Future<T> request<T>(String tag, [Map? payload]) {
    if (_closed) {
      return Future<T>.error(StateError('T3 connection closed.'));
    }
    final id = _nextId++;
    final call = _RpcCall(Completer<dynamic>());
    _pending[id] = call;
    _sendFrame({
      '_tag': 'Request',
      'id': id,
      'tag': tag,
      'payload': payload ?? const {},
      'headers': const [],
    });
    return call.completer.future.timeout(requestTimeout, onTimeout: () {
      _pending.remove(id);
      throw TimeoutException('T3 request $tag timed out', requestTimeout);
    }) as Future<T>;
  }

  _RpcStream requestStream(String tag, Map payload) {
    final id = _nextId++;
    final stream = _RpcStream(() => _cancelStream(id));
    if (_closed) {
      stream.onError(StateError('T3 connection closed.'));
      return stream;
    }
    _streams[id] = stream;
    _sendFrame({
      '_tag': 'Request',
      'id': id,
      'tag': tag,
      'payload': payload,
      'headers': const [],
    });
    return stream;
  }

  void _cancelStream(int id) {
    if (_streams.remove(id) == null) return;
    _sendFrame({'_tag': 'Interrupt', 'requestId': id});
  }

  void _sendFrame(Map frame) {
    if (_closed) return;
    final encoded = jsonEncode(frame);
    bytesSent += encoded.length;
    _channel?.send(encoded);
  }

  void _onFrames(String data) {
    _lastActivity = DateTime.now();
    try {
      bytesReceived += data.length;
      final decoded = jsonDecode(data);
      for (final frame in (decoded is List ? decoded : [decoded])) {
        _handleFrame(frame);
      }
    } catch (_) {}
  }

  void _handleFrame(dynamic frame) {
    if (frame is! Map) return;
    final tag = frame['_tag'];
    if (tag == 'Chunk') {
      final id = frame['requestId'];
      if (id is int) _streams[id]?.onChunk();
      final values = frame['values'];
      if (values is List) {
        for (final value in values) {
          if (value is Map) _onFrame(value);
        }
      }
    } else if (tag == 'Exit') {
      final id = frame['requestId'];
      final exit = frame['exit'];
      if (id is! int || exit is! Map) return;
      final call = _pending.remove(id);
      if (call != null) {
        if (exit['_tag'] == 'Success') {
          if (!call.completer.isCompleted) {
            call.completer.complete(exit['value']);
          }
        } else if (!call.completer.isCompleted) {
          call.completer.completeError(_errorOf(exit));
        }
      }
      final stream = _streams.remove(id);
      if (stream != null) {
        if (exit['_tag'] == 'Success') {
          stream.onSuccess();
        } else {
          stream.onError(_errorOf(exit));
        }
      }
    } else if (tag == 'Defect') {
      _failAll('Server-Defect: ${frame['defect']}');
      _onDisconnected();
    } else if (tag == 'Ping') {
      final requestId = frame['requestId'];
      _sendFrame({
        '_tag': 'Pong',
        if (requestId != null) 'requestId': requestId,
      });
    }
  }

  Object _errorOf(Map exit) {
    final cause = exit['cause'];
    if (cause is List) {
      for (final item in cause) {
        if (item is Map && item['_tag'] == 'Fail') {
          return item['error'] ?? 'RPC failure';
        }
      }
    }
    return 'RPC failure';
  }

  void _failAll(String reason) {
    if (_failed) return;
    _failed = true;
    _closed = true;
    _pingTimer?.cancel();
    for (final call in _pending.values) {
      if (!call.completer.isCompleted) {
        call.completer.completeError(StateError(reason));
      }
    }
    _pending.clear();
    final streams = List<_RpcStream>.of(_streams.values);
    _streams.clear();
    for (final stream in streams) {
      stream.onError(StateError(reason));
    }
  }

  void _onChannelClosed() {
    if (_closed) return;
    _failAll('Disconnected');
    _onDisconnected();
  }

  Future<void> close() async {
    _pingTimer?.cancel();
    await _sub?.cancel();
    _failAll('Disconnected');
    await _channel?.close();
  }
}
