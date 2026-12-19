import 'dart:async';
import 'dart:convert';

import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'direct_frames.dart';

const directOfferMethod = 'transport.webrtc.offer';

List<String> iceAttempts(bool turnEnabled) =>
    ['lan', 'webrtc', if (turnEnabled) 'turn'];

List<Map<String, String>> iceServersFor({
  required String mode,
  required String? turnHost,
  Map<String, dynamic>? credentials,
}) {
  if (mode == 'lan') return [];
  if (turnHost == null || turnHost.isEmpty) {
    if (mode != 'webrtc') throw StateError('missing TURN host');
    return [{'urls': 'stun:stun.l.google.com:19302'}];
  }
  final servers = [{'urls': 'stun:$turnHost:3478'}];
  if (mode == 'turn') {
    final username = credentials?['username'];
    final password = credentials?['credential'];
    if (username is! String || username.isEmpty ||
        password is! String || password.isEmpty) {
      throw StateError('missing TURN credentials');
    }
    servers.add({
      'urls': 'turn:$turnHost:3478?transport=udp',
      'username': username,
      'credential': password,
    });
  }
  return servers;
}

class DirectPeer {
  static const _channelLabel = 'muxagent-v1';
  static const _bufferLimit = 256 * 1024;
  static const _timeout = Duration(seconds: 8);

  RTCPeerConnection? _connection;
  RTCDataChannel? _channel;
  bool _closed = false;
  bool active = false;
  Future<void> _tail = Future.value();
  void Function()? _lost;
  final _reader = DirectReader();

  Future<void> connect({
    required bool lan,
    required List<Map<String, String>> iceServers,
    required void Function(String path) onPath,
    required void Function() onLost,
    required void Function() onSuperseded,
    required Future<String> Function(String offer) exchangeOffer,
    required void Function(String message) onMessage,
  }) async {
    _lost = onLost;
    final connection = await createPeerConnection({
      'iceServers': iceServers,
    });
    if (_closed) {
      await connection.dispose();
      return;
    }
    _connection = connection;

    final gathered = Completer<void>();
    final ready = Completer<void>();
    connection.onIceGatheringState = (state) {
      if (state == RTCIceGatheringState.RTCIceGatheringStateComplete &&
          !gathered.isCompleted) {
        gathered.complete();
      }
    };
    void fail() {
      if (_closed) return;
      if (!ready.isCompleted)
        ready.completeError(StateError('direct peer closed'));
      _fail();
    }

    ready.future.ignore();
    connection.onConnectionState = (state) {
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
          state == RTCPeerConnectionState.RTCPeerConnectionStateClosed)
        fail();
    };

    final channel = await connection.createDataChannel(
      _channelLabel,
      RTCDataChannelInit()
        ..negotiated = true
        ..id = 0,
    );
    if (_closed) {
      await channel.close();
      return;
    }
    _channel = channel;
    channel.onDataChannelState = (state) {
      if (state == RTCDataChannelState.RTCDataChannelClosed) fail();
    };
    channel.onMessage = (message) {
      if (_closed) return;
      try {
        if (!message.isBinary && message.text == 'muxagent-superseded') {
          onSuperseded();
          return;
        }
        if (!message.isBinary &&
            (message.text == 'muxagent-path:LAN' ||
                message.text == 'muxagent-path:TURN' ||
                message.text == 'muxagent-path:WebRTC')) {
          active = true;
          onPath(message.text.split(':').last);
          if (!ready.isCompleted) ready.complete();
          return;
        }
        if (!message.isBinary &&
            (_reader.incomplete || message.text.length > frameLimit)) {
          fail();
          return;
        }
        final raw = message.isBinary
            ? _reader.add(message.binary)
            : message.text;
        if (raw != null) onMessage(raw);
      } on FormatException {
        fail();
      }
    };

    await connection.setLocalDescription(await connection.createOffer());
    await gathered.future.timeout(_timeout);
    if (_closed) return;
    final offer = (await connection.getLocalDescription())?.sdp;
    if (offer == null || offer.isEmpty) {
      throw StateError('WebRTC offer missing');
    }
    final answer = await exchangeOffer(offer);
    if (_closed) return;
    await connection.setRemoteDescription(
      RTCSessionDescription(answer, 'answer'),
    );
    await ready.future.timeout(lan ? const Duration(seconds: 3) : _timeout);
  }

  void _fail() {
    if (_closed) return;
    final notify = _lost;
    unawaited(close().catchError((Object _) {}));
    notify?.call();
  }

  Future<void> send(String raw) {
    final pending = _tail.then((_) => _send(raw));
    _tail = pending.catchError((Object _) {});
    return pending;
  }

  Future<void> _send(String raw) async {
    final channel = _channel;
    if (!active || _closed || channel == null)
      throw StateError('direct channel closed');
    final bytes = utf8.encode(raw);
    if (bytes.length > messageLimit)
      throw FormatException('Envelope too large');
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    Future<void> write(RTCDataChannelMessage frame) async {
      while (await channel.getBufferedAmount() >= _bufferLimit) {
        if (_closed || DateTime.now().isAfter(deadline))
          throw TimeoutException('direct buffer full');
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      if (_closed) throw StateError('direct channel closed');
      await channel.send(frame);
    }

    try {
      if (bytes.length <= frameLimit) {
        await write(RTCDataChannelMessage(raw));
      } else {
        for (final chunk in fragmentEnvelope(bytes)) {
          await write(RTCDataChannelMessage.fromBinary(chunk));
        }
      }
    } catch (_) {
      _fail();
      rethrow;
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    active = false;
    final connection = _connection;
    _channel = null;
    _connection = null;
    await connection?.dispose();
  }
}
