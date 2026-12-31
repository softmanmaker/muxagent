import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:muxagent/data/repositories/prompt_delivery_preference.dart';
import 'package:muxagent/data/repositories/event_repository.dart';
import 'package:muxagent/data/repositories/reconnect_recovery_coordinator.dart';
import 'package:muxagent/data/repositories/session_chat_cache_repository.dart';
import 'package:muxagent/data/repositories/session_manager.dart';
import 'package:muxagent/data/repositories/ws_session_repository.dart';
import 'package:muxagent/data/models/auth_request.dart';
import 'package:muxagent/data/services/local/crypto_service.dart';
import 'package:muxagent/data/services/ws/relay_ws_client.dart';
import 'package:muxagent/data/services/ws/token_service.dart';
import 'package:muxagent/domain/paired_machine.dart';
import 'package:muxagent/domain/session.dart';
import 'package:muxagent/domain/enums.dart';
import 'package:muxagent/ui/common/swipe_delete_row.dart';
import 'package:muxagent/ui/main/main_shell_viewmodel.dart';
import 'package:muxagent/ui/main/settings_tab.dart';
import 'package:muxagent/ui/main/settings_tab_viewmodel.dart';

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
  final ValueNotifier<Set<String>> _activeSessionIdsNotifier;
  Set<String> _activeIds;

  _FakeWsSessionRepository({Set<String>? initialActiveIds})
    : _activeIds = {...?initialActiveIds},
      _activeSessionIdsNotifier = ValueNotifier(
        Set.unmodifiable({...?initialActiveIds}),
      ),
      super(relay: _NoopRelayWsClient(), sessions: SessionManager());

  @override
  RxBool get relayConnected => relayConnectedValue;

  @override
  Set<String> get activeSessionIds => Set.unmodifiable(_activeIds);

  @override
  ValueListenable<Set<String>> get activeSessionIdsListenable =>
      _activeSessionIdsNotifier;

  @override
  bool hasSession(String machineId) => _activeIds.contains(machineId);

  void setActiveSessionIds(Set<String> ids) {
    _activeIds = {...ids};
    _activeSessionIdsNotifier.value = Set.unmodifiable(_activeIds);
  }

  void dispose() {
    _activeSessionIdsNotifier.dispose();
  }
}

