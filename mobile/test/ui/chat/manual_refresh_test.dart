import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:muxagent/data/repositories/event_repository.dart';
import 'package:muxagent/data/repositories/reconnect_recovery_coordinator.dart';
import 'package:muxagent/data/repositories/session_chat_cache_dto.dart';
import 'package:muxagent/data/repositories/session_chat_cache_repository.dart';
import 'package:muxagent/data/repositories/ws_session_repository.dart';
import 'package:muxagent/data/services/ws/models/acp_session_models.dart';
import 'package:muxagent/domain/approval.dart';
import 'package:muxagent/domain/enums.dart';
import 'package:muxagent/domain/event.dart';
import 'package:muxagent/domain/session.dart';
import 'package:muxagent/domain/session_config_snapshot.dart';
import 'package:muxagent/ui/chat/chat_state.dart';
import 'package:muxagent/ui/chat/chat_viewmodel.dart';
import 'package:muxagent/usecases/transcribe_audio.dart';

class _Cache extends SessionChatCacheRepository {
  SessionChatCacheEntry? saved;
  Completer<void>? blockWrite;

  @override
  Future<void> upsert(SessionChatCacheEntry entry) async {
    if (blockWrite != null) await blockWrite!.future;
    saved = entry;
  }

  @override
  Future<SessionChatCacheEntry?> reloadSession(String sessionId) async => saved;
}

class _Recovery extends Fake implements ReconnectRecoveryCoordinator {
  int requests = 0;
  TranscriptRecoveryState outcome = TranscriptRecoveryState.complete;

  @override
  Future<ReconnectRecoveryResult> recoverMachine(
    String machineId, {
    TranscriptRecoveryMode transcriptMode =
        TranscriptRecoveryMode.replayIfPossible,
  }) async {
    requests++;
    expect(transcriptMode, TranscriptRecoveryMode.replayIfPossible);
    return ReconnectRecoveryResult(
      machineId: machineId,
      transcript: outcome,
      metadata: MetadataRecoveryState.complete,
      sessionReady: true,
      statusesOk: true,
      knownSessionsOk: true,
      approvalsOk: true,
    );
  }
}

class _Events extends Fake implements EventRepository {
  final incoming = StreamController<AgentEvent>.broadcast(sync: true);
  int epoch = 7;

  @override
  Stream<AgentEvent> get events => incoming.stream;
  @override
  int streamEpochFor(String machineId) => epoch;

  void delta(int seq, String text) {
    incoming.add(
      AgentEvent(
        machineId: 'm',
        sessionId: 's',
        type: EventType.messageDelta,
        at: DateTime.now(),
        seq: seq,
        messagePart: MessagePartEvent(
          messageId: 'agent',
          partId: 'agent',
          role: MessageRole.agent,
          delta: text,
        ),
      ),
    );
  }

  @override
  AgentSession? sessionById(String sessionId) => null;
  @override
  List<ApprovalRequest> approvalsForSession(String sessionId) => [];
  @override
  int sessionConfigRevisionFor(String sessionId) => 0;
  @override
  int transcriptWatermarkFor(String sessionId) => 55;
  @override
  SessionConfigSnapshot sessionConfigSnapshotFor(String sessionId) =>
      const SessionConfigSnapshot();
  @override
  Future<void> applySessionLoadSnapshot({
    required String machineId,
    required String sessionId,
    required String runtime,
    required String cwd,
    required int baselineConfigRevision,
    required SessionConfigSnapshot configSnapshot,
    String title = '',
    String? status,
    DateTime? updatedAt,
  }) async {}
  @override
  Future<void> refreshSessionConfig({
    required String machineId,
    required String sessionId,
    String? runtime,
  }) async {}
}

class _Transcribe extends Fake implements TranscribeAudioUseCase {}

class _Sessions extends Fake implements WsSessionRepository {
  int loads = 0;
  @override
  Future<List<AcpSessionConfigOptionDto>> modelOptions({
    required String machineId,
    required String sessionId,
    required bool force,
  }) async {
    return [
      for (final item in {
        'mode': 'auto',
        'model': 'future',
        'reasoning_effort': 'high',
        'fast': 'on',
      }.entries)
        AcpSessionConfigOptionDto.fromJson({
          'id': item.key,
          'category': item.key,
          'type': 'select',
          'name': item.key,
          'currentValue': item.value,
          'options': [
            {'name': item.value, 'value': item.value},
          ],
        }),
    ];
  }

  final state = ConnState.connected.obs;
  final reply = Completer<AppSessionLoadResponseDto>();

  @override
  Rx<ConnState> stateFor(String machineId) => state;
  @override
  bool takenOver(String machineId) => false;
  @override
  bool hasSession(String machineId) => true;

  @override
  Future<ReplayHeadSnapshot> fetchReplayHead({
    required String machineId,
  }) async => const ReplayHeadSnapshot(streamEpoch: 7, replayedThroughSeq: 55);

  @override
  Future<AppSessionLoadResponseDto> loadSession({
    required String machineId,
    required String sessionId,
    required String cwd,
    required String runtime,
    String? permissionMode,
    String? model,
    bool Function()? cancelled,
  }) {
    loads++;
    expect(sessionId, 's');
    return reply.future;
  }

