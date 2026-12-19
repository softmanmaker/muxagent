import 'dart:async';

import 'package:flutter/foundation.dart';

import 'event_repository.dart';
import 'paired_machine_repository.dart';
import 'session_chat_cache_repository.dart';
import 'ws_session_repository.dart';

enum TranscriptRecoveryState { skipped, complete, fallbackNeeded, failed }

enum TranscriptRecoveryMode { metadataOnly, replayIfPossible }

enum MetadataRecoveryState { complete, degraded, skipped }

class ReconnectRecoveryResult {
  final String machineId;
  final TranscriptRecoveryState transcript;
  final MetadataRecoveryState metadata;
  final ResyncOutcome? resyncOutcome;
  final bool sessionReady;
  final bool statusesOk;
  final bool knownSessionsOk;
  final bool approvalsOk;
  final Object? transportError;

  const ReconnectRecoveryResult({
    required this.machineId,
    required this.transcript,
    required this.metadata,
    required this.sessionReady,
    required this.statusesOk,
    required this.knownSessionsOk,
    required this.approvalsOk,
    this.resyncOutcome,
    this.transportError,
  });
}

class ReconnectRecoveryCoordinator {
  final PairedMachineRepository _machines;
  final WsSessionRepository _wsRepo;
  final EventRepository _eventRepo;
  final SessionChatCacheRepository _chatCacheRepo;
  final _notifications = StreamController<ReconnectRecoveryResult>.broadcast();
  // Join repeated recovery requests for the same machine onto one future.
  final Map<String, Future<ReconnectRecoveryResult>> _inflightByRequest = {};
  final _running = <String, Completer<ReconnectRecoveryResult>>{};
  final _versions = <String, int>{};
  final _queues = <String, Future<void>>{};
  int version(String id) => _versions[id] ?? 0;

  // A confirmed failure or an explicit reconnect must bypass all waiters.
  void supersede(String id, {bool explicit = false, bool resetSession = true}) {
    _versions[id] = version(id) + 1;
    _queues.remove(id);
    for (final mode in TranscriptRecoveryMode.values) {
      final key = _requestKey(id, mode);
      _inflightByRequest.remove(key);
      final waiter = _running.remove(key);
      if (waiter != null && !waiter.isCompleted)
        waiter.completeError(StateError('recovery superseded'));
    }
    _eventRepo.abandonRecovery(id);
    if (resetSession) _wsRepo.replace(id, explicit: explicit);
    _wsRepo.setSyncing(id, false);
  }

  ReconnectRecoveryCoordinator({
    required PairedMachineRepository machines,
    required WsSessionRepository wsRepo,
    required EventRepository eventRepo,
    required SessionChatCacheRepository chatCacheRepo,
  }) : _machines = machines,
       _wsRepo = wsRepo,
       _eventRepo = eventRepo,
       _chatCacheRepo = chatCacheRepo;

  Stream<ReconnectRecoveryResult> get recoveries => _notifications.stream;

  Future<ReconnectRecoveryResult> recoverMachine(
    String machineId, {
    TranscriptRecoveryMode transcriptMode =
        TranscriptRecoveryMode.replayIfPossible,
  }) {
    final requestKey = _requestKey(machineId, transcriptMode);
    final pending = _inflightByRequest[requestKey];
    if (pending != null) {
      return pending;
    }

    final completer = Completer<ReconnectRecoveryResult>();
    final future = completer.future;
    future.ignore();
    _running[requestKey] = completer;
    _inflightByRequest[requestKey] = future;

    final attempt = version(machineId);
    final prior = _queues[machineId] ?? Future<void>.value();
    _queues[machineId] = prior.catchError((_) {}).then((_) async {
      try {
        if (attempt != version(machineId))
          throw StateError('recovery superseded');
        if (transcriptMode == TranscriptRecoveryMode.replayIfPossible)
          _eventRepo.beginRecovery(machineId);
        final outcome = await _recoverMachine(
          machineId,
          transcriptMode: transcriptMode,
        );
        if (attempt == version(machineId) && !_notifications.isClosed)
          _notifications.add(outcome);
        if (!completer.isCompleted) completer.complete(outcome);
      } catch (e, st) {
        if (!completer.isCompleted) completer.completeError(e, st);
      } finally {
        if (version(machineId) == attempt &&
            transcriptMode == TranscriptRecoveryMode.replayIfPossible) {
          _eventRepo.endRecovery(machineId);
          _wsRepo.setSyncing(machineId, false);
        }
        if (identical(_inflightByRequest[requestKey], future)) {
          _inflightByRequest.remove(requestKey);
          _running.remove(requestKey);
        }
      }
    });

    return future;
  }

  String _requestKey(String machineId, TranscriptRecoveryMode transcriptMode) {
    return '$machineId:${transcriptMode.name}';
  }

