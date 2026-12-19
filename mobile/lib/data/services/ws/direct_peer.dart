import 'dart:async';
import 'dart:convert';

import 'package:flutter_webrtc/flutter_webrtc.dart';

const directOfferMethod = 'transport.webrtc.offer';

class DirectPeer {
  static const _channelLabel = 'muxagent-v1';
  static const _frameLimit = 32 * 1024;
  static const _bufferLimit = 256 * 1024;
  static const _timeout = Duration(seconds: 8);

  RTCPeerConnection? _connection;
  RTCDataChannel? _channel;
  bool _closed = false;
  bool _connected = false;

  Future<void> connect({
    required Future<String> Function(String offer) exchangeOffer,
    required void Function(String message) onMessage,
  }) async {
    final connection = await createPeerConnection({
      'iceServers': [
        {'urls': 'stun:stun.l.google.com:19302'},
      ],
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
    connection.onConnectionState = (state) {
      _connected =
          state == RTCPeerConnectionState.RTCPeerConnectionStateConnected;
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        unawaited(close().catchError((Object _) {}));
      }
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
      if (state == RTCDataChannelState.RTCDataChannelOpen &&
          !ready.isCompleted) {
        ready.complete();
      }
    };
    channel.onMessage = (message) {
      if (!_closed && !message.isBinary && message.text.length <= _frameLimit) {
        onMessage(message.text);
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
    await ready.future.timeout(_timeout);
  }

  Future<bool> send(String raw) async {
    final channel = _channel;
    if (_closed ||
        !_connected ||
        channel == null ||
        channel.state != RTCDataChannelState.RTCDataChannelOpen ||
        utf8.encode(raw).length > _frameLimit) {
      return false;
    }
    try {
      if (await channel.getBufferedAmount() >= _bufferLimit ||
          _closed ||
          !_connected) {
        return false;
      }
      await channel.send(RTCDataChannelMessage(raw));
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final connection = _connection;
    _channel = null;
    _connection = null;
    await connection?.dispose();
  }
}
