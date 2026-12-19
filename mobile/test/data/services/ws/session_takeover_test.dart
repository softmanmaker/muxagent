import 'dart:async';
import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:muxagent/data/repositories/session_manager.dart';
import 'package:muxagent/data/services/local/crypto_service.dart';
import 'package:muxagent/data/services/ws/relay_ws_client.dart';
import 'package:muxagent/data/services/ws/session_crypto.dart';
import 'package:muxagent/data/services/ws/token_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  RelayWsClient client(SessionManager sessions) {
    final crypto = CryptoService();
    return RelayWsClient(
      crypto: crypto,
      tokens: TokenService(crypto: crypto),
      sessions: sessions,
    );
  }

  Future<void> handshake(
    SessionManager sessions,
    String key,
    Completer<void> done,
  ) async {
    sessions.beginSession(
      machineId: 'pc',
      clientEphemeralPubB64: key,
      clientEphemeralKeyPair: await X25519().newKeyPair(),
      completer: done,
    );
  }

  test(
    'takeover cancels only the old owner, survives restart and requires explicit reconnect',
    () async {
      SharedPreferences.setMockInitialValues({});
      final sessions = SessionManager();
      final relay = client(sessions);
      await relay.restoreOwnership();
      final notices = <String>[];
      final retries = <String>[];
      relay.takeovers.listen(notices.add);
      relay.reconnects.listen(retries.add);
      await handshake(sessions, 'current', Completer<void>());
      for (final id in ['pc', 'other']) {
        sessions.activateSession(
          id,
          SessionCrypto(machineId: id, key: SecretKey(List.filled(32, 3))),
        );
        sessions.completeSession(id);
        relay.paths[id] = 'Relay';
      }
      final pending = sessions.registerPendingRpc('pc', 'request');
      final failed = expectLater(pending.future, throwsStateError);
      void end(String key) => relay.receiveRelayFrame(
        jsonEncode({
          'type': 'session-end',
          'machine_id': 'pc',
          'reason': 'superseded',
          'client_ephemeral_pub': key,
        }),
      );
      end('older');
      expect(sessions.hasSession('pc'), isTrue);
      end('current');
      end('current');
      await failed;
      expect(notices, ['pc']);
      expect(retries, isEmpty);
      expect(sessions.activeSessionIds, {'other'});
      expect(relay.paths.containsKey('pc'), isFalse);
      expect(relay.yielded('pc'), isTrue);
      await relay.close();
      final restored = client(SessionManager());
      await restored.restoreOwnership();
      expect(restored.takenOver('pc'), isTrue);
      restored.networkChanged();
      expect(restored.yielded('pc'), isTrue);
      restored.replace('pc', explicit: true);
      expect(restored.yielded('pc'), isFalse);
      await restored.close();
    },
  );

  test(
    'a phone missing the original notice stops on a matching busy reply',
    () async {
      final sessions = SessionManager();
      final relay = client(sessions);
      final ready = Completer<void>();
      await handshake(sessions, 'attempt', ready);
      final failed = expectLater(ready.future, throwsStateError);
      relay.receiveRelayFrame(
        jsonEncode({
          'type': 'error',
          'error': 'machine already has an active session',
          'busy': true,
          'machine_id': 'pc',
          'client_ephemeral_pub': 'attempt',
        }),
      );
      await failed;
      expect(relay.yielded('pc'), isTrue);
      await relay.close();
    },
  );
}
