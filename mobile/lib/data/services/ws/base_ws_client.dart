import 'dart:async';
import 'dart:convert';
import 'dart:io';

typedef WsMessageHandler = void Function(String raw);
typedef WsErrorHandler = void Function(Object error);
typedef WsDoneHandler = void Function();

/// Lightweight WebSocket wrapper used by higher-level clients.
class BaseWsClient {
  static const _keepAliveInterval = Duration(seconds: 20);

  int _epoch = 0;
  WebSocket? _socket;
  StreamSubscription? _subscription;

  bool get isConnected => _socket?.readyState == WebSocket.open;

  Future<void> connect(
    String url, {
    required WsMessageHandler onMessage,
    WsErrorHandler? onError,
    WsDoneHandler? onDone,
  }) async {
    if (_socket != null) {
      return;
    }
    final epoch = ++_epoch;
    final dial = WebSocket.connect(url);
    final socket = await dial.timeout(
      const Duration(seconds: 8),
      onTimeout: () {
        unawaited(
          dial
              .then<void>((lateSocket) {
                unawaited(lateSocket.close());
              })
              .catchError((Object _) {}),
        );
        throw TimeoutException('relay dial timeout');
      },
    );
    if (epoch != _epoch) {
      unawaited(socket.close());
      throw StateError('connection superseded');
    }
    socket.pingInterval = _keepAliveInterval;
    _socket = socket;
    _subscription = socket.listen(
      (data) {
        if (epoch == _epoch && data is String) {
          onMessage(data);
        }
      },
      onError: (error) {
        if (epoch != _epoch) return;
        _clearConnection();
        onError?.call(error);
      },
      onDone: () {
        if (epoch != _epoch) return;
        _clearConnection();
        onDone?.call();
      },
    );
  }

  void sendJson(Map<String, dynamic> payload) {
    final socket = _requireOpenSocket();
    socket.add(jsonEncode(payload));
  }

  void sendRaw(String payload) {
    final socket = _requireOpenSocket();
    socket.add(payload);
  }

  Future<void> close() async {
    final subscription = _subscription;
    final socket = _socket;
    _clearConnection();
    // Detach synchronously. An old TCP close handshake must never gate a dial.
    unawaited(subscription?.cancel().catchError((Object _) {}));
    unawaited(socket?.close().then<void>((_) {}).catchError((Object _) {}));
  }

  void _clearConnection() {
    _epoch++;
    _subscription = null;
    _socket = null;
  }

  WebSocket _requireOpenSocket() {
    final socket = _socket;
    if (socket == null || socket.readyState != WebSocket.open) {
      _clearConnection();
      throw Exception('socket not connected');
    }
    return socket;
  }
}
