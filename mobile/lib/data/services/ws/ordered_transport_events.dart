import 'dart:async';

/// A relay session sends events on two independently ordered connections.
class OrderedTransportEvents<T extends Object> {
  static const _prefix = 'webrtc-event-';
  static const _maxPending = 256;
  static const _gapTimeout = Duration(seconds: 2);

  final void Function(T event) deliver;
  final void Function() onGap;
  final Map<int, T> _pending = {};
  int _next = 1;
  Timer? _timer;
  bool _closed = false;

  OrderedTransportEvents({required this.deliver, required this.onGap});

  void add(String messageId, T event) {
    if (_closed) return;
    final seq = messageId.startsWith(_prefix)
        ? int.tryParse(messageId.substring(_prefix.length))
        : null;
    if (seq == null) {
      deliver(event); // Legacy WebSocket-only daemon.
      return;
    }
    if (seq < _next) return;
    _pending.putIfAbsent(seq, () => event);
    final previousNext = _next;
    while (_pending.containsKey(_next)) {
      deliver(_pending.remove(_next++)!);
    }
    if (_next != previousNext) {
      _timer?.cancel();
      _timer = null;
    }
    if (_pending.length >= _maxPending) {
      _recover();
    } else if (_pending.isNotEmpty) {
      _timer ??= Timer(_gapTimeout, _recover);
    }
  }

  void _recover() {
    close();
    onGap();
  }

  void close() {
    _closed = true;
    _pending.clear();
    _timer?.cancel();
    _timer = null;
  }
}
