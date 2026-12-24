import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:muxagent/data/local/session_database.dart';
import 'package:muxagent/data/repositories/event_repository.dart';
import 'package:muxagent/data/repositories/session_chat_cache_repository.dart';
import 'package:muxagent/data/repositories/session_manager.dart';
import 'package:muxagent/data/repositories/ws_session_repository.dart';
import 'package:muxagent/data/services/local/crypto_service.dart';
import 'package:muxagent/data/services/ws/relay_ws_client.dart';
import 'package:muxagent/data/services/ws/rpc_result_mapper.dart';
import 'package:muxagent/data/services/ws/token_service.dart';
import 'package:muxagent/data/services/ws/models/ws_models.dart';
import 'package:muxagent/data/services/ws/ws_types.dart';
import 'package:muxagent/domain/approval.dart';
import 'package:muxagent/domain/enums.dart';
import 'package:muxagent/domain/mode_option.dart';
import 'package:muxagent/domain/session.dart';
import 'package:muxagent/domain/session_config_snapshot.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _NoopRelayWsClient extends RelayWsClient {
  _NoopRelayWsClient()
    : super(
        crypto: CryptoService(),
        tokens: TokenService(crypto: CryptoService()),
        sessions: SessionManager(),
      );
}

class _FakeWsSessionRepository extends WsSessionRepository {
  final _events = StreamController<WsEvent>.broadcast();
  List<ApprovalRequest> nextApprovals = const [];
  List<ResolvedSessionSnapshot> nextResolvedSessions = const [];
  List<ResolvedSessionSnapshot> catalog = const [];
  final removedIds = <String>{};
  @override
  Future<void> deleteSession({
    required String machineId,
    required String sessionId,
    required String runtime,
  }) async {
    removedIds.add(sessionId);
  }

  Object? catalogError;
  @override
  Future<List<ResolvedSessionSnapshot>> listSessions({
    required String machineId,
    Set<String>? removed,
  }) async {
    if (catalogError != null) throw catalogError!;
    removed?.addAll(removedIds);
    return catalog;
  }

  bool activeSessionAvailable = true;
  ReplayHeadSnapshot nextReplayHead = const ReplayHeadSnapshot(
    streamEpoch: 77,
    replayedThroughSeq: 0,
  );
  List<ReplayPage> nextReplayPages = const [];
  ReplaySummary nextReplaySummary = const ReplaySummary(
    status: ReplayResyncStatus.reset,
    streamEpoch: 77,
    replayedThroughSeq: 0,
  );
  Object? resolveError;
  int replayHeadCalls = 0;
  int? lastResyncStreamEpoch;
  int? lastResyncSeq;
  Completer<void>? beforeReplaySummary;
  Object? replayError;
  Completer<void>? resolveBlocker;

  _FakeWsSessionRepository()
    : super(relay: _NoopRelayWsClient(), sessions: SessionManager());

  @override
  Stream<WsEvent> get events => _events.stream;

  @override
  bool hasSession(String machineId) => activeSessionAvailable;

  void emitEvent(WsEvent event) => _events.add(event);

  Future<void> disposeEvents() => _events.close();

  @override
  Future<ReplayHeadSnapshot> fetchReplayHead({
    required String machineId,
  }) async {
    replayHeadCalls++;
    return nextReplayHead;
  }

  @override
  Future<ReplaySummary> consumeResyncPages({
    required String machineId,
    required int lastSeq,
    int? streamEpoch,
    required ResyncPageConsumer onPage,
  }) async {
    lastResyncSeq = lastSeq;
    lastResyncStreamEpoch = streamEpoch;
    for (final page in nextReplayPages) {
      await onPage(page);
    }
    final blocker = beforeReplaySummary;
    if (blocker != null) {
      await blocker.future;
    }
    final error = replayError;
    if (error != null) {
      throw error;
    }
    return nextReplaySummary;
  }

  @override
  Future<List<ApprovalRequest>> listPendingApprovals({
    required String machineId,
  }) async {
    return nextApprovals;
  }

  @override
  Future<List<ResolvedSessionSnapshot>> resolveSessions({
    required String machineId,
    required Iterable<String> sessionIds,
    String? runtime,
  }) async {
    final blocker = resolveBlocker;
    if (blocker != null) {
      await blocker.future;
    }
    final error = resolveError;
    if (error != null) {
      throw error;
    }
    return nextResolvedSessions;
  }
}

class _FakeSessionChatCacheRepository extends SessionChatCacheRepository {
  final staleMarked = <String>[];

  @override
  Future<bool> markSessionCacheStale(String sessionId) async {
    staleMarked.add(sessionId);
    return true;
  }
}

