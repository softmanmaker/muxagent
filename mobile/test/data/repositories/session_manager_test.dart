import 'dart:async';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:muxagent/data/repositories/session_manager.dart';
import 'package:muxagent/data/services/ws/session_crypto.dart';

void main() {
  group('SessionManager', () {
    test(
      'activation unblocks replay without waiting for direct transport',
      () async {
        final manager = SessionManager();
        final ready = Completer<void>();
        manager.beginSession(
          machineId: 'pc',
          clientEphemeralPubB64: 'key',
          clientEphemeralKeyPair: await X25519().newKeyPair(),
          completer: ready,
        );
        manager.activateSession(
          'pc',
          SessionCrypto(machineId: 'pc', key: SecretKey(List.filled(32, 1))),
        );
        expect(ready.isCompleted, isTrue);
        expect(manager.getState('pc')?.sessionCompleter, isNull);
        expect(manager.hasSession('pc'), isTrue);
        manager.endAll(null);
      },
    );

    test(
      'a new handshake immediately retires pending calls on just that machine',
      () async {
        final manager = SessionManager(rpcTimeout: const Duration(seconds: 90));
        for (final id in ['old', 'other']) {
          manager.activateSession(
            id,
            SessionCrypto(machineId: id, key: SecretKey(List.filled(32, 1))),
          );
        }
        final pending = manager.registerPendingRpc('old', 'req');
        final rejected = expectLater(pending.future, throwsStateError);
        final pair = await X25519().newKeyPair();
        final ready = Completer<void>();
        manager.beginSession(
          machineId: 'old',
          clientEphemeralPubB64: 'next',
          clientEphemeralKeyPair: pair,
          completer: ready,
        );
        await rejected;
        expect(manager.activeSessionIds, {'other'});
        expect(manager.getClientEphemeralPub('old'), 'next');
        final oldHandshake = expectLater(ready.future, throwsStateError);
        manager.beginSession(
          machineId: 'old',
          clientEphemeralPubB64: 'newest',
          clientEphemeralKeyPair: pair,
          completer: Completer<void>(),
        );
        await oldHandshake;
        manager.completeSession('old');
        manager.endAll(null);
      },
    );
    test(
      'invalidateSession fails in-flight rpc and clears active session',
      () async {
        final manager = SessionManager();
        manager.activateSession(
          'machine-1',
          SessionCrypto(
            machineId: 'machine-1',
            key: SecretKey(List<int>.filled(32, 7)),
          ),
        );

        final completer = manager.registerPendingRpc('machine-1', 'msg-1');
        manager.invalidateSession('machine-1', StateError('machine offline'));

        await expectLater(completer.future, throwsA(isA<StateError>()));
        expect(manager.hasSession('machine-1'), isFalse);
        expect(manager.activeSessionIds, isEmpty);
      },
    );

    test(
      'endSession fails in-flight rpc instead of leaving it hanging',
      () async {
        final manager = SessionManager();
        manager.activateSession(
          'machine-1',
          SessionCrypto(
            machineId: 'machine-1',
            key: SecretKey(List<int>.filled(32, 9)),
          ),
        );

        final completer = manager.registerPendingRpc('machine-1', 'msg-1');
        manager.endSession('machine-1');

        await expectLater(completer.future, throwsA(isA<StateError>()));
        expect(manager.hasSession('machine-1'), isFalse);
        expect(manager.activeSessionIds, isEmpty);
      },
    );
  });
}
