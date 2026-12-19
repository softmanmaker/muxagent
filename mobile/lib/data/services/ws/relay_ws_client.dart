import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:get/get.dart';
import 'package:muxagent/data/services/local/crypto_service.dart';

import '../../../domain/enums.dart';
import '../../../domain/master_key.dart';
import '../../../domain/paired_machine.dart';

import 'base_ws_client.dart';
import 'direct_peer.dart';
import 'models/rpc_transport_models.dart';
import 'models/ws_models.dart';
import 'ordered_transport_events.dart';
import 'session_crypto.dart';
import 'transport_error_classifier.dart';
import '../../repositories/session_manager.dart';
import 'token_service.dart';
import 'ws_types.dart';

@visibleForTesting
Map<String, dynamic> enrichEventPayloadWithMachineId(
  Map<String, dynamic> payload,
  String machineId,
) {
  final enriched = Map<String, dynamic>.from(payload);
  enriched.putIfAbsent('machineId', () => machineId);
  return enriched;
}

class RelayWsClient {
  final CryptoService _crypto;
  final TokenService _tokens;
  final SessionManager _sessions;
  final Ed25519 _ed25519 = Ed25519();
  final X25519 _x25519 = X25519();

  final BaseWsClient _ws = BaseWsClient();
  final relayConnected = false.obs;
  final connectionState = ConnState.disconnected.obs;
  Completer<void>? _registeredCompleter;
  Future<void>? _connectFuture;
  final _events = StreamController<WsEvent>.broadcast();
  final _errors = StreamController<WsErrorMessage>.broadcast();
  final _machineStatus = StreamController<WsMachineStatus>.broadcast();

  final Map<String, PairedMachine> _machines = {};
  final paths = <String, String>{}.obs;
  final _detached = <String>{};
  Timer? _relayRetry;
  final Map<String, DirectPeer> _directPeers = {};
  final Map<String, OrderedTransportEvents<WsEvent>> _orderedEvents = {};
  MasterKey? _masterKey;
  String? _connectedRelayHttpUrl;

  RelayWsClient({
    required CryptoService crypto,
    required TokenService tokens,
    required SessionManager sessions,
  }) : _sessions = sessions,
       _crypto = crypto,
       _tokens = tokens {
    _sessions.activeSessionIdsListenable.addListener(_pruneSessionTransports);
  }

  Stream<WsEvent> get events => _events.stream;
  Stream<WsErrorMessage> get errors => _errors.stream;
  Stream<WsMachineStatus> get machineStatus => _machineStatus.stream;

  bool get isConnected => _ws.isConnected;

  void _relayLost(Object error, String url) {
    final pending = _registeredCompleter;
    _registeredCompleter = null;
    if (pending != null && !pending.isCompleted) pending.completeError(error);
    relayConnected.value = false;
    _sessions.failPendingSessions(error);
    for (final id in _sessions.activeSessionIds) {
      if (_directPeers[id]?.active == true) {
        _detached.add(id);
      } else {
        _sessions.invalidateSession(id, error);
      }
    }
    _connectedRelayHttpUrl = null;
    if (_detached.isEmpty) {
      connectionState.value = ConnState.disconnected;
    } else {
      connectionState.value = ConnState.connected;
      _retryRelay(url);
    }
  }

  void _retryRelay(String url) {
    _relayRetry?.cancel();
    _relayRetry = Timer(const Duration(seconds: 5), () async {
      if (_detached.isEmpty || relayConnected.value) return;
      try {
        await connect(relayHttpUrl: url);
      } catch (_) {
        if (_detached.isNotEmpty) _retryRelay(url);
      }
    });
  }

  Future<void> connect({required String relayHttpUrl}) async {
    final targetRelayHttpUrl = _normalizeRelayHttpUrl(relayHttpUrl);
    if (_connectedRelayHttpUrl != null &&
        _connectedRelayHttpUrl != targetRelayHttpUrl) {
      debugPrint(
        '[WS] switching relay from $_connectedRelayHttpUrl to $targetRelayHttpUrl',
      );
      await resetConnection(reason: 'switch relay to $targetRelayHttpUrl');
    }

    if (relayConnected.value &&
        _connectedRelayHttpUrl == targetRelayHttpUrl &&
        _ws.isConnected) {
      connectionState.value = ConnState.connected;
      return;
    }
    if (relayConnected.value &&
        _connectedRelayHttpUrl == targetRelayHttpUrl &&
        !_ws.isConnected) {
      debugPrint(
        '[WS] stale relayConnected=true without open socket; resetting',
      );
      await resetConnection(reason: 'stale relay socket');
    }
    if (_connectFuture != null) {
      if (_detached.isEmpty) connectionState.value = ConnState.reconnecting;
      return _connectFuture!;
    }
    final pendingRegistration = _registeredCompleter;
    if (_ws.isConnected && pendingRegistration != null) {
      if (_detached.isEmpty) connectionState.value = ConnState.reconnecting;
      return pendingRegistration.future;
    }
    if (_detached.isEmpty) connectionState.value = ConnState.reconnecting;

    final future = _connectInternal(targetRelayHttpUrl);
    _connectFuture = future;
    try {
      await future;
    } finally {
      if (identical(_connectFuture, future)) {
        _connectFuture = null;
      }
    }
  }