  void respond({bool complete = true, String eventSession = 's'}) {
    reply.complete(
      AppSessionLoadResponseDto.fromJson({
        'app': {
          'ok': true,
          'sessionId': 's',
          'runtime': 'codex',
          'cwd': '/project',
          'replay': {
            'complete': complete,
            'events': [
              for (final role in ['user', 'agent'])
                {
                  'type': 'message.delta',
                  'sessionId': eventSession,
                  'at': '2026-04-27T00:00:00Z',
                  'seq': 0,
                  'messagePart': {
                    'app': {
                      'messageId': role,
                      'partId': role,
                      'role': role,
                      'partType': 'text',
                      'delta': 'restored $role',
                    },
                  },
                },
            ],
          },
        },
        'acp': {},
      }),
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Sessions sessions;
  late _Cache cache;
  late _Recovery recovery;
  late ChatViewModel vm;
  late _Events events;
  setUp(() async {
    events = _Events();
    addTearDown(events.incoming.close);
    sessions = _Sessions();
    cache = _Cache();
    recovery = _Recovery();
    final chat = ChatState(sessionId: 's')
      ..applyToolEvent(
        ToolEvent(
          partId: 'p',
          messageId: 'tool-only',
          callId: 't',
          name: 'tool',
          status: ToolStatus.completed,
        ),
      );
    vm =
        ChatViewModel(
            eventRepo: events,
            recovery: recovery,
            chatCacheRepo: cache,
            wsRepo: sessions,
            transcribe: _Transcribe(),
          )
          ..sessionId = 's'
          ..machineId = 'm'
          ..chatState = chat;
    vm.runtimeId.value = 'codex';
    vm.effectiveCwd.value = '/project';
    vm.uiMode.value = ChatUiMode.normal;
    vm.isLoading.value = false;
    await cache.persistSnapshot(
      sessionId: 's',
      machineId: 'm',
      title: '',
      chatState: chat,
      configSnapshot: const SessionConfigSnapshot(),
      cacheState: SessionChatCacheState.ready,
      lastAppliedSeq: 55,
    );
  });

  test(
    'ordinary refresh requests incremental recovery while connected',
    () async {
      await vm.refreshHistory();
      expect(recovery.requests, 1);
      expect(sessions.loads, 0);
    },
  );

  test(
    'full refresh replaces a current tool-only cache without new events',
    () async {
      final loading = vm.refreshHistory(force: true);
      await vm.refreshHistory(force: true);
      expect(vm.refreshingHistory.value, isTrue);
      expect(vm.chatState.messageOrder, ['tool-only']);
      sessions.respond();
      await loading;
      expect(vm.refreshingHistory.value, isFalse);
      expect(sessions.loads, 1);
      expect(recovery.requests, 0);
      expect(vm.messages.map((m) => m.id), ['user', 'agent']);
      final saved = hydrateSessionChatCacheEntry(cache.saved!)!;
      expect(saved.chatState.messageOrder, ['user', 'agent']);
      expect(saved.entry.lastAppliedSeq, 55);
      expect(saved.entry.cacheState, SessionChatCacheState.ready);
    },
  );

  test(
    'a missing cursor still invokes the usual full replay fallback',
    () async {
      recovery.outcome = TranscriptRecoveryState.fallbackNeeded;
      sessions.respond();
      await vm.refreshHistory();
      expect(sessions.loads, 1);
      expect(vm.messages.map((m) => m.id), ['user', 'agent']);
    },
  );

  test('refresh applies permission, model, effort and Fast together', () async {
    await vm.refreshModelOptions();
    expect(vm.currentMode.value?.id, 'auto');
    expect(vm.currentModel.value, 'future');
    expect(vm.codexOptions['reasoning_effort']?.currentValue, 'high');
    expect(vm.codexOptions['fast']?.currentValue, 'on');
  });

  test('scoped history covers only earlier deltas in the same epoch', () async {
    vm.subscribeEvents();
    final loading = vm.refreshHistory(force: true);
    await Future<void>.delayed(Duration.zero);
    events.delta(54, 'restored agent');
    events.delta(56, '!');
    sessions.respond();
    await loading;
    String text() => vm.chatState.messages['agent']!.parts.single.text!;
    expect(text(), 'restored agent!');
    events.delta(55, 'restored agent');
    expect(text(), 'restored agent!');
    events.delta(57, '!');
    expect(text(), 'restored agent!!');
    events.epoch++;
    events.delta(1, '?');
    expect(text(), 'restored agent!!?');
  });

  test('navigation does not wait for the cache write', () async {
    final pending = cache.blockWrite = Completer<void>();
    final saved = cache.saved;
    try {
      expect(
        await vm.prepareForClose().timeout(const Duration(seconds: 1)),
        isTrue,
      );
      expect(cache.saved, same(saved));
    } finally {
      pending.complete();
    }
    await Future<void>.delayed(Duration.zero);
    expect(cache.saved, isNot(same(saved)));
  });

  test('leaving during replay keeps the last complete cache', () async {
    final saved = cache.saved;
    final loading = vm.refreshHistory(force: true);
    await Future<void>.delayed(Duration.zero);
    expect(sessions.loads, 1);
    expect(await vm.prepareForClose(), isTrue);
    sessions.respond();
    await loading;
    expect(cache.saved, same(saved));
    expect(vm.chatState.messageOrder, ['tool-only']);
  });

  for (final invalid in ['incomplete', 'wrong session', 'offline']) {
    test('preserve visible history and saved snapshot on $invalid', () async {
      final saved = cache.saved;
      final loading = vm.refreshHistory(force: true);
      if (invalid == 'offline') {
        await Future<void>.delayed(Duration.zero);
        sessions.reply.completeError(StateError('offline'));
      } else {
        sessions.respond(
          complete: invalid != 'incomplete',
          eventSession: invalid == 'wrong session' ? 'other' : 's',
        );
      }
      await loading;
      expect(vm.chatState.messageOrder, ['tool-only']);
      expect(cache.saved, same(saved));
      expect(vm.canForceRefreshHistory, isTrue);
    });
  }
}
