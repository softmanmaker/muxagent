import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:muxagent/data/repositories/event_repository.dart';
import 'package:muxagent/data/repositories/reconnect_recovery_coordinator.dart';
import 'package:muxagent/data/repositories/session_chat_cache_repository.dart';
import 'package:muxagent/data/repositories/session_manager.dart';
import 'package:muxagent/data/repositories/ws_session_repository.dart';
import 'package:muxagent/data/services/local/crypto_service.dart';
import 'package:muxagent/data/services/ws/relay_ws_client.dart';
import 'package:muxagent/data/services/ws/token_service.dart';
import 'package:muxagent/domain/enums.dart';
import 'package:muxagent/domain/paired_machine.dart';
import 'package:muxagent/domain/session.dart';
import 'package:muxagent/ui/main/history_tab.dart';
import 'package:muxagent/ui/main/history_tab_viewmodel.dart';
import 'package:muxagent/ui/main/main_shell_viewmodel.dart';

import '../../support/fake_paired_machine_repository.dart';
import '../../support/localization_test_utils.dart';

class _NoopRelayWsClient extends RelayWsClient {
  _NoopRelayWsClient()
    : super(
        crypto: CryptoService(),
        tokens: TokenService(crypto: CryptoService()),
        sessions: SessionManager(),
      );
}

class _FakeWsSessionRepository extends WsSessionRepository {
  final relayConnectedValue = true.obs;
  final connectionStateValue = ConnState.connected.obs;
  String? deleted;
  @override
  Future<void> deleteSession({
    required String machineId,
    required String sessionId,
    required String runtime,
  }) async {
    deleted = sessionId;
    throw StateError('offline');
  }

  final ValueNotifier<Set<String>> _activeSessionIdsNotifier;
  final Set<String> _activeIds;

  _FakeWsSessionRepository({Set<String>? initialActiveIds})
    : _activeIds = {...?initialActiveIds},
      _activeSessionIdsNotifier = ValueNotifier(
        Set.unmodifiable({...?initialActiveIds}),
      ),
      super(relay: _NoopRelayWsClient(), sessions: SessionManager());

  @override
  RxBool get relayConnected => relayConnectedValue;

  @override
  Rx<ConnState> get connectionState => connectionStateValue;

  @override
  Set<String> get activeSessionIds => Set.unmodifiable(_activeIds);

  @override
  ValueListenable<Set<String>> get activeSessionIdsListenable =>
      _activeSessionIdsNotifier;

  @override
  bool hasSession(String machineId) => _activeIds.contains(machineId);

  void dispose() {
    _activeSessionIdsNotifier.dispose();
  }
}

class _FakeReconnectRecoveryCoordinator extends ReconnectRecoveryCoordinator {
  final attempts = <String, int>{};

  _FakeReconnectRecoveryCoordinator({
    required super.machines,
    required super.wsRepo,
    required super.eventRepo,
  }) : super(chatCacheRepo: SessionChatCacheRepository());

  @override
  Future<ReconnectRecoveryResult> recoverMachine(
    String machineId, {
    TranscriptRecoveryMode transcriptMode =
        TranscriptRecoveryMode.replayIfPossible,
  }) async {
    attempts.update(machineId, (n) => n + 1, ifAbsent: () => 1);
    // The shell also recovers the already connected machine at startup.
    final ready = machineId == 'machine-1';
    return ReconnectRecoveryResult(
      machineId: machineId,
      transcript: ready
          ? TranscriptRecoveryState.complete
          : TranscriptRecoveryState.skipped,
      metadata: ready
          ? MetadataRecoveryState.complete
          : MetadataRecoveryState.skipped,
      sessionReady: ready,
      statusesOk: ready,
      knownSessionsOk: ready,
      approvalsOk: ready,
    );
  }
}

PairedMachine _buildMachine(String id) {
  return PairedMachine(
    machineId: id,
    relayHttpUrl: 'https://relay.test',
    machineSignPubB64: 'sign-$id',
    machineEncPubB64: 'enc-$id',
    hostname: 'host-$id',
  );
}

AgentSession _buildSession({required String id, required String machineId}) {
  final now = DateTime.now();
  return AgentSession(
    id: id,
    machineId: machineId,
    title: 'History session',
    cwd: '~/project',
    createdAt: now,
    updatedAt: now,
  );
}