  Future<void> _connectInternal(String relayHttpUrl) async {
    if (_ws.isConnected && !relayConnected.value) {
      await resetConnection(reason: 'stale relay registration');
    }

    if (_ws.isConnected) {
      return;
    }

    final masterKey = await _crypto.loadMasterKey();
    if (masterKey == null) {
      throw Exception('Master key not configured');
    }
    _masterKey = masterKey;

    final wsUrl = _wsUrlFromHttp(relayHttpUrl);
    await _ws.connect(
      wsUrl,
      onMessage: _handleMessage,
      onError: (err) => _relayLost(err, relayHttpUrl),
      onDone: () => _relayLost('socket closed', relayHttpUrl),
    );

    final connectToken = await _tokens.buildConnectToken(
      key: masterKey,
      expiresAt: DateTime.now().toUtc().add(const Duration(minutes: 30)),
    );

    _registeredCompleter = Completer<void>();
    debugPrint('[WS] connect masterId=${masterKey.id}');
    debugPrint('[WS] sending register as client to $wsUrl');
    _ws.sendJson(
      WsRegister(
        type: WsMessageType.register.value,
        role: WsRole.client.value,
        connectToken: connectToken,
      ).toJson(),
    );
    await _registeredCompleter!.future;
    _connectedRelayHttpUrl = relayHttpUrl;
    debugPrint('[WS] registered successfully');
  }

  Future<void> startSession({required PairedMachine machine}) async {
    if (!_ws.isConnected) {
      throw Exception('not connected');
    }
    final masterKey = _masterKey;
    if (masterKey == null) {
      throw Exception('master key missing');
    }

    _machines[machine.machineId] = machine;
    final machineToken = await _tokens.buildMachineToken(
      key: masterKey,
      machineId: machine.machineId,
      expiresAt: DateTime.now().toUtc().add(const Duration(minutes: 3)),
    );

    final keyPair = await _x25519.newKeyPair();
    final publicKey = await keyPair.extractPublicKey();
    final clientEphemeralPubB64 = base64Encode(publicKey.bytes);
    final sessionCompleter = Completer<void>();
    try {
      _sessions.beginSession(
        machineId: machine.machineId,
        clientEphemeralPubB64: clientEphemeralPubB64,
        clientEphemeralKeyPair: keyPair,
        completer: sessionCompleter,
      );
    } on StateError catch (e) {
      throw Exception(
        'session already in progress for ${machine.machineId}: ${e.message}',
      );
    }

    final sessionInitMessage =
        'muxagent-session-init-v1|${machine.machineId}|$clientEphemeralPubB64';
    final signature = await _crypto.signMessage(sessionInitMessage, masterKey);

    debugPrint('[WS] sending session_init for ${machine.machineId}');
    _ws.sendJson(
      WsSessionInit(
        type: WsMessageType.sessionInit.value,
        machineId: machine.machineId,
        machineToken: machineToken,
        clientEphemeralPub: clientEphemeralPubB64,
        signature: signature,
        force: true,
      ).toJson(),
    );
    await sessionCompleter.future;
    debugPrint('[WS] session established for ${machine.machineId}');
  }

  Future<void> acknowledgeNotification(String machineId, String id) async {
    final peer = _directPeers[machineId];
    if (peer != null && peer.active) await peer.send('muxagent-received:$id');
  }

  Future<void> endSession(String machineId) async {
    final peer = _directPeers[machineId];
    if (peer != null && peer.active) {
      try {
        await peer.send('muxagent-end');
      } catch (_) {}
    }
    if (!_ws.isConnected) {
      _sessions.endSession(machineId);
      return;
    }
    _ws.sendJson(
      WsSessionEnd(
        type: WsMessageType.sessionEnd.value,
        machineId: machineId,
      ).toJson(),
    );
    _sessions.endSession(machineId);
  }

