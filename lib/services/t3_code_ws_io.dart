import 'dart:async';
import 'dart:io';

import 't3_agent_service.dart';

/// Real channel on native platforms, built on `dart:io` WebSocket.
class RealT3WsChannel implements T3WsChannel {
  RealT3WsChannel(Uri url, {Duration timeout = const Duration(seconds: 15)}) {
    _ready = Completer<void>();
    _ready!.future.then((_) {}, onError: (Object _, StackTrace __) {});
    _controller = StreamController<String>.broadcast();
    final connecting = WebSocket.connect(url.toString()).timeout(timeout);
    _socket = connecting;
    connecting.then((socket) {
      if (_isClosed) {
        unawaited(socket.close());
        return;
      }
      if (!_ready!.isCompleted) _ready!.complete();
      socket.cast<String>().listen((message) {
        if (!_controller!.isClosed) _controller!.add(message);
      }, onDone: _closed);
    }, onError: (Object e) {
      if (!_ready!.isCompleted) _ready!.completeError(e);
      _closed();
    });
  }

  Future<WebSocket>? _socket;
  Completer<void>? _ready;
  StreamController<String>? _controller;
  bool _isClosed = false;

  @override
  Future<void> get ready => _ready!.future;

  @override
  Stream<String> get messages => _controller!.stream;

  @override
  void send(String message) {
    _socket?.then((socket) {
      if (!_isClosed) socket.add(message);
    }, onError: (_) {});
  }

  @override
  Future<void> close() async {
    _isClosed = true;
    try {
      final socket = await _socket;
      if (socket != null) await socket.close();
    } catch (_) {
      // The connect may already have failed; nothing left to close.
    }
    if (!_ready!.isCompleted) {
      _ready!.completeError(StateError('WebSocket closed.'));
    }
    if (!_controller!.isClosed) await _controller!.close();
  }

  void _closed() {
    if (_isClosed) return;
    _isClosed = true;
    if (!_ready!.isCompleted) {
      _ready!.completeError(StateError('WebSocket closed.'));
    }
    if (!_controller!.isClosed) _controller!.close();
  }
}