  Future<ReconnectRecoveryResult> _recoverMachine(
    String machineId, {
    required TranscriptRecoveryMode transcriptMode,
  }) async {
    final attempt = version(machineId);
    void check() {
      if (attempt != version(machineId))
        throw StateError('recovery superseded');
    }

    final machine = await _machines.getMachine(machineId);
    check();
    if (machine == null) {
      debugPrint('[ReconnectRecovery] machine not found: $machineId');
      return _emit(
        ReconnectRecoveryResult(
          machineId: machineId,
          transcript: TranscriptRecoveryState.failed,
          metadata: MetadataRecoveryState.skipped,
          sessionReady: false,
          statusesOk: false,
          knownSessionsOk: false,
          approvalsOk: false,
          transportError: StateError('machine not found'),
        ),
      );
    }

    try {
      final alreadyActiveTransport =
          _wsRepo.hasSession(machineId) &&
          (_wsRepo.isConnected ||
              _wsRepo.transportFor(machineId) == 'LAN' ||
              _wsRepo.transportFor(machineId) == 'WebRTC');
      debugPrint(
        '[ReconnectRecovery] machine=$machineId start '
        'transcriptMode=${transcriptMode.name} '
        'relayConnected=${_wsRepo.relayConnected.value} '
        'socketConnected=${_wsRepo.isConnected} '
        'hasSession=${_wsRepo.hasSession(machineId)} '
        'alreadyActive=$alreadyActiveTransport',
      );
      Object? transportError;
      if (!alreadyActiveTransport) {
        try {
          await _wsRepo.ensureConnected(relayHttpUrl: machine.relayHttpUrl);
          check();
          if (!_wsRepo.hasSession(machineId)) {
            await _wsRepo.startSession(machine: machine);
          }
        } catch (e) {
          transportError = e;
        }
      }

      check();
      final sessionReady =
          _wsRepo.hasSession(machineId) &&
          (_wsRepo.isConnected ||
              _wsRepo.transportFor(machineId) == 'LAN' ||
              _wsRepo.transportFor(machineId) == 'WebRTC');
      if (!sessionReady) {
        debugPrint(
          '[ReconnectRecovery] machine=$machineId transcript=failed '
          'metadata=skipped sessionReady=$sessionReady error=$transportError',
        );
        return _emit(
          ReconnectRecoveryResult(
            machineId: machineId,
            transcript: TranscriptRecoveryState.failed,
            metadata: MetadataRecoveryState.skipped,
            sessionReady: false,
            statusesOk: false,
            knownSessionsOk: false,
            approvalsOk: false,
            transportError: transportError,
          ),
        );
      }

      if (transcriptMode == TranscriptRecoveryMode.replayIfPossible)
        _wsRepo.setSyncing(machineId, true);
      final resync = transcriptMode == TranscriptRecoveryMode.metadataOnly
          ? null
          : await _eventRepo.resync(machineId);
      // Keep metadata/session-status repair ordered so resolve-based metadata
      // refresh runs before status repair and pending-approval hydration.
      check();
      final knownSessions = await _eventRepo.syncKnownSessions(machineId);
      check();
      final statuses = await _eventRepo.reconcileSessionStatus(machineId);
      check();
      final approvals = await _eventRepo.fetchPendingApprovals(machineId);

      check();
      final transcript = resync == null
          ? TranscriptRecoveryState.skipped
          : switch (resync.outcome) {
              ResyncOutcome.complete => TranscriptRecoveryState.complete,
              ResyncOutcome.incomplete =>
                TranscriptRecoveryState.fallbackNeeded,
              ResyncOutcome.noCursor => TranscriptRecoveryState.fallbackNeeded,
              ResyncOutcome.reset => TranscriptRecoveryState.fallbackNeeded,
              ResyncOutcome.failed =>
                sessionReady
                    ? TranscriptRecoveryState.fallbackNeeded
                    : TranscriptRecoveryState.failed,
            };
      final metadata = knownSessions.ok && statuses.ok && approvals.ok
          ? MetadataRecoveryState.complete
          : MetadataRecoveryState.degraded;
      final result = ReconnectRecoveryResult(
        machineId: machineId,
        transcript: transcript,
        metadata: metadata,
        resyncOutcome: resync?.outcome,
        sessionReady: sessionReady,
        statusesOk: statuses.ok,
        knownSessionsOk: knownSessions.ok,
        approvalsOk: approvals.ok,
        transportError: transportError ?? resync?.error,
      );
      if (result.transcript == TranscriptRecoveryState.fallbackNeeded) {
        await _chatCacheRepo.markMachineCachesStale(machineId);
      }
      debugPrint(
        '[ReconnectRecovery] machine=$machineId '
        'transcript=${result.transcript} metadata=${result.metadata} '
        'resyncOutcome=${result.resyncOutcome} sessionReady=${result.sessionReady} '
        'knownSessionsOk=${result.knownSessionsOk} statusesOk=${result.statusesOk} '
        'approvalsOk=${result.approvalsOk} '
        'lastSeqUsed=${resync?.lastSeqUsed} highestSeqApplied=${resync?.highestSeqApplied}',
      );
      return _emit(result);
    } catch (e) {
      check();
      final sessionReady =
          _wsRepo.hasSession(machineId) &&
          (_wsRepo.isConnected ||
              _wsRepo.transportFor(machineId) == 'LAN' ||
              _wsRepo.transportFor(machineId) == 'WebRTC');
      final transcript = transcriptMode == TranscriptRecoveryMode.metadataOnly
          ? TranscriptRecoveryState.skipped
          : sessionReady
          ? TranscriptRecoveryState.fallbackNeeded
          : TranscriptRecoveryState.failed;
      if (transcript == TranscriptRecoveryState.fallbackNeeded) {
        await _chatCacheRepo.markMachineCachesStale(machineId);
      }
      debugPrint('[ReconnectRecovery] recover $machineId failed: $e');
      return _emit(
        ReconnectRecoveryResult(
          machineId: machineId,
          transcript: transcript,
          metadata: MetadataRecoveryState.skipped,
          sessionReady: sessionReady,
          statusesOk: false,
          knownSessionsOk: false,
          approvalsOk: false,
          transportError: e,
        ),
      );
    }
  }

  ReconnectRecoveryResult _emit(ReconnectRecoveryResult result) {
    return result;
  }

  Future<void> dispose() async {
    await _notifications.close();
  }
}