  Future<RpcResponseEnvelopeDto> callRpc({
    required String machineId,
    required String method,
    Map<String, dynamic>? params,
  }) async {
    final session = _sessions.getSession(machineId);
    if (session == null) {
      throw Exception('no active session');
    }
    final msgId = _randomId();
    final payload = WsRpcPayload(
      method: method,
      params: params ?? <String, dynamic>{},
    ).toJson();
    final payloadBytes = utf8.encode(jsonEncode(payload));
    final encrypted = await session.encrypt(
      WsMessageType.rpc.value,
      msgId,
      Uint8List.fromList(payloadBytes),
    );
    final completer = _sessions.registerPendingRpc(machineId, msgId);
    // Invalidation can finish the RPC while native transport is sending.
    completer.future.ignore();
    try {
      await _sendEncrypted(
        WsEncryptedMessage(
          type: WsMessageType.rpc.value,
          machineId: machineId,
          msgId: msgId,
          nonce: encrypted.nonceB64,
          ciphertext: encrypted.ciphertextB64,
        ),
        session,
        relayOnly: method == directOfferMethod,
      );
    } catch (e) {
      _sessions.failPendingRpc(machineId, msgId, e);
      if (method != directOfferMethod) {
        await _handleMachineTransportFailure(machineId, e);
      }
      rethrow;
    }
    try {
      if (method == directOfferMethod) {
        return await completer.future.timeout(
          const Duration(seconds: 12),
          onTimeout: () {
            final error = TimeoutException('direct signaling timed out');
            _sessions.failPendingRpc(machineId, msgId, error);
            throw error;
          },
        );
      }
      return await completer.future;
    } catch (e) {
      if (method != directOfferMethod) {
        await _handleMachineTransportFailure(machineId, e);
      }
      rethrow;
    }
  }

  Future<T> callRpcDecoded<T>({
    required String machineId,
    required String method,
    required T Function(Map<String, dynamic> json) decode,
    Map<String, dynamic>? params,
  }) async {
    final envelope = await callRpc(
      machineId: machineId,
      method: method,
      params: params,
    );

    final error = envelope.error;
    if (error != null) {
      throw Exception(error);
    }

    final result = envelope.result;
    if (result == null) {
      return decode(const <String, dynamic>{});
    }
    if (result is Map<String, dynamic>) {
      return decode(result);
    }
    if (result is Map) {
      return decode(Map<String, dynamic>.from(result));
    }
    throw Exception('invalid rpc result for $method');
  }

