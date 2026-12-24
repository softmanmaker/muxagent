import 'package:flutter_test/flutter_test.dart';
import 'package:muxagent/data/repositories/session_manager.dart';
import 'package:muxagent/data/services/local/crypto_service.dart';
import 'package:muxagent/data/services/ws/event_envelope_parser.dart';
import 'package:muxagent/data/services/ws/models/rpc_transport_models.dart';
import 'package:muxagent/data/services/ws/session_crypto.dart';
import 'package:muxagent/data/services/ws/token_service.dart';
import 'package:muxagent/data/services/ws/models/ws_models.dart';
import 'package:muxagent/data/services/ws/relay_ws_client.dart';
import 'package:muxagent/domain/enums.dart';

class _Session extends Fake implements SessionCrypto {}

class _DelayedEcho extends RelayWsClient {
  final SessionManager manager;
  bool progress = false;

  _DelayedEcho(this.manager)
    : super(
        crypto: CryptoService(),
        tokens: TokenService(crypto: CryptoService()),
        sessions: manager,
      );

  @override
  Future<RpcResponseEnvelopeDto> callRpc({
    required String machineId,
    required String method,
    Map<String, dynamic>? params,
  }) async {
    if (progress) {
      final page = manager.registerPendingRpc(machineId, 'page');
      manager.resolvePendingRpc(
        machineId,
        'page',
        RpcResponseEnvelopeDto.fromJson({'result': {}}),
      );
      await page.future;
    }
    throw 'rpc timeout';
  }
}

void main() {
  test(
    'echo timeout checks same-session progress before disconnecting',
    () async {
      final manager = SessionManager();
      final relay = _DelayedEcho(manager);
      manager.activateSession('m', _Session());
      relay.progress = true;
      expect(await relay.probe('m'), isTrue);
      relay.progress = false;
      expect(await relay.probe('m', sync: true), isFalse);
      expect(manager.hasSession('m'), isTrue);
      expect(await relay.probe('m'), isFalse);
      expect(manager.hasSession('m'), isFalse);
    },
  );

  test('fills decrypted event payload machineId from encrypted envelope', () {
    final payload = enrichEventPayloadWithMachineId(
      _messageDeltaPayload(),
      'machine-outer',
    );

    final event = EventEnvelopeParser.parse(
      WsEvent(type: 'event', payload: payload),
    );

    expect(event, isNotNull);
    expect(event!.type, EventType.messageDelta);
    expect(event.machineId, 'machine-outer');
    expect(event.messagePart?.delta, 'hello');
  });

  test('keeps payload machineId when event payload already includes it', () {
    final payload = enrichEventPayloadWithMachineId({
      ..._messageDeltaPayload(),
      'machineId': 'machine-payload',
    }, 'machine-outer');

    expect(payload['machineId'], 'machine-payload');
  });
}

Map<String, dynamic> _messageDeltaPayload() {
  return {
    'type': 'message.delta',
    'sessionId': 'sid-1',
    'seq': 1,
    'messagePart': {
      'app': {
        'partId': 'part-1',
        'messageId': 'msg-1',
        'role': 'agent',
        'delta': 'hello',
        'partType': 'text',
      },
    },
  };
}