class _FakeCryptoService extends CryptoService {
  @override
  Future<bool> hasMasterKey() async => true;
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

void main() {
  group('SettingsTab', () {
    late _FakeWsSessionRepository wsRepo;
    late EventRepository eventRepo;
    late FakePairedMachineRepository machineRepo;
    late MainShellViewModel shell;
    late SettingsTabViewModel settings;
    late int calls;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      Get.put(PromptDeliveryPreference(await SharedPreferences.getInstance()));
      calls = 0;
      registerTestTranslations();
      final machine = _buildMachine('machine-1');
      machineRepo = FakePairedMachineRepository([machine]);
      wsRepo = _FakeWsSessionRepository();
      eventRepo = EventRepository(wsRepo: wsRepo);
      shell = MainShellViewModel(
        machineRepo: machineRepo,
        recovery: ReconnectRecoveryCoordinator(
          machines: machineRepo,
          wsRepo: wsRepo,
          eventRepo: eventRepo,
          chatCacheRepo: SessionChatCacheRepository(),
        ),
        wsRepo: wsRepo,
        eventRepo: eventRepo,
      );
      settings = SettingsTabViewModel(
        crypto: _FakeCryptoService(),
        machineRepo: machineRepo,
        wsRepo: wsRepo,
        connectMachine: (_) async {
          calls++;
          return ReconnectRecoveryResult(
            machineId: 'machine-1',
            transcript: TranscriptRecoveryState.complete,
            metadata: MetadataRecoveryState.complete,
            sessionReady: true,
            statusesOk: true,
            knownSessionsOk: true,
            approvalsOk: true,
          );
        },
        pairingLinkParser: const AuthRequestPairingLinkParser(),
      );
      Get.put<MainShellViewModel>(shell);
      Get.put<SettingsTabViewModel>(settings);
    });

    tearDown(() {
      Get.delete<PromptDeliveryPreference>(force: true);
      Get.delete<SettingsTabViewModel>(force: true);
      Get.delete<MainShellViewModel>(force: true);
      eventRepo.dispose();
      machineRepo.dispose();
      wsRepo.dispose();
    });

    for (final busy in [true, false]) {
      testWidgets(
        'swipe checks activity only on the selected machine (busy=$busy)',
        (tester) async {
          final now = DateTime.now();
          eventRepo.sessions['test'] = AgentSession(
            id: 'test',
            machineId: busy ? 'machine-1' : 'other',
            status: SessionStatus.running,
            createdAt: now,
            updatedAt: now,
          );
          await tester.pumpWidget(
            localizedTestApp(child: const Scaffold(body: SettingsTab())),
          );
          await tester.pump();
          expect(
            find.byType(SwipeDeleteRow),
            busy ? findsNothing : findsOneWidget,
          );
          if (!busy) {
            await tester.drag(
              find.text('host-machine-1'),
              const Offset(-150, 0),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 400));
            await tester.tap(find.text('Delete'));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 400));
            expect(find.byType(AlertDialog), findsOneWidget);
            await tester.tap(find.text('Cancel'));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 400));
            expect(machineRepo.machines, hasLength(1));
          }
        },
      );
    }
    testWidgets('rebuilds machine status pills when active sessions change', (
      tester,
    ) async {
      await tester.pumpWidget(
        localizedTestApp(child: const Scaffold(body: SettingsTab())),
      );
      await tester.pump();

      expect(find.text('online'), findsNothing);
      expect(find.text('offline'), findsOneWidget);

      wsRepo.setActiveSessionIds({'machine-1'});
      await tester.pump();

      expect(find.text('online'), findsOneWidget);
      expect(find.text('offline'), findsNothing);
      expect(find.text('Tap to reconnect'), findsNothing);
    });

    testWidgets(
      'online device ignores taps but long press explicitly reconnects',
      (tester) async {
        wsRepo.setActiveSessionIds({'machine-1'});
        await tester.pumpWidget(
          localizedTestApp(child: const Scaffold(body: SettingsTab())),
        );
        final device = find.text('host-machine-1');
        await tester.tap(device);
        await tester.pump();
        expect(calls, 0);
        await tester.longPress(device);
        await tester.pump();
        expect(calls, 1);
        await tester.pump(const Duration(seconds: 3));
        await tester.pumpAndSettle();
      },
    );

    testWidgets('delivery preference is shared and survives reopening', (
      tester,
    ) async {
      await tester.pumpWidget(
        localizedTestApp(child: const Scaffold(body: SettingsTab())),
      );
      final pref = Get.find<PromptDeliveryPreference>();
      expect(pref.steer.value, isFalse);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('chat.interruptOnSend', true);
      expect(PromptDeliveryPreference(prefs).steer.value, isTrue);
      await tester.tap(find.text('Steer'));
      await tester.pump();
      expect(pref.steer.value, isTrue);
      expect(PromptDeliveryPreference(prefs).steer.value, isTrue);
      await tester.tap(find.text('Queue'));
      await tester.pump();
      expect(PromptDeliveryPreference(prefs).steer.value, isFalse);
    });

    testWidgets('renders language row in configuration section', (
      tester,
    ) async {
      await tester.pumpWidget(
        localizedTestApp(child: const Scaffold(body: SettingsTab())),
      );
      await tester.pump();

      expect(find.text('CONFIGURATION'), findsOneWidget);
      expect(find.text('Speech to Text'), findsOneWidget);
      expect(find.text('Language'), findsOneWidget);
    });
  });
}