  Future<void> resetConnection({Object? reason}) async {
    _relayRetry?.cancel();
    final error = reason ?? 'connection reset';
    _connectedRelayHttpUrl = null;
    relayConnected.value = false;
    connectionState.value = ConnState.disconnected;
    final completer = _registeredCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.completeError(error);
    }
    _registeredCompleter = null;
    await _ws.close();
    _sessions.endAll(error);
  }

  Future<void> close() async {
    await resetConnection();
    _sessions.activeSessionIdsListenable.removeListener(
      _pruneSessionTransports,
    );
    await _events.close();
    await _errors.close();
    await _machineStatus.close();
  }

  void _handleMessage(String raw, {String? directMachineId}) async {
    Map<String, dynamic> msg;
    try {
      msg = jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    final type = WsMessageType.fromValue(msg['type'] as String?);
    if (type == null) {
      return;
    }
    if (directMachineId != null &&
        (msg['machine_id'] != directMachineId ||
            (type != WsMessageType.rpc &&
                type != WsMessageType.response &&
                type != WsMessageType.event))) {
      return;
    }

    try {
      switch (type) {
        case WsMessageType.registered:
          relayConnected.value = true;
          connectionState.value = ConnState.connected;
          _registeredCompleter?.complete();
          _registeredCompleter = null;
          return;
        case WsMessageType.sessionAck:
          await _handleSessionAck(
            WsSessionAck.fromJson(msg),
            supportsDirect: msg['direct_version'] == 2,
          );
          return;
        case WsMessageType.sessionEnd:
          final id = WsSessionEnd.fromJson(msg).machineId;
          if (msg['reason'] == 'transport-lost' &&
              _directPeers[id]?.active == true) {
            _detached.add(id);
            return;
          }
          _sessions.invalidateSession(
            WsSessionEnd.fromJson(msg).machineId,
            StateError('session ended by relay'),
          );
          return;
        case WsMessageType.response:
          await _handleResponse(WsEncryptedMessage.fromJson(msg));
          return;
        case WsMessageType.event:
          await _handleEvent(WsEncryptedMessage.fromJson(msg));
          return;
        case WsMessageType.rpc:
          await _handleRpc(WsEncryptedMessage.fromJson(msg));
          return;
        case WsMessageType.machineOnline:
          _machineStatus.add(WsMachineStatus.fromJson(msg));
          return;
        case WsMessageType.machineOffline:
          final status = WsMachineStatus.fromJson(msg);
          if (_directPeers[status.machineId]?.active == true) {
            _detached.add(status.machineId);
            return;
          }
          _sessions.invalidateSession(
            status.machineId,
            StateError('machine offline'),
          );
          _machineStatus.add(status);
          return;
        case WsMessageType.error:
          final error = WsErrorMessage.fromJson(msg);
          debugPrint('[WS] error from relay: ${error.error}');
          if (_registeredCompleter != null) {
            final pending = _registeredCompleter;
            _registeredCompleter = null;
            if (pending != null && !pending.isCompleted)
              pending.completeError(error.error);
            if (error.error.toLowerCase().contains('revoked'))
              _sessions.endAll(error.error);
          } else {
            _errors.add(error);
            _sessions.failPendingSessions(error.error);
          }
          return;
        default:
          return;
      }
    } catch (_) {
      return;
    }
  }

  Future<void> _handleSessionAck(
    WsSessionAck msg, {
    required bool supportsDirect,
  }) async {
    final machineId = msg.machineId;
    final machineEphemeralPub = msg.machineEphemeralPub;
    final signature = msg.signature;
    if (machineId.isEmpty || machineEphemeralPub.isEmpty || signature.isEmpty) {
      _sessions.failSession(machineId, 'invalid session-ack');
      return;
    }
    final masterKey = _masterKey;
    final clientEphemeralKeyPair = _sessions.getClientEphemeralKeyPair(
      machineId,
    );
    final clientEphemeralPubB64 = _sessions.getClientEphemeralPub(machineId);
    if (masterKey == null ||
        clientEphemeralKeyPair == null ||
        clientEphemeralPubB64 == null) {
      _sessions.failSession(machineId, 'session state missing');
      return;
    }
    final sessionAckMessage =
        'muxagent-session-ack-v1|$machineId|$machineEphemeralPub';
    final verified = await _verifySignature(
      machineId,
      sessionAckMessage,
      signature,
    );
    if (!verified) {
      _sessions.failSession(machineId, 'invalid session-ack signature');
      return;
    }

    Uint8List remotePubBytes;
    try {
      remotePubBytes = base64Decode(machineEphemeralPub);
    } catch (_) {
      _sessions.failSession(machineId, 'invalid machine ephemeral pub');
      return;
    }
    if (remotePubBytes.length != 32) {
      _sessions.failSession(machineId, 'invalid machine ephemeral pub');
      return;
    }
    final sharedSecret = await _x25519.sharedSecretKey(
      keyPair: clientEphemeralKeyPair,
      remotePublicKey: SimplePublicKey(
        remotePubBytes,
        type: KeyPairType.x25519,
      ),
    );
    final sharedBytes = await sharedSecret.extractBytes();
    final transcript = '$clientEphemeralPubB64|$machineEphemeralPub|$machineId';
    final sessionKey = await SessionCrypto.deriveSessionKey(
      Uint8List.fromList(sharedBytes),
      transcript,
    );
    if (!identical(
      _sessions.getClientEphemeralKeyPair(machineId),
      clientEphemeralKeyPair,
    )) {
      return;
    }
    final session = SessionCrypto(machineId: machineId, key: sessionKey);
    _orderedEvents.remove(machineId)?.close();
    _orderedEvents[machineId] = OrderedTransportEvents(
      deliver: _events.add,
      onGap: () {
        if (identical(_sessions.getSession(machineId), session)) {
          unawaited(resetConnection(reason: 'event stream interrupted'));
        }
      },
    );
    paths[machineId] = 'Relay';
    _sessions.activateSession(machineId, session);
    if (supportsDirect) await _connectDirect(session);
    if (identical(_sessions.getSession(machineId), session))
      _sessions.completeSession(machineId);
  }

  void _pruneSessionTransports() {
    for (final id in paths.keys.toList()) {
      if (!_sessions.hasSession(id)) {
        paths.remove(id);
        _detached.remove(id);
      }
    }
    if (_detached.isEmpty && !relayConnected.value && paths.isEmpty) {
      connectionState.value = ConnState.disconnected;
    }
    for (final machineId in _orderedEvents.keys.toList()) {
      if (!_sessions.hasSession(machineId)) {
        _orderedEvents.remove(machineId)?.close();
      }
    }
    for (final machineId in _directPeers.keys.toList()) {
      if (!_sessions.hasSession(machineId)) {
        final peer = _directPeers.remove(machineId)!;
        unawaited(_closeDirect(peer));
      }
    }
  }

  Future<void> _closeDirect(DirectPeer peer) async {
    try {
      await peer.close();
    } catch (error) {
      debugPrint('[WebRTC] peer cleanup failed: ${error.runtimeType}');
    }
  }

  Future<void> _connectDirect(SessionCrypto session) async {
    final id = session.machineId;
    for (final mode in ['lan', 'webrtc']) {
      if (!identical(_sessions.getSession(id), session) || !_ws.isConnected)
        return;
      final peer = DirectPeer();
      _directPeers[id] = peer;
      bool current() =>
          identical(_directPeers[id], peer) &&
          identical(_sessions.getSession(id), session);
      try {
        await peer.connect(
          lan: mode == 'lan',
          exchangeOffer: (offer) async {
            if (!current()) throw StateError('session ended');
            return callRpcDecoded(
              machineId: id,
              method: directOfferMethod,
              params: {'sdp': offer, 'mode': mode},
              decode: (json) => json['sdp'] as String,
            );
          },
          onPath: (path) {
            if (current()) paths[id] = path;
          },
          onLost: () {
            if (!current() || paths[id] == 'Relay') return;
            _directPeers.remove(id);
            if (_detached.contains(id) || !_ws.isConnected) {
              _sessions.invalidateSession(
                id,
                StateError('direct channel closed'),
              );
              final machine = _machines[id];
              if (machine != null) unawaited(_reopen(machine));
            } else {
              paths[id] = 'Relay';
            }
          },
          onMessage: (raw) {
            if (current()) _handleMessage(raw, directMachineId: id);
          },
        );
        return;
      } catch (_) {
        if (current()) _directPeers.remove(id);
        await _closeDirect(peer);
      }
    }
  }

  Future<void> _reopen(PairedMachine machine) async {
    try {
      await connect(relayHttpUrl: machine.relayHttpUrl);
      if (!_sessions.hasSession(machine.machineId))
        await startSession(machine: machine);
    } catch (_) {
      // A later machine-online event can restore this session.
    }
  }

  Future<void> _sendEncrypted(
    WsEncryptedMessage message,
    SessionCrypto session, {
    bool relayOnly = false,
  }) async {
    final machineId = session.machineId;
    if (!identical(_sessions.getSession(machineId), session)) {
      throw StateError('session ended');
    }
    final payload = message.toJson();
    final peer = _directPeers[machineId];
    if (!relayOnly && peer != null && peer.active) {
      await peer.send(jsonEncode(payload));
      return;
    }
    if (_detached.contains(machineId))
      throw StateError('direct channel closed');
    if (!identical(_sessions.getSession(machineId), session)) {
      throw StateError('session ended');
    }
    _ws.sendJson(payload);
  }

  Future<void> _handleResponse(WsEncryptedMessage msg) async {
    final machineId = msg.machineId;
    final msgId = msg.msgId;
    final nonce = msg.nonce;
    final ciphertext = msg.ciphertext;
    final session = _sessions.getSession(machineId);
    if (session == null) {
      return;
    }
    Uint8List plaintext;
    try {
      plaintext = await session.decrypt(
        WsMessageType.response.value,
        msgId,
        nonce,
        ciphertext,
      );
    } catch (_) {
      return;
    }
    final decoded = jsonDecode(utf8.decode(plaintext)) as Map<String, dynamic>;
    _sessions.resolvePendingRpc(
      machineId,
      msgId,
      RpcResponseEnvelopeDto.fromJson(decoded),
    );
  }

  Future<void> _handleEvent(WsEncryptedMessage msg) async {
    final machineId = msg.machineId;
    final msgId = msg.msgId;
    final nonce = msg.nonce;
    final ciphertext = msg.ciphertext;
    final state = _sessions.getState(machineId);
    final pendingSession = state?.sessionCompleter;
    if (pendingSession != null && state?.session == null) {
      await pendingSession.future;
    }
    if (!identical(_sessions.getState(machineId), state)) return;
    final session = state?.session;
    if (session == null) return;
    Uint8List plaintext;
    try {
      plaintext = await session.decrypt(
        WsMessageType.event.value,
        msgId,
        nonce,
        ciphertext,
      );
    } catch (_) {
      return;
    }
    final decoded = jsonDecode(utf8.decode(plaintext)) as Map<String, dynamic>;
    if (!identical(_sessions.getSession(machineId), session)) return;
    final event = WsEvent(
      type: WsMessageType.event.value,
      payload: enrichEventPayloadWithMachineId(decoded, machineId),
    );
    final order = _orderedEvents[machineId];
    if (order == null) {
      _events.add(event);
    } else {
      order.add(msgId, event);
    }
  }

  Future<bool> _verifySignature(
    String machineId,
    String message,
    String signatureB64,
  ) async {
    final machine = _machines[machineId];
    if (machine == null) {
      return false;
    }
    Uint8List signatureBytes;
    Uint8List publicKeyBytes;
    try {
      signatureBytes = base64Decode(signatureB64);
      publicKeyBytes = base64Decode(machine.machineSignPubB64);
    } catch (_) {
      return false;
    }
    final signature = Signature(
      signatureBytes,
      publicKey: SimplePublicKey(publicKeyBytes, type: KeyPairType.ed25519),
    );
    return _ed25519.verify(utf8.encode(message), signature: signature);
  }

  String _normalizeRelayHttpUrl(String relayHttpUrl) {
    final uri = Uri.parse(relayHttpUrl);
    final normalized = Uri(
      scheme: uri.scheme,
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
      path: uri.path == '/' ? '' : uri.path,
    ).toString();
    return normalized.endsWith('/')
        ? normalized.substring(0, normalized.length - 1)
        : normalized;
  }

  String _wsUrlFromHttp(String httpUrl) {
    final uri = Uri.parse(httpUrl);
    final scheme = uri.scheme == 'https' ? 'wss' : 'ws';
    return Uri(
      scheme: scheme,
      host: uri.host,
      port: uri.port,
      path: '/ws',
    ).toString();
  }

  String _randomId() {
    final rand = Random.secure();
    final bytes = Uint8List(16);
    for (var i = 0; i < bytes.length; i++) {
      bytes[i] = rand.nextInt(256);
    }
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  Future<void> _handleMachineTransportFailure(
    String machineId,
    Object error,
  ) async {
    if (_isRelayTransportFailure(error)) {
      await resetConnection(reason: error);
      return;
    }
    if (_isMachineSessionFailure(error)) {
      _sessions.invalidateSession(machineId, error);
    }
  }

  bool _isRelayTransportFailure(Object error) {
    return isRelaySocketError(error);
  }

  bool _isMachineSessionFailure(Object error) {
    return isRecoverableSessionTransportError(error);
  }

  Future<void> _handleRpc(WsEncryptedMessage msg) async {
    final machineId = msg.machineId;
    final msgId = msg.msgId;
    final nonce = msg.nonce;
    final ciphertext = msg.ciphertext;
    final session = _sessions.getSession(machineId);
    if (session == null) {
      return;
    }
    Uint8List plaintext;
    try {
      plaintext = await session.decrypt(
        WsMessageType.rpc.value,
        msgId,
        nonce,
        ciphertext,
      );
    } catch (_) {
      return;
    }
    final decoded = WsRpcPayload.fromJson(
      jsonDecode(utf8.decode(plaintext)) as Map<String, dynamic>,
    );
    final method = decoded.method;
    final params = decoded.params ?? {};

    if (method == 'echo') {
      _events.add(WsEvent(type: 'echo', payload: params));
      await _sendResponse(machineId, msgId, params, null);
    } else {
      await _sendResponse(machineId, msgId, null, 'unknown method: $method');
    }
  }

  Future<void> _sendResponse(
    String machineId,
    String msgId,
    Map<String, dynamic>? result,
    String? error,
  ) async {
    final session = _sessions.getSession(machineId);
    if (session == null) {
      return;
    }
    final responsePayload = {'result': result, 'error': error ?? ''};
    final payloadBytes = utf8.encode(jsonEncode(responsePayload));
    final encrypted = await session.encrypt(
      WsMessageType.response.value,
      msgId,
      Uint8List.fromList(payloadBytes),
    );
    await _sendEncrypted(
      WsEncryptedMessage(
        type: WsMessageType.response.value,
        machineId: machineId,
        msgId: msgId,
        nonce: encrypted.nonceB64,
        ciphertext: encrypted.ciphertextB64,
      ),
      session,
    );
  }
}
