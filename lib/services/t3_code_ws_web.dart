import 'dart:async';
import 'dart:js_interop';

import 't3_agent_service.dart';

@JS()
extension type _JSWebSocket(JSObject _) {
  external _JSWebSocket.fromUrl(String url);
  external void send(JSString data);
  external void close();
  external void addEventListener(JSString type, JSFunction? callback);
}

@JS()
extension type _JSWebSocketEvent(JSObject _) implements JSObject {
  external JSAny? get data;
}

/// Real channel on web, built on the browser WebSocket API.
class RealT3WsChannel implements T3WsChannel {
  RealT3WsChannel(Uri url, {Duration timeout = const Duration(seconds: 15)}) {
    final socket = _JSWebSocket.fromUrl(url.toString());
    _socket = socket;
    _ready = Completer<void>();
    _ready!.future.then((_) {}, onError: (Object _, StackTrace __) {});
    _controller = StreamController<String>.broadcast();
    _timeout = Timer(timeout, () {
      if (_ready!.isCompleted) return;
      _ready!.completeError(TimeoutException('WebSocket connect timed out'));
      socket.close();
    });
    socket.addEventListener(
        'open'.toJS,
        ((JSAny? _) {
          _timeout?.cancel();
          if (!_ready!.isCompleted) _ready!.complete();
        }).toJS);
    socket.addEventListener(
        'message'.toJS,
        ((JSAny? event) {
          final data = (event as _JSWebSocketEvent?)?.data?.dartify();
          if (data is String) _controller!.add(data);
        }).toJS);
    socket.addEventListener(
        'error'.toJS,
        ((JSAny? _) {
          _timeout?.cancel();
          if (!_ready!.isCompleted) {
            _ready!.completeError(StateError('WebSocket error'));
          }
        }).toJS);
    socket.addEventListener(
        'close'.toJS,
        ((JSAny? _) {
          _timeout?.cancel();
          if (!_ready!.isCompleted) {
            _ready!.completeError(StateError('WebSocket closed'));
          }
          if (!_controller!.isClosed) _controller!.close();
        }).toJS);
  }

  _JSWebSocket? _socket;
  Completer<void>? _ready;
  StreamController<String>? _controller;
  Timer? _timeout;

  @override
  Future<void> get ready => _ready!.future;

  @override
  Stream<String> get messages => _controller!.stream;

  @override
  void send(String message) {
    _socket?.send(message.toJS);
  }

  @override
  Future<void> close() async {
    _timeout?.cancel();
    _socket?.close();
    if (!_ready!.isCompleted) {
      _ready!.completeError(StateError('WebSocket closed.'));
    }
    if (!_controller!.isClosed) await _controller!.close();
  }
}
