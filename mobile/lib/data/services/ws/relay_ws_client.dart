import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:get/get.dart';
import 'package:shared_preferences/shared_preferences.dart';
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
  int _socketEpoch = 0;
  final _generation = <String, int>{};
  final _previousKeys = <String, String>{};
  final _yielded = <String>{};
  final _takenOver = <String>{}.obs;
  final _takeovers = StreamController<String>.broadcast(sync: true);
  Stream<String> get takeovers => _takeovers.stream;
  bool takenOver(String id) => _takenOver.contains(id);
  static const _ownerPrefs = 'phone_session_ownership_v1';
  SharedPreferences? _preferences;

  // Only keep public correlation values and paused machine IDs. Restarting
  // a suspended app must not silently turn an automatic retry into a takeover.
  Future<void> restoreOwnership() async {
    final prefs = await SharedPreferences.getInstance();
    _preferences = prefs;
    final raw = prefs.getString(_ownerPrefs);
    if (raw == null) return;
    try {
      final saved = jsonDecode(raw) as Map<String, dynamic>;
      for (final entry in saved.entries) {
        if (entry.value == false) {
          _takenOver.add(entry.key);
        } else if (entry.value is String) {
          _previousKeys[entry.key] = entry.value as String;
        }
      }
    } catch (_) {
      debugPrint('[WS] Ignoring invalid saved connection state');
    }
  }

  void _persistOwnership() {
    final prefs = _preferences;
    if (prefs == null) return;
    final state = <String, dynamic>{
      ..._previousKeys,
      for (final id in _takenOver) id: false,
    };
    unawaited(
      prefs
          .setString(_ownerPrefs, jsonEncode(state))
          .catchError((Object _) => false),
    );
  }

  void _superseded(String id) {
    if (takenOver(id)) return;
    _takenOver.add(id);
    _forget(id, StateError('session taken over by another device'));
    _persistOwnership();
    if (!_takeovers.isClosed) _takeovers.add(id);
  }

  @visibleForTesting
  void receiveRelayFrame(String raw) => _handleMessage(raw);

  final _negotiating = <String, SessionCrypto>{};
  final _upgrades = <String, Timer>{};
  final _reconnects = StreamController<String>.broadcast();
  Stream<String> get reconnects => _reconnects.stream;
  final syncing = <String>{}.obs;
  final _states = <String, Rx<ConnState>>{};
  Rx<ConnState> stateFor(String id) =>
      _states.putIfAbsent(id, () => ConnState.disconnected.obs);
  bool yielded(String id) => _yielded.contains(id) || takenOver(id);
  int generation(String id) => _generation[id] ?? 0;
  void _forget(String id, Object error) {
    _generation[id] = generation(id) + 1;
    _upgrades.remove(id)?.cancel();
    _negotiating.remove(id);
    syncing.remove(id);
    final previous = _sessions.getClientEphemeralPub(id);
    if (previous != null) _previousKeys[id] = previous;
    _sessions.invalidateSession(id, error);
    stateFor(id).value = ConnState.disconnected;
  }

  void replace(String id, {bool explicit = false}) {
    _forget(id, StateError('session superseded'));
    // This method is only entered for a confirmed restart. A dial or
    // registration left in flight by a suspended app must not be joined.
    if (_connectFuture != null && !relayConnected.value) {
      _socketEpoch++;
      _connectFuture = null;
      final waiter = _registeredCompleter;
      _registeredCompleter = null;
      if (waiter != null && !waiter.isCompleted)
        waiter.completeError(StateError('connection superseded'));
      unawaited(_ws.close());
    }
    if (explicit) {
      _yielded.remove(id);
      _takenOver.remove(id);
      _previousKeys.remove(id);
      _persistOwnership();
    }
    if (!yielded(id)) stateFor(id).value = ConnState.reconnecting;
  }

  void _lost(String id, Object error) {
    _forget(id, error);
    if (!yielded(id) && !_reconnects.isClosed) _reconnects.add(id);
  }

  void networkChanged() {
    _socketEpoch++;
    _connectFuture = null;
    _relayRetry?.cancel();
    final pending = _registeredCompleter;
    _registeredCompleter = null;
    if (pending != null && !pending.isCompleted)
      pending.completeError(StateError('network changed'));
    _connectedRelayHttpUrl = null;
    relayConnected.value = false;
    unawaited(_ws.close());
    for (final id in _machines.keys.toList()) {
      replace(id);
    }
    connectionState.value = ConnState.reconnecting;
  }

  Future<bool> probe(String id, {bool? sync}) async {
    final session = _sessions.getSession(id);
    if (session == null) return false;
    final responses = _sessions.getState(id)?.responsesReceived;
    try {
      await callRpc(
        machineId: id,
        method: 'echo',
        params: {if (sync != null) 'syncing': sync},
      );
      // A capacity error is still an authenticated response from this session.
      return identical(session, _sessions.getSession(id));
    } catch (error) {
      if (error == 'rpc timeout' &&
          identical(session, _sessions.getSession(id))) {
        // A different authenticated reply during this echo proves liveness.
        if (responses != _sessions.getState(id)?.responsesReceived) return true;
        if (sync == null) {
          await _handleMachineTransportFailure(id, error, probe: true);
        }
      }
      return false;
    }
  }

  void setSyncing(String id, bool value) {
    if (value) {
      syncing.add(id);
    } else {
      syncing.remove(id);
    }
    if (_sessions.hasSession(id)) unawaited(probe(id, sync: value));
  }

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
        _lost(id, error);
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
      // An independent DataChannel can outlive the shared registration.
      _relayLost(StateError('stale relay socket'), targetRelayHttpUrl);
      await _ws.close();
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

    final epoch = ++_socketEpoch;
    final future = _connectInternal(targetRelayHttpUrl, epoch);
    _connectFuture = future;
    try {
      await future;
    } catch (e) {
      if (epoch == _socketEpoch) {
        unawaited(_ws.close());
        _registeredCompleter = null;
        _relayLost(e, targetRelayHttpUrl);
      }
      rethrow;
    } finally {
      if (identical(_connectFuture, future)) {
        _connectFuture = null;
      }
    }
  }

  Future<void> _connectInternal(String relayHttpUrl, int epoch) async {
    void check() {
      if (epoch != _socketEpoch) throw StateError('connection superseded');
    }

    if (_ws.isConnected && !relayConnected.value) {
      await _ws.close();
      check();
    }

    if (_ws.isConnected) {
      return;
    }

    final masterKey = await _crypto.loadMasterKey();
    if (masterKey == null) {
      throw Exception('Master key not configured');
    }
    check();
    _masterKey = masterKey;

    final wsUrl = _wsUrlFromHttp(relayHttpUrl);
    await _ws.connect(
      wsUrl,
      onMessage: (raw) {
        if (epoch == _socketEpoch) _handleMessage(raw);
      },
      onError: (err) => _relayLost(err, relayHttpUrl),
      onDone: () => _relayLost('socket closed', relayHttpUrl),
    );

    final connectToken = await _tokens.buildConnectToken(
      key: masterKey,
      expiresAt: DateTime.now().toUtc().add(const Duration(minutes: 30)),
    );

    check();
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
    await _registeredCompleter!.future.timeout(const Duration(seconds: 6));
    check();
    _connectedRelayHttpUrl = relayHttpUrl;
    debugPrint('[WS] registered successfully');
  }

  final _revoking = <String, Completer<bool>>{};

  Future<void> revokeMachine(String id) async {
    final key = _masterKey;
    if (key == null || !_ws.isConnected || _revoking.containsKey(id)) {
      throw StateError('Relay unavailable');
    }
    final result = Completer<bool>();
    _revoking[id] = result;
    try {
      final expires = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 120;
      final signature = await _crypto.signMessage(
        'muxagent-machine-revoke-v1|$id|$expires',
        key,
      );
      _ws.sendJson({
        'type': 'machine-revoke',
        'machine_id': id,
        'expires': expires,
        'signature': signature,
      });
      if (!await result.future.timeout(const Duration(seconds: 15))) {
        throw StateError('Relay rejected revocation');
      }
      _stopRevokedMachine(id);
    } finally {
      _revoking.remove(id);
    }
  }

  void _stopRevokedMachine(String id) {
    _yielded.add(id);
    _forget(id, StateError('Machine revoked'));
    _machines.remove(id);
    _detached.remove(id);
    _takenOver.remove(id);
    _previousKeys.remove(id);
    _persistOwnership();
    _pruneSessionTransports();
  }

  Future<void> startSession({required PairedMachine machine}) async {
    if (!_ws.isConnected) {
      throw Exception('not connected');
    }
    final masterKey = _masterKey;
    if (masterKey == null) {
      throw Exception('master key missing');
    }

    final id = machine.machineId;
    if (yielded(id)) throw StateError('session taken over by another device');
    final pending = _sessions.getState(id)?.sessionCompleter;
    if (pending != null) return pending.future;
    if (_sessions.hasSession(id)) return;
    final attempt = generation(id);
    final epoch = _socketEpoch;
    stateFor(id).value = ConnState.reconnecting;
    _machines[id] = machine;
    final machineToken = await _tokens.buildMachineToken(
      key: masterKey,
      machineId: machine.machineId,
      expiresAt: DateTime.now().toUtc().add(const Duration(minutes: 3)),
    );

    final keyPair = await _x25519.newKeyPair();
    final publicKey = await keyPair.extractPublicKey();
    final clientEphemeralPubB64 = base64Encode(publicKey.bytes);
    if (epoch != _socketEpoch || attempt != generation(id) || !_ws.isConnected)
      throw StateError('session superseded');
    final joined = _sessions.getState(id)?.sessionCompleter;
    if (joined != null) return joined.future;
    if (_sessions.hasSession(id)) return;
    final sessionCompleter = Completer<void>();
    sessionCompleter.future.ignore();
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
    if (epoch != _socketEpoch ||
        attempt != generation(id) ||
        _sessions.getClientEphemeralPub(id) != clientEphemeralPubB64)
      throw StateError('session superseded');
    final init = WsSessionInit(
      type: WsMessageType.sessionInit.value,
      machineId: machine.machineId,
      machineToken: machineToken,
      clientEphemeralPub: clientEphemeralPubB64,
      signature: signature,
      force: true,
    ).toJson();
    final previous = _previousKeys[id];
    if (previous != null) init['replaces'] = previous;
    _ws.sendJson(init);
    _previousKeys[id] = clientEphemeralPubB64;
    _persistOwnership();
    await sessionCompleter.future;
    debugPrint('[WS] session established for ${machine.machineId}');
  }

  Future<void> acknowledgeNotification(String machineId, String id) async {
    final peer = _directPeers[machineId];
    if (peer != null && peer.active) await peer.send('muxagent-received:$id');
  }

  Future<void> endSession(String machineId) async {
    _yielded.add(machineId);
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
    if (!identical(session, _sessions.getSession(machineId)))
      throw StateError('session superseded');
    final timeout = switch (method) {
      'echo' =>
        syncing.contains(machineId)
            ? const Duration(seconds: 12)
            : const Duration(seconds: 4),
      'session.load' => const Duration(seconds: 60),
      'session.historyPage' => const Duration(seconds: 30),
      'events.head' ||
      'events.resync' ||
      'events.resyncPage' ||
      'events.notification' => const Duration(seconds: 12),
      _ => null,
    };
    final completer = _sessions.registerPendingRpc(
      machineId,
      msgId,
      timeout: timeout,
    );
    // Complete on invalidation even if the native channel is backpressured.
    unawaited(
      _sendEncrypted(
        WsEncryptedMessage(
          type: WsMessageType.rpc.value,
          machineId: machineId,
          msgId: msgId,
          nonce: encrypted.nonceB64,
          ciphertext: encrypted.ciphertextB64,
        ),
        session,
        relayOnly: method == directOfferMethod,
      ).catchError((Object error) {
        _sessions.failPendingRpc(machineId, msgId, error);
      }),
    );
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
      // Probes evaluate liveness above. A slow history or metadata RPC
      // during catch-up must not tear down the session on its own.
      final syncTimeout =
          e == 'rpc timeout' &&
          (syncing.contains(machineId) ||
              method == 'echo' ||
              method == 'session.load' ||
              method == 'session.historyPage' ||
              method == 'events.resync' ||
              method == 'events.resyncPage' ||
              method == 'events.head');
      if (!syncTimeout &&
          method != directOfferMethod &&
          identical(session, _sessions.getSession(machineId))) {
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
    _socketEpoch++;
    _connectFuture = null;
    for (final id in _machines.keys.toList()) {
      _forget(id, reason ?? 'connection reset');
    }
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
    _sessions.endAll(error);
    await _ws.close();
  }

  Future<void> close() async {
    await resetConnection();
    _sessions.activeSessionIdsListenable.removeListener(
      _pruneSessionTransports,
    );
    await _takeovers.close();
    await _reconnects.close();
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
    if (directMachineId == null && msg['type'] == 'machine-revoke-result') {
      final pending = _revoking[msg['machine_id']];
      if (pending != null && !pending.isCompleted) {
        pending.complete(msg['ok'] == true);
      }
      return;
    }
    if (directMachineId == null && msg['type'] == 'machine-revoked') {
      final id = msg['machine_id'];
      if (id is String && _machines.containsKey(id)) _stopRevokedMachine(id);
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
          final echoed = msg['client_ephemeral_pub'];
          if (echoed != null &&
              echoed !=
                  _sessions.getClientEphemeralPub(msg['machine_id'] as String))
            return;
          await _handleSessionAck(
            WsSessionAck.fromJson(msg),
            supportsDirect: msg['direct_version'] == 2,
          );
          return;
        case WsMessageType.sessionEnd:
          final id = WsSessionEnd.fromJson(msg).machineId;
          if (msg['reason'] == 'revoked') {
            _stopRevokedMachine(id);
            return;
          }
          if (msg['reason'] == 'superseded') {
            if (msg['client_ephemeral_pub'] != null &&
                msg['client_ephemeral_pub'] !=
                    (_sessions.getClientEphemeralPub(id) ?? _previousKeys[id]))
              return;
            _superseded(id);
            return;
          }
          if (msg['reason'] == 'transport-lost' &&
              _directPeers[id]?.active == true) {
            _detached.add(id);
            return;
          }
          _lost(id, StateError('session ended by relay'));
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
          _lost(status.machineId, StateError('machine offline'));
          _machineStatus.add(status);
          return;
        case WsMessageType.error:
          final error = WsErrorMessage.fromJson(msg);
          final machine = msg['machine_id'];
          if (machine is String && msg['client_ephemeral_pub'] != null) {
            if (_sessions.getClientEphemeralPub(machine) !=
                msg['client_ephemeral_pub'])
              return;
            if (error.error == 'machine revoked') {
              _stopRevokedMachine(machine);
              return;
            }
            if (msg['busy'] == true) {
              _superseded(machine);
              return;
            }
            _forget(machine, error.error);
            return;
          }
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
    if (!identical(
      _sessions.getClientEphemeralKeyPair(machineId),
      clientEphemeralKeyPair,
    ))
      return;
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
          _lost(machineId, StateError('event stream interrupted'));
        }
      },
    );
    paths[machineId] = 'Relay';
    _sessions.activateSession(machineId, session);
    _previousKeys[machineId] = clientEphemeralPubB64;
    stateFor(machineId).value = ConnState.connected;
    if (supportsDirect && identical(_sessions.getSession(machineId), session)) {
      unawaited(_negotiate(session));
    }
  }

  void _pruneSessionTransports() {
    for (final id in paths.keys.toList()) {
      if (!_sessions.hasSession(id)) {
        paths.remove(id);
        _upgrades.remove(id)?.cancel();
        stateFor(id).value = ConnState.disconnected;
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

  void _retryDirect(SessionCrypto session) {
    final id = session.machineId;
    if (!identical(_sessions.getSession(id), session) || _detached.contains(id))
      return;
    _upgrades.remove(id)?.cancel();
    _upgrades[id] = Timer(const Duration(seconds: 30), () {
      if (identical(_sessions.getSession(id), session) && paths[id] == 'Relay')
        unawaited(_negotiate(session));
    });
  }

  Future<void> _negotiate(SessionCrypto session) async {
    final id = session.machineId;
    if (_negotiating[id] == session || _detached.contains(id)) return;
    _negotiating[id] = session;
    try {
      await _connectDirect(session);
    } finally {
      if (_negotiating[id] == session) _negotiating.remove(id);
      if (paths[id] == 'Relay') _retryDirect(session);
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
          onSuperseded: () {
            if (current()) _superseded(id);
          },
          onLost: () {
            if (!current() || paths[id] == 'Relay') return;
            _directPeers.remove(id);
            if (_detached.contains(id) || !_ws.isConnected) {
              _lost(id, StateError('direct channel closed'));
            } else {
              paths[id] = 'Relay';
              // Reconcile any in-flight events. Do not retry ambiguous writes.
              _sessions.failRequests(id, StateError('direct channel closed'));
              _reconnects.add(id);
              unawaited(_negotiate(session));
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
    Object error, {
    bool probe = false,
  }) async {
    if (probe &&
        error.toString() == 'rpc timeout' &&
        paths[machineId] == 'Relay' &&
        !paths.entries.any(
          (entry) => entry.key != machineId && entry.value == 'Relay',
        ) &&
        _connectedRelayHttpUrl != null) {
      final url = _connectedRelayHttpUrl!;
      _socketEpoch++;
      _connectFuture = null;
      unawaited(_ws.close());
      _relayLost(error, url);
      return;
    }
    if (_isRelayTransportFailure(error) && !_ws.isConnected) {
      final url = _connectedRelayHttpUrl;
      if (url != null) _relayLost(error, url);
    }
    if (_isMachineSessionFailure(error) && _sessions.hasSession(machineId))
      _lost(machineId, error);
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