WsEvent _messageDeltaWsEvent({
  required String machineId,
  required String sessionId,
  required int seq,
  required String partId,
  required String messageId,
  required String text,
}) {
  return WsEvent(
    type: WsMessageType.event.value,
    payload: {
      'type': 'message.delta',
      'machineId': machineId,
      'sessionId': sessionId,
      'seq': seq,
      'messagePart': {
        'app': {
          'partId': partId,
          'messageId': messageId,
          'role': 'agent',
          'delta': text,
          'partType': 'text',
          'fullText': text,
        },
      },
    },
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('EventRepository reconnect helpers', () {
    late Directory tempDir;
    late String dbPath;
    late _FakeWsSessionRepository wsRepo;
    late _FakeSessionChatCacheRepository chatCacheRepo;
    late EventRepository repo;
    late String sessionId;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      tempDir = await Directory.systemTemp.createTemp(
        'muxagent-event-repo-recovery-test-',
      );
      dbPath = p.join(tempDir.path, SessionDatabase.databaseFileName);
      await SessionDatabase.resetForTest(databasePathOverride: dbPath);
      wsRepo = _FakeWsSessionRepository();
      chatCacheRepo = _FakeSessionChatCacheRepository();
      repo = EventRepository(
        wsRepo: wsRepo,
        chatCacheRepo: chatCacheRepo,
        replayCursorPersistDebounce: Duration.zero,
      );
      sessionId = 'recover-session-${DateTime.now().microsecondsSinceEpoch}';
      final now = DateTime.now();
      await repo.registerSession(
        AgentSession(
          id: sessionId,
          machineId: 'machine-1',
          runtime: 'codex',
          cwd: '/tmp',
          status: SessionStatus.waitingApproval,
          createdAt: now,
          updatedAt: now,
        ),
      );
    });

    tearDown(() async {
      repo.dispose();
      await wsRepo.disposeEvents();
      await SessionDatabase.deleteSession(sessionId);
      await SessionDatabase.resetForTest();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test(
      'resync without a cursor bootstraps replay head without requesting replay',
      () async {
        final result = await repo.resync('machine-1');

        expect(result.outcome, ResyncOutcome.noCursor);
        expect(result.lastSeqUsed, 0);
        expect(result.streamEpoch, 77);
        expect(wsRepo.replayHeadCalls, 1);
        expect(wsRepo.lastResyncSeq, isNull);
        expect(wsRepo.lastResyncStreamEpoch, isNull);
        expect(repo.lastSeqFor('machine-1'), 0);
      },
    );

    test(
      'a large replay yields to timers and commits each event once',
      () async {
        const count = 10000;
        const id = 'machine-1';
        await repo.resync(id);
        WsEvent delta(int i) => _messageDeltaWsEvent(
          machineId: id,
          sessionId: sessionId,
          seq: i,
          partId: 'p$i',
          messageId: 'm$i',
          text: '$i',
        );
        wsRepo.nextReplayPages = [
          ReplayPage(
            streamEpoch: 77,
            events: List.generate(count, (i) => delta(i + 1)),
          ),
        ];
        wsRepo.nextReplaySummary = const ReplaySummary(
          status: ReplayResyncStatus.ok,
          streamEpoch: 77,
          replayedThroughSeq: count,
        );
        final seen = <int>[];
        final sub = repo.events.listen((event) => seen.add(event.seq));
        int? intermediate;
        Timer.run(() {
          intermediate = repo.lastSeqFor(id);
          wsRepo.emitEvent(delta(count));
          wsRepo.emitEvent(delta(count + 1));
        });
        final result = await repo.resync(id);
        await Future<void>.delayed(Duration.zero);
        expect(result.outcome, ResyncOutcome.complete);
        expect(intermediate, inInclusiveRange(1, count - 1));
        expect(seen, List.generate(count + 1, (i) => i + 1));
        expect(repo.lastSeqFor(id), count + 1);
        await sub.cancel();
      },
    );

    test(
      'a live event after a gap cannot skip missing events during recovery',
      () async {
        WsEvent delta(int i) => _messageDeltaWsEvent(
          machineId: 'machine-1',
          sessionId: sessionId,
          seq: i,
          partId: 'p$i',
          messageId: 'm$i',
          text: '$i',
        );
        final seen = <int>[];
        final events = repo.events.listen((e) => seen.add(e.seq));
        await repo.resync('machine-1');
        wsRepo.emitEvent(delta(1));
        final gap = repo.gaps.first;
        wsRepo.emitEvent(delta(4));
        expect(await gap, 'machine-1');
        expect(repo.lastSeqFor('machine-1'), 1);
        wsRepo.nextReplayPages = [
          ReplayPage(streamEpoch: 77, events: [delta(2), delta(3)]),
        ];
        wsRepo.nextReplaySummary = const ReplaySummary(
          status: ReplayResyncStatus.ok,
          streamEpoch: 77,
          replayedThroughSeq: 3,
        );
        await repo.resync('machine-1');
        await Future<void>.delayed(Duration.zero);
        expect(repo.lastSeqFor('machine-1'), 4);
        expect(seen, [1, 2, 3, 4]);
        await events.cancel();
      },
    );

    test('live events bootstrap cursor and mark chat cache stale', () async {
      wsRepo.emitEvent(
        WsEvent(
          type: WsMessageType.event.value,
          payload: {
            'type': 'message.delta',
            'machineId': 'machine-1',
            'sessionId': sessionId,
            'seq': 6,
            'messagePart': {
              'app': {
                'partId': 'part-1',
                'messageId': 'msg-1',
                'role': 'agent',
                'delta': 'hello',
                'partType': 'text',
                'fullText': 'hello',
              },
            },
          },
        ),
      );

      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(repo.lastSeqFor('machine-1'), 6);
      expect(repo.transcriptWatermarkFor(sessionId), 6);
      expect(chatCacheRepo.staleMarked, [sessionId]);
      expect(wsRepo.replayHeadCalls, 1);
      expect(wsRepo.lastResyncSeq, isNull);

      repo.dispose();

      repo = EventRepository(
        wsRepo: wsRepo,
        chatCacheRepo: chatCacheRepo,
        replayCursorPersistDebounce: Duration.zero,
      );
      await repo.init();
      wsRepo.nextReplaySummary = const ReplaySummary(
        status: ReplayResyncStatus.ok,
        streamEpoch: 77,
        replayedThroughSeq: 6,
      );

      final result = await repo.resync('machine-1');

      expect(result.outcome, ResyncOutcome.complete);
      expect(wsRepo.replayHeadCalls, 1);
      expect(wsRepo.lastResyncSeq, 6);
      expect(wsRepo.lastResyncStreamEpoch, 77);
    });

    test(
      'live cursor bootstrap does not skip delayed events already seen by head',
      () async {
        wsRepo.nextReplayHead = const ReplayHeadSnapshot(
          streamEpoch: 77,
          replayedThroughSeq: 12,
        );
        final appliedSeqs = <int>[];
        final eventSub = repo.events.listen((event) {
          appliedSeqs.add(event.seq);
        });

        wsRepo.emitEvent(
          _messageDeltaWsEvent(
            machineId: 'machine-1',
            sessionId: sessionId,
            seq: 10,
            partId: 'part-10',
            messageId: 'msg-10',
            text: 'ten',
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));

        expect(repo.lastSeqFor('machine-1'), 10);

        wsRepo.emitEvent(
          _messageDeltaWsEvent(
            machineId: 'machine-1',
            sessionId: sessionId,
            seq: 11,
            partId: 'part-11',
            messageId: 'msg-11',
            text: 'eleven',
          ),
        );
        wsRepo.emitEvent(
          _messageDeltaWsEvent(
            machineId: 'machine-1',
            sessionId: sessionId,
            seq: 12,
            partId: 'part-12',
            messageId: 'msg-12',
            text: 'twelve',
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await eventSub.cancel();

        expect(appliedSeqs, [10, 11, 12]);
        expect(repo.lastSeqFor('machine-1'), 12);
        expect(repo.transcriptWatermarkFor(sessionId), 12);
      },
    );

    test(
      'reasoning events advance transcript watermark and stale cache',
      () async {
        wsRepo.emitEvent(
          WsEvent(
            type: WsMessageType.event.value,
            payload: {
              'type': 'reasoning',
              'machineId': 'machine-1',
              'sessionId': sessionId,
              'seq': 7,
              'messagePart': {
                'app': {
                  'partId': 'reasoning-part-1',
                  'messageId': 'msg-1',
                  'role': 'agent',
                  'delta': 'thinking',
                  'partType': 'reasoning',
                  'fullText': 'thinking',
                },
              },
            },
          ),
        );

        await Future<void>.delayed(const Duration(milliseconds: 50));

        expect(repo.transcriptWatermarkFor(sessionId), 7);
        expect(chatCacheRepo.staleMarked, [sessionId]);
      },
    );

    test('metadata-only events do not advance transcript watermark', () async {
      wsRepo.emitEvent(
        WsEvent(
          type: WsMessageType.event.value,
          payload: {
            'type': 'mode.changed',
            'machineId': 'machine-1',
            'sessionId': sessionId,
            'seq': 11,
            'modeChanged': {
              'app': {'currentModeId': 'plan'},
              'acp': {'currentModeId': 'plan'},
            },
          },
        ),
      );

      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(repo.transcriptWatermarkFor(sessionId), 0);
      expect(chatCacheRepo.staleMarked, isEmpty);
    });

    test(
      'resync applies replay pages incrementally and drops live overlap on drain',
      () async {
        wsRepo.nextReplayHead = const ReplayHeadSnapshot(
          streamEpoch: 77,
          replayedThroughSeq: 7,
        );
        wsRepo.emitEvent(
          _messageDeltaWsEvent(
            machineId: 'machine-1',
            sessionId: sessionId,
            seq: 7,
            partId: 'seed-part',
            messageId: 'msg-0',
            text: 'seed',
          ),
        );

        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(repo.lastSeqFor('machine-1'), 7);

        final seenSeqs = <int>[];
        final sub = repo.events.listen((event) {
          if (event.sessionId == sessionId) {
            seenSeqs.add(event.seq);
          }
        });

        wsRepo.nextReplayPages = [
          ReplayPage(
            streamEpoch: 77,
            events: [
              _messageDeltaWsEvent(
                machineId: 'machine-1',
                sessionId: sessionId,
                seq: 8,
                partId: 'replay-part',
                messageId: 'msg-1',
                text: 'replay',
              ),
            ],
          ),
        ];
        wsRepo.nextReplaySummary = const ReplaySummary(
          status: ReplayResyncStatus.ok,
          streamEpoch: 77,
          replayedThroughSeq: 8,
        );
        wsRepo.beforeReplaySummary = Completer<void>();

        final resyncFuture = repo.resync('machine-1');
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(seenSeqs, [8]);
        expect(repo.lastSeqFor('machine-1'), 8);

        wsRepo.emitEvent(
          _messageDeltaWsEvent(
            machineId: 'machine-1',
            sessionId: sessionId,
            seq: 8,
            partId: 'dup-part',
            messageId: 'msg-1',
            text: 'replay',
          ),
        );
        wsRepo.emitEvent(
          _messageDeltaWsEvent(
            machineId: 'machine-1',
            sessionId: sessionId,
            seq: 9,
            partId: 'live-part',
            messageId: 'msg-2',
            text: 'live',
          ),
        );

        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(seenSeqs, [8]);
        expect(repo.lastSeqFor('machine-1'), 8);

        wsRepo.beforeReplaySummary!.complete();
        final result = await resyncFuture;
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(result.outcome, ResyncOutcome.complete);
        expect(seenSeqs, [8, 9]);
        expect(repo.lastSeqFor('machine-1'), 9);

        await sub.cancel();
      },
    );

    test(
      'resync failure after applied pages preserves partial replay progress',
      () async {
        wsRepo.nextReplayHead = const ReplayHeadSnapshot(
          streamEpoch: 77,
          replayedThroughSeq: 7,
        );
        wsRepo.emitEvent(
          _messageDeltaWsEvent(
            machineId: 'machine-1',
            sessionId: sessionId,
            seq: 7,
            partId: 'seed-part',
            messageId: 'msg-0',
            text: 'seed',
          ),
        );

        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(repo.lastSeqFor('machine-1'), 7);

        final seenSeqs = <int>[];
        final sub = repo.events.listen((event) {
          if (event.sessionId == sessionId) {
            seenSeqs.add(event.seq);
          }
        });

        wsRepo.nextReplayPages = [
          ReplayPage(
            streamEpoch: 77,
            events: [
              _messageDeltaWsEvent(
                machineId: 'machine-1',
                sessionId: sessionId,
                seq: 8,
                partId: 'replay-part',
                messageId: 'msg-1',
                text: 'replay',
              ),
            ],
          ),
        ];
        wsRepo.beforeReplaySummary = Completer<void>();
        wsRepo.replayError = StateError('boom');

        final resyncFuture = repo.resync('machine-1');
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(seenSeqs, [8]);
        expect(repo.lastSeqFor('machine-1'), 8);

        wsRepo.emitEvent(
          _messageDeltaWsEvent(
            machineId: 'machine-1',
            sessionId: sessionId,
            seq: 8,
            partId: 'dup-part',
            messageId: 'msg-1',
            text: 'replay',
          ),
        );
        wsRepo.emitEvent(
          _messageDeltaWsEvent(
            machineId: 'machine-1',
            sessionId: sessionId,
            seq: 9,
            partId: 'live-part',
            messageId: 'msg-2',
            text: 'live',
          ),
        );

        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(seenSeqs, [8]);

        wsRepo.beforeReplaySummary!.complete();
        final result = await resyncFuture;
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(result.outcome, ResyncOutcome.failed);
        expect(result.highestSeqApplied, 8);
        expect(repo.lastSeqFor('machine-1'), 9);
        expect(seenSeqs, [8, 9]);

        await sub.cancel();
      },
    );

    test(
      'backfillMissingTitles does not overwrite an existing repair cwd',
      () async {
        wsRepo.nextResolvedSessions = [
          ResolvedSessionSnapshot(
            sessionId: sessionId,
            title: 'Resolved title',
            cwd: '/repo/root',
            status: SessionStatus.idle,
            updatedAt: DateTime.now(),
          ),
        ];

        final result = await repo.backfillMissingTitles(
          'machine-1',
          sessionIds: [sessionId],
          runtime: 'codex',
        );

        expect(result.ok, isTrue);
        expect(repo.sessionById(sessionId)?.cwd, '/tmp');
        expect(repo.sessionById(sessionId)?.title, 'Resolved title');
      },
    );

    test(
      'backfillMissingTitles skips inserting runtime-less resolved sessions',
      () async {
        wsRepo.nextResolvedSessions = [
          ResolvedSessionSnapshot(
            sessionId: 'resolved-only',
            title: 'Resolved title',
            cwd: '/repo/root',
            status: SessionStatus.idle,
            updatedAt: DateTime.now(),
          ),
        ];

        final result = await repo.backfillMissingTitles(
          'machine-1',
          sessionIds: ['resolved-only'],
        );

        expect(result.ok, isTrue);
        expect(repo.sessionById('resolved-only'), isNull);
      },
    );

    test(
      'catalog supplies creation independently from newer live activity',
      () async {
        final created = DateTime(2026, 1, 7, 12);
        final existing = repo.sessionById(sessionId)!;
        existing.createdAt = DateTime.utc(1);
        existing.updatedAt = DateTime(2026, 3, 2);
        await SessionDatabase.insertSession(existing);
        wsRepo.catalog = [
          for (final id in [sessionId, 'imported'])
            ResolvedSessionSnapshot(
              sessionId: id,
              title: 'Older title',
              cwd: '/repo',
              runtime: 'codex',
              status: SessionStatus.idle,
              createdAt: created.toUtc(),
              updatedAt: DateTime(2026, 2, 1),
            ),
        ];
        expect((await repo.syncSessionCatalog('machine-1')).changed, isTrue);
        expect(existing.updatedAt, DateTime(2026, 3, 2));
        expect(existing.title, isNot('Older title'));
        for (final row in await SessionDatabase.loadAll()) {
          expect(row.createdAt, created);
        }
        expect((await repo.syncSessionCatalog('machine-1')).changed, isFalse);
      },
    );

    test(
      'status events with zero time never replace session creation',
      () async {
        final original = repo.sessionById(sessionId)!.createdAt;
        final updated = original.add(const Duration(hours: 1));
        final changed = repo.sessionsChanged.first;
        wsRepo.emitEvent(
          WsEvent(
            type: WsMessageType.event.value,
            payload: {
              'type': 'session.status',
              'machineId': 'machine-1',
              'sessionId': sessionId,
              'seq': 7,
              'at': updated.toIso8601String(),
              'sessionStatus': {
                'app': {
                  'id': sessionId,
                  'title': '',
                  'status': 'running',
                  'createdAt': '0001-01-01T00:00:00Z',
                  'updatedAt': updated.toIso8601String(),
                },
              },
            },
          ),
        );
        await changed.timeout(const Duration(seconds: 2));
        expect(repo.sessionById(sessionId)!.createdAt, original);
        expect(repo.sessionById(sessionId)!.updatedAt, updated);
        expect((await SessionDatabase.loadAll()).single.createdAt, original);
      },
    );

    test(
      'archive sync removes only explicitly marked history and restores on unarchive',
      () async {
        wsRepo.removedIds.add(sessionId);
        await repo.syncSessionCatalog('machine-2');
        expect(repo.sessionById(sessionId), isNotNull);
        await repo.syncSessionCatalog('machine-1');
        expect(repo.sessionById(sessionId), isNull);
        expect(await SessionDatabase.loadAll(), isEmpty);
        wsRepo.removedIds.clear();
        wsRepo.catalog = [
          ResolvedSessionSnapshot(
            sessionId: sessionId,
            cwd: '/tmp',
            title: 'Restored',
            runtime: 'codex',
            status: SessionStatus.idle,
            updatedAt: DateTime.now(),
          ),
        ];
        await repo.syncSessionCatalog('machine-1');
        expect(repo.sessionById(sessionId)?.title, 'Restored');
      },
    );
    test(
      'delete rechecks idle and removes local history after an acknowledged no-op',
      () async {
        final session = repo.sessionById(sessionId)!;
        await expectLater(repo.deleteSession(session), throwsStateError);
        expect(wsRepo.removedIds, isEmpty);
        session.status = SessionStatus.idle;
        wsRepo.removedIds.add(sessionId);
        await repo.deleteSession(session);
        expect(repo.sessionById(sessionId), isNull);
        expect(await SessionDatabase.loadAll(), isEmpty);
      },
    );
    test(
      'first connection discovers history and reconnect preserves ownership',
      () async {
        wsRepo.catalog = [
          for (final id in ['desktop', sessionId])
            ResolvedSessionSnapshot(
              sessionId: id,
              title: 'Desktop',
              cwd: '/workspace',
              runtime: 'codex',
              status: SessionStatus.idle,
              updatedAt: DateTime.now(),
            ),
        ];
        expect((await repo.syncSessionCatalog('machine-2')).changed, isTrue);
        expect((await repo.syncSessionCatalog('machine-2')).changed, isFalse);
        expect(repo.sessionById(sessionId)?.machineId, 'machine-1');
        expect(repo.sessionById('desktop')?.machineId, 'machine-2');
        expect(repo.sessionById('desktop')?.isRead, isTrue);
        wsRepo.catalog = [];
        await repo.syncSessionCatalog('machine-2');
        expect(repo.sessionById('desktop')?.title, 'Desktop');
      },
    );

    test(
      'catalog failure falls back to known sessions and schedules retry',
      () async {
        wsRepo.catalogError = StateError('timeout');
        wsRepo.nextResolvedSessions = [
          ResolvedSessionSnapshot(
            sessionId: sessionId,
            title: 'Fallback',
            cwd: '/workspace',
            runtime: 'codex',
            status: SessionStatus.idle,
            updatedAt: DateTime.now(),
          ),
        ];
        final result = await repo.syncSessionCatalog('machine-1');
        expect(result.ok, isFalse);
        expect(repo.sessionById(sessionId)?.title, 'Fallback');
      },
    );

    test(
      'syncKnownSessions inserts missing resolved sessions and persists them',
      () async {
        final updatedAt = DateTime.now();
        wsRepo.nextResolvedSessions = [
          ResolvedSessionSnapshot(
            sessionId: 'resolved-only',
            title: 'Resolved title',
            cwd: '/repo/root',
            runtime: 'codex',
            status: SessionStatus.waitingApproval,
            updatedAt: updatedAt,
            configSnapshot: const SessionConfigSnapshot(
              modeConfigId: 'mode',
              currentMode: ModeOption(id: 'plan', label: 'Plan'),
              availableModes: [
                ModeOption(id: 'plan', label: 'Plan'),
                ModeOption(id: 'read-only', label: 'Read Only'),
              ],
            ),
          ),
        ];

        final result = await repo.syncKnownSessions('machine-1');

        expect(result.ok, isTrue);
        final session = repo.sessionById('resolved-only');
        expect(session, isNotNull);
        expect(session?.title, 'Resolved title');
        expect(session?.runtime, 'codex');
        expect(session?.cwd, '/repo/root');
        expect(session?.status, SessionStatus.waitingApproval);
        expect(session?.machineId, 'machine-1');
        expect(session?.configSnapshot.currentMode?.id, 'plan');

        final rows = await SessionDatabase.loadAll();
        final persisted = rows.firstWhere((row) => row.id == 'resolved-only');
        expect(persisted.title, 'Resolved title');
        expect(persisted.runtime, 'codex');
        expect(persisted.cwd, '/repo/root');
        expect(persisted.status, SessionStatus.waitingApproval);
        expect(persisted.mode, 'plan');
      },
    );

    test(
      'syncKnownSessions updates existing rows without clobbering empty fields',
      () async {
        final existingId = 'existing-${DateTime.now().microsecondsSinceEpoch}';
        final now = DateTime.now();
        await repo.registerSession(
          AgentSession(
            id: existingId,
            title: 'Keep title',
            machineId: 'machine-1',
            runtime: 'codex',
            cwd: '/keep',
            status: SessionStatus.idle,
            createdAt: now,
            updatedAt: now,
          ),
        );

        wsRepo.nextResolvedSessions = [
          ResolvedSessionSnapshot(
            sessionId: existingId,
            title: '',
            cwd: '',
            runtime: '',
            status: SessionStatus.waitingApproval,
            updatedAt: now.add(const Duration(minutes: 1)),
            configSnapshot: const SessionConfigSnapshot(
              modeConfigId: 'mode',
              currentMode: ModeOption(id: 'read-only', label: 'Read Only'),
            ),
          ),
        ];

        final result = await repo.syncKnownSessions('machine-1');

        expect(result.ok, isTrue);
        final session = repo.sessionById(existingId);
        expect(session?.title, 'Keep title');
        expect(session?.cwd, '/keep');
        expect(session?.runtime, 'codex');
        expect(session?.status, SessionStatus.waitingApproval);
        expect(session?.mode, 'read-only');

        final rows = await SessionDatabase.loadAll();
        final persisted = rows.firstWhere((row) => row.id == existingId);
        expect(persisted.status, SessionStatus.waitingApproval);
        expect(persisted.mode, 'read-only');
      },
    );

    test('syncKnownSessions returns failure when resolve rejects', () async {
      wsRepo.resolveError = Exception('no active session');

      final result = await repo.syncKnownSessions('machine-1');

      expect(result.ok, isFalse);
      expect(result.error.toString(), contains('no active session'));
    });

    test(
      'syncKnownSessions does not overwrite a newer live mode update',
      () async {
        wsRepo.nextResolvedSessions = [
          ResolvedSessionSnapshot(
            sessionId: sessionId,
            title: 'Resolved title',
            cwd: '/tmp',
            runtime: 'codex',
            status: SessionStatus.idle,
            updatedAt: DateTime.now(),
            configSnapshot: const SessionConfigSnapshot(
              modeConfigId: 'mode',
              currentMode: ModeOption(id: 'read-only', label: 'Read Only'),
              availableModes: [
                ModeOption(id: 'full-access', label: 'Full Access'),
                ModeOption(id: 'read-only', label: 'Read Only'),
              ],
            ),
          ),
        ];
        wsRepo.resolveBlocker = Completer<void>();

        final syncFuture = repo.syncKnownSessions('machine-1');
        await Future<void>.delayed(const Duration(milliseconds: 10));

        wsRepo.emitEvent(
          WsEvent(
            type: WsMessageType.event.value,
            payload: {
              'type': 'mode.changed',
              'machineId': 'machine-1',
              'sessionId': sessionId,
              'seq': 42,
              'modeChanged': {
                'app': {'currentModeId': 'full-access'},
                'acp': {
                  'configOptions': [
                    {
                      'id': 'mode',
                      'name': 'Approval Preset',
                      'type': 'select',
                      'category': 'mode',
                      'currentValue': 'full-access',
                      'options': [
                        {'value': 'full-access', 'name': 'Full Access'},
                        {'value': 'read-only', 'name': 'Read Only'},
                      ],
                    },
                  ],
                },
              },
            },
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));

        wsRepo.resolveBlocker!.complete();
        final result = await syncFuture;

        expect(result.ok, isTrue);
        final session = repo.sessionById(sessionId);
        expect(session?.configSnapshot.currentMode?.id, 'full-access');
        expect(
          session?.configSnapshot.availableModes
              .map((mode) => mode.id)
              .toList(),
          ['full-access', 'read-only'],
        );
      },
    );

    test(
      'backfillMissingTitles returns failure when resolve rejects',
      () async {
        wsRepo.resolveError = Exception('no active session');

        final result = await repo.backfillMissingTitles(
          'machine-1',
          runtime: 'codex',
        );

        expect(result.ok, isFalse);
        expect(result.error.toString(), contains('no active session'));
      },
    );

    test(
      'fetchPendingApprovals removes stale approvals for the machine',
      () async {
        repo.pendingApprovals['req-1'] = ApprovalRequest(
          id: 'req-1',
          sessionId: sessionId,
          title: 'stale',
          options: const [],
          createdAt: DateTime.now(),
        );

        await repo.fetchPendingApprovals('machine-1');

        expect(repo.pendingApprovals, isEmpty);
      },
    );

    test(
      'refreshSessionConfig applies session-scoped config from resolve',
      () async {
        wsRepo.nextResolvedSessions = [
          ResolvedSessionSnapshot(
            sessionId: sessionId,
            title: 'Resolved title',
            cwd: '/tmp',
            runtime: 'codex',
            status: SessionStatus.idle,
            updatedAt: DateTime.now(),
            configSnapshot: const SessionConfigSnapshot(
              modeConfigId: 'mode',
              currentMode: ModeOption(id: 'read-only', label: 'Read Only'),
              availableModes: [
                ModeOption(id: 'full-access', label: 'Full Access'),
                ModeOption(id: 'read-only', label: 'Read Only'),
              ],
            ),
          ),
        ];

        await repo.refreshSessionConfig(
          machineId: 'machine-1',
          sessionId: sessionId,
          runtime: 'codex',
        );

        final session = repo.sessionById(sessionId);
        expect(session?.configSnapshot.modeConfigId, 'mode');
        expect(session?.configSnapshot.currentMode?.id, 'read-only');
        expect(
          session?.configSnapshot.availableModes
              .map((mode) => mode.id)
              .toList(),
          ['full-access', 'read-only'],
        );
        expect(session?.runtime, 'codex');
        expect(session?.cwd, '/tmp');
      },
    );

    test(
      'refreshSessionConfig persists runtime and cwd even without config snapshot',
      () async {
        final runtimeOnlySessionId =
            'runtime-only-${DateTime.now().microsecondsSinceEpoch}';
        final now = DateTime.now();
        await repo.registerSession(
          AgentSession(
            id: runtimeOnlySessionId,
            machineId: 'machine-1',
            createdAt: now,
            updatedAt: now,
          ),
        );

        wsRepo.nextResolvedSessions = [
          ResolvedSessionSnapshot(
            sessionId: runtimeOnlySessionId,
            title: 'Resolved title',
            cwd: '/tmp/runtime-only',
            runtime: 'codex',
            status: SessionStatus.idle,
            updatedAt: now,
            configSnapshot: null,
          ),
        ];

        await repo.refreshSessionConfig(
          machineId: 'machine-1',
          sessionId: runtimeOnlySessionId,
        );

        final session = repo.sessionById(runtimeOnlySessionId);
        expect(session?.runtime, 'codex');
        expect(session?.cwd, '/tmp/runtime-only');

        await SessionDatabase.deleteSession(runtimeOnlySessionId);
      },
    );

    test(
      'refreshSessionConfig does not overwrite a newer live mode update',
      () async {
        wsRepo.nextResolvedSessions = [
          ResolvedSessionSnapshot(
            sessionId: sessionId,
            title: 'Resolved title',
            cwd: '/tmp',
            runtime: 'codex',
            status: SessionStatus.idle,
            updatedAt: DateTime.now(),
            configSnapshot: const SessionConfigSnapshot(
              modeConfigId: 'mode',
              currentMode: ModeOption(id: 'read-only', label: 'Read Only'),
              availableModes: [
                ModeOption(id: 'full-access', label: 'Full Access'),
                ModeOption(id: 'read-only', label: 'Read Only'),
              ],
            ),
          ),
        ];
        wsRepo.resolveBlocker = Completer<void>();

        final refreshFuture = repo.refreshSessionConfig(
          machineId: 'machine-1',
          sessionId: sessionId,
          runtime: 'codex',
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));

        wsRepo.emitEvent(
          WsEvent(
            type: WsMessageType.event.value,
            payload: {
              'type': 'mode.changed',
              'machineId': 'machine-1',
              'sessionId': sessionId,
              'seq': 12,
              'modeChanged': {
                'app': {'currentModeId': 'full-access'},
                'acp': {
                  'configOptions': [
                    {
                      'id': 'mode',
                      'name': 'Approval Preset',
                      'type': 'select',
                      'category': 'mode',
                      'currentValue': 'full-access',
                      'options': [
                        {'value': 'full-access', 'name': 'Full Access'},
                        {'value': 'read-only', 'name': 'Read Only'},
                      ],
                    },
                  ],
                },
              },
            },
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));

        wsRepo.resolveBlocker!.complete();
        await refreshFuture;

        final session = repo.sessionById(sessionId);
        expect(session?.configSnapshot.currentMode?.id, 'full-access');
        expect(
          session?.configSnapshot.availableModes
              .map((mode) => mode.id)
              .toList(),
          ['full-access', 'read-only'],
        );
      },
    );

    test(
      'refreshSessionConfig still persists runtime and cwd after a revision race',
      () async {
        final racingSessionId =
            'revision-race-${DateTime.now().microsecondsSinceEpoch}';
        final now = DateTime.now();
        await repo.registerSession(
          AgentSession(
            id: racingSessionId,
            machineId: 'machine-1',
            createdAt: now,
            updatedAt: now,
          ),
        );

        wsRepo.nextResolvedSessions = [
          ResolvedSessionSnapshot(
            sessionId: racingSessionId,
            title: 'Resolved title',
            cwd: '/tmp/revision-race',
            runtime: 'codex',
            status: SessionStatus.idle,
            updatedAt: now,
            configSnapshot: const SessionConfigSnapshot(
              modeConfigId: 'mode',
              currentMode: ModeOption(id: 'read-only', label: 'Read Only'),
              availableModes: [
                ModeOption(id: 'full-access', label: 'Full Access'),
                ModeOption(id: 'read-only', label: 'Read Only'),
              ],
            ),
          ),
        ];
        wsRepo.resolveBlocker = Completer<void>();

        final refreshFuture = repo.refreshSessionConfig(
          machineId: 'machine-1',
          sessionId: racingSessionId,
          runtime: 'codex',
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));

        wsRepo.emitEvent(
          WsEvent(
            type: WsMessageType.event.value,
            payload: {
              'type': 'mode.changed',
              'machineId': 'machine-1',
              'sessionId': racingSessionId,
              'seq': 34,
              'modeChanged': {
                'app': {'currentModeId': 'full-access'},
                'acp': {
                  'configOptions': [
                    {
                      'id': 'mode',
                      'name': 'Approval Preset',
                      'type': 'select',
                      'category': 'mode',
                      'currentValue': 'full-access',
                      'options': [
                        {'value': 'full-access', 'name': 'Full Access'},
                        {'value': 'read-only', 'name': 'Read Only'},
                      ],
                    },
                  ],
                },
              },
            },
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));

        wsRepo.resolveBlocker!.complete();
        await refreshFuture;

        final session = repo.sessionById(racingSessionId);
        expect(session?.runtime, 'codex');
        expect(session?.cwd, '/tmp/revision-race');
        expect(session?.configSnapshot.currentMode?.id, 'full-access');
        expect(
          session?.configSnapshot.availableModes
              .map((mode) => mode.id)
              .toList(),
          ['full-access', 'read-only'],
        );

        await SessionDatabase.deleteSession(racingSessionId);
      },
    );

    test(
      'applySessionConfigSnapshotIfUnchanged skips stale full snapshots after revision changes',
      () async {
        final baselineRevision = repo.sessionConfigRevisionFor(sessionId);

        wsRepo.emitEvent(
          WsEvent(
            type: WsMessageType.event.value,
            payload: {
              'type': 'mode.changed',
              'machineId': 'machine-1',
              'sessionId': sessionId,
              'seq': 21,
              'modeChanged': {
                'app': {'currentModeId': 'full-access'},
                'acp': {
                  'configOptions': [
                    {
                      'id': 'mode',
                      'name': 'Approval Preset',
                      'type': 'select',
                      'category': 'mode',
                      'currentValue': 'full-access',
                      'options': [
                        {'value': 'full-access', 'name': 'Full Access'},
                        {'value': 'read-only', 'name': 'Read Only'},
                      ],
                    },
                  ],
                },
              },
            },
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));

        final applied = await repo.applySessionConfigSnapshotIfUnchanged(
          sessionId,
          baselineRevision: baselineRevision,
          snapshot: const SessionConfigSnapshot(
            modeConfigId: 'mode',
            currentMode: ModeOption(id: 'read-only', label: 'Read Only'),
            availableModes: [
              ModeOption(id: 'full-access', label: 'Full Access'),
              ModeOption(id: 'read-only', label: 'Read Only'),
            ],
          ),
        );

        expect(applied, isFalse);
        final session = repo.sessionById(sessionId);
        expect(session?.configSnapshot.currentMode?.id, 'full-access');
      },
    );

    test(
      'session.status inserts an unknown attached session into sqlite',
      () async {
        final attachedId = 'attached-${DateTime.now().microsecondsSinceEpoch}';
        final updatedAt = DateTime.now();

        wsRepo.emitEvent(
          WsEvent(
            type: WsMessageType.event.value,
            payload: {
              'type': 'session.status',
              'machineId': 'machine-1',
              'sessionId': attachedId,
              'seq': 7,
              'at': updatedAt.toIso8601String(),
              'sessionStatus': {
                'app': {
                  'id': attachedId,
                  'title': 'Attached title',
                  'status': 'idle',
                  'runtime': 'codex',
                  'cwd': '/repo/attached',
                  'createdAt': updatedAt.toIso8601String(),
                  'updatedAt': updatedAt.toIso8601String(),
                },
              },
            },
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));

        final session = repo.sessionById(attachedId);
        expect(session, isNotNull);
        expect(session?.title, 'Attached title');
        expect(session?.runtime, 'codex');
        expect(session?.cwd, '/repo/attached');

        final rows = await SessionDatabase.loadAll();
        final persisted = rows.firstWhere((row) => row.id == attachedId);
        expect(persisted.title, 'Attached title');
        expect(persisted.runtime, 'codex');
        expect(persisted.cwd, '/repo/attached');
      },
    );

    test(
      'run and approval events do not update session status truth',
      () async {
        final baseAt = DateTime.now();

        wsRepo.emitEvent(
          WsEvent(
            type: WsMessageType.event.value,
            payload: {
              'type': 'session.status',
              'machineId': 'machine-1',
              'sessionId': sessionId,
              'seq': 7,
              'at': baseAt.toIso8601String(),
              'sessionStatus': {
                'app': {
                  'id': sessionId,
                  'title': 'Existing',
                  'status': 'idle',
                  'runtime': 'codex',
                  'cwd': '/tmp',
                  'createdAt': baseAt.toIso8601String(),
                  'updatedAt': baseAt.toIso8601String(),
                },
              },
            },
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(repo.sessionById(sessionId)?.status, SessionStatus.idle);

        wsRepo.emitEvent(
          WsEvent(
            type: WsMessageType.event.value,
            payload: {
              'type': 'approval.requested',
              'machineId': 'machine-1',
              'sessionId': sessionId,
              'seq': 8,
              'at': baseAt.add(const Duration(seconds: 1)).toIso8601String(),
              'approval': {
                'app': {
                  'requestId': 'req-status',
                  'createdAt': baseAt.toIso8601String(),
                  'runtime': 'codex',
                  'title': 'Approve',
                },
                'acp': {
                  'sessionId': sessionId,
                  'toolCall': {'toolCallId': 'call-1'},
                  'options': [],
                },
              },
            },
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(repo.sessionById(sessionId)?.status, SessionStatus.idle);

        wsRepo.emitEvent(
          WsEvent(
            type: WsMessageType.event.value,
            payload: {
              'type': 'run.failed',
              'machineId': 'machine-1',
              'sessionId': sessionId,
              'seq': 9,
              'at': baseAt.add(const Duration(seconds: 2)).toIso8601String(),
              'runFailed': {
                'app': {
                  'error': {'code': 'runtime', 'message': 'failed'},
                },
              },
            },
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(repo.sessionById(sessionId)?.status, SessionStatus.idle);

        wsRepo.emitEvent(
          WsEvent(
            type: WsMessageType.event.value,
            payload: {
              'type': 'run.finished',
              'machineId': 'machine-1',
              'sessionId': sessionId,
              'seq': 10,
              'at': baseAt.add(const Duration(seconds: 3)).toIso8601String(),
              'runFinished': {
                'app': {'stopReason': 'end_turn', 'totalTokens': 12},
              },
            },
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(repo.sessionById(sessionId)?.status, SessionStatus.idle);
        expect(repo.liveUsageFor(sessionId)?.totalTokens, 12);
      },
    );

    test('duplicate committed seq is dropped before status mutation', () async {
      final now = DateTime.now();

      Map<String, dynamic> statusEvent(int seq, String status) => {
        'type': 'session.status',
        'machineId': 'machine-1',
        'sessionId': sessionId,
        'seq': seq,
        'at': now.toIso8601String(),
        'sessionStatus': {
          'app': {
            'id': sessionId,
            'title': 'Existing',
            'status': status,
            'runtime': 'codex',
            'cwd': '/tmp',
            'createdAt': now.toIso8601String(),
            'updatedAt': now.toIso8601String(),
          },
        },
      };

      wsRepo.emitEvent(
        WsEvent(
          type: WsMessageType.event.value,
          payload: statusEvent(20, 'running'),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(repo.sessionById(sessionId)?.status, SessionStatus.running);

      wsRepo.emitEvent(
        WsEvent(
          type: WsMessageType.event.value,
          payload: statusEvent(20, 'idle'),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(repo.sessionById(sessionId)?.status, SessionStatus.running);
    });

    test('live seq zero is dropped before transcript mutation', () async {
      wsRepo.emitEvent(
        _messageDeltaWsEvent(
          machineId: 'machine-1',
          sessionId: sessionId,
          seq: 0,
          partId: 'part-zero',
          messageId: 'message-zero',
          text: 'must not apply',
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(repo.transcriptWatermarkFor(sessionId), 0);
      expect(chatCacheRepo.staleMarked, isEmpty);
    });
  });
}