void main() {
  group('HistoryTab', () {
    late _FakeWsSessionRepository wsRepo;
    late EventRepository eventRepo;
    late FakePairedMachineRepository machineRepo;
    late MainShellViewModel shell;
    late _FakeReconnectRecoveryCoordinator recovery;
    late HistoryTabViewModel history;

    setUp(() {
      registerTestTranslations();
      wsRepo = _FakeWsSessionRepository(initialActiveIds: const {'machine-1'});
      eventRepo = EventRepository(wsRepo: wsRepo);
      eventRepo.sessions['session-2'] = _buildSession(
        id: 'session-2',
        machineId: 'machine-2',
      );
      machineRepo = FakePairedMachineRepository([_buildMachine('machine-1')]);
      recovery = _FakeReconnectRecoveryCoordinator(
        machines: machineRepo,
        wsRepo: wsRepo,
        eventRepo: eventRepo,
      );
      shell = MainShellViewModel(
        machineRepo: machineRepo,
        recovery: recovery,
        wsRepo: wsRepo,
        eventRepo: eventRepo,
      );
      history = HistoryTabViewModel(
        eventRepo: eventRepo,
        machineRepo: machineRepo,
      );

      Get.put<MainShellViewModel>(shell);
      Get.put<HistoryTabViewModel>(history);
    });

    tearDown(() {
      Get.delete<HistoryTabViewModel>(force: true);
      Get.delete<MainShellViewModel>(force: true);
      eventRepo.dispose();
      machineRepo.dispose();
      wsRepo.dispose();
    });

    testWidgets('updates chips and session labels when a new machine appears', (
      tester,
    ) async {
      await tester.pumpWidget(
        localizedTestApp(child: const Scaffold(body: HistoryTab())),
      );
      await tester.pump();

      expect(find.text('host-machine-2'), findsNothing);
      expect(find.textContaining('~/project · machine-2'), findsOneWidget);

      await machineRepo.saveMachine(_buildMachine('machine-2'));
      await tester.pump();

      expect(find.text('host-machine-2'), findsOneWidget);
      expect(find.textContaining('~/project · host-machine-2'), findsOneWidget);
      expect(recovery.attempts, {'machine-1': 1, 'machine-2': 1});
      await tester.pump(const Duration(seconds: 1));
      expect(recovery.attempts, {'machine-1': 1, 'machine-2': 2});
      // Flutter checks pending timers before the group tearDown runs.
      await tester.pumpWidget(const SizedBox.shrink());
      await Get.delete<HistoryTabViewModel>(force: true);
      await Get.delete<MainShellViewModel>(force: true);
      expect(shell.isClosed, isTrue);
    });

    testWidgets(
      'swipe reveals delete only for idle sessions and failed delete keeps the row',
      (tester) async {
        await tester.pumpWidget(
          localizedTestApp(child: const Scaffold(body: HistoryTab())),
        );
        await tester.pump();
        final title = find.text('History session');
        await tester.drag(title, const Offset(-150, 0));
        await tester.pumpAndSettle();
        expect(wsRepo.deleted, isNull);
        await tester.tap(find.byType(FilledButton).hitTestable());
        await tester.pumpAndSettle();
        expect(wsRepo.deleted, 'session-2');
        expect(title, findsOneWidget);
        eventRepo.sessions['session-2']!.status = SessionStatus.running;
        history.setMachineFilter(null);
        await tester.pumpAndSettle();
        await tester.drag(title, const Offset(-150, 0));
        await tester.pumpAndSettle();
        expect(find.byType(FilledButton).hitTestable(), findsNothing);
      },
    );
    testWidgets('background cancels pending retries', (tester) async {
      await machineRepo.saveMachine(_buildMachine('machine-2'));
      await tester.pump();
      expect(recovery.attempts['machine-2'], 1);
      shell.didChangeAppLifecycleState(AppLifecycleState.paused);
      await tester.pump(const Duration(seconds: 2));
      expect(recovery.attempts['machine-2'], 1);
    });

    testWidgets('unpair cancels pending retries immediately', (tester) async {
      await machineRepo.saveMachine(_buildMachine('machine-2'));
      await tester.pump();
      expect(recovery.attempts['machine-2'], 1);
      await machineRepo.removeMachine('machine-2');
      await tester.pump(const Duration(seconds: 2));
      expect(recovery.attempts['machine-2'], 1);
      await Get.delete<MainShellViewModel>(force: true);
    });
  });
}
