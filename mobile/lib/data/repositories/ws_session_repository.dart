import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:get/get.dart';
import 'package:muxagent/data/services/ws/models/ws_models.dart';

import '../../domain/approval.dart';
import '../../domain/enums.dart';
import '../../domain/fs_entry.dart';
import '../../domain/paired_machine.dart';
import '../../domain/prompt_content_block.dart';
import '../services/ws/models/acp_session_models.dart';
import '../services/ws/models/rpc_request_models.dart';
import '../services/ws/models/rpc_result_models.dart';
import '../services/ws/rpc_result_mapper.dart';
import '../services/ws/relay_ws_client.dart';
import '../services/ws/ws_types.dart';
import 'session_manager.dart';
import 'history_pages.dart';
import 'file_download.dart';

enum ReplayResyncStatus { ok, gap, reset }

typedef ResyncPageConsumer = FutureOr<void> Function(ReplayPage page);

class ReplayPage {
  final int streamEpoch;
  final List<WsEvent> events;

  const ReplayPage({required this.streamEpoch, required this.events});
}

class ReplaySummary {
  final ReplayResyncStatus status;
  final int streamEpoch;
  final int replayedThroughSeq;

  const ReplaySummary({
    required this.status,
    required this.streamEpoch,
    required this.replayedThroughSeq,
  });
}

class ReplayHeadSnapshot {
  final int streamEpoch;
  final int replayedThroughSeq;

  const ReplayHeadSnapshot({
    required this.streamEpoch,
    required this.replayedThroughSeq,
  });
}

const _pagedResyncMaxBytes = 256 * 1024;
const _pagedResyncMaxEvents = 128;

class WsSessionRepository {
  final RelayWsClient _relay;
  final SessionManager _sessions;

  WsSessionRepository({
    required RelayWsClient relay,
    required SessionManager sessions,
  }) : _relay = relay,
       _sessions = sessions;

  /// Raw WS event stream for EventRepository to consume.
  Stream<WsEvent> get events => _relay.events;

  Stream<WsMachineStatus> get machineStatus => _relay.machineStatus;

  Set<String> get activeSessionIds => _sessions.activeSessionIds;

  ValueListenable<Set<String>> get activeSessionIdsListenable =>
      _sessions.activeSessionIdsListenable;

  bool hasSession(String machineId) => _sessions.hasSession(machineId);

  Stream<String> get takeovers => _relay.takeovers;
  bool takenOver(String id) => _relay.takenOver(id);
  Stream<String> get reconnects => _relay.reconnects;
  bool yielded(String id) => _relay.yielded(id);
  Rx<ConnState> stateFor(String id) => _relay.stateFor(id);
  bool syncing(String id) => _relay.syncing.contains(id);
  void setSyncing(String id, bool value) => _relay.setSyncing(id, value);
  void replace(String id, {bool explicit = false}) =>
      _relay.replace(id, explicit: explicit);
  void networkChanged() => _relay.networkChanged();
  Future<bool> probe(String id) => _relay.probe(id);
  String? transportFor(String machineId) => _relay.paths[machineId];
  RxBool get relayConnected => _relay.relayConnected;
  Rx<ConnState> get connectionState => _relay.connectionState;

  bool get isConnected => _relay.isConnected;

  Future<void> connect({required String relayHttpUrl}) {
    return _relay.connect(relayHttpUrl: relayHttpUrl);
  }

  Future<void> ensureConnected({required String relayHttpUrl}) async {
    await _relay.connect(relayHttpUrl: relayHttpUrl);
  }

  Future<void> startSession({required PairedMachine machine}) {
    return _relay.startSession(machine: machine);
  }

  Future<bool> machineIdle(String id) => _relay.callRpcDecoded(
    machineId: id,
    method: 'machine.canRevoke',
    params: const {},
    decode: (data) => data['idle'] == true,
  );

  Future<void> revokeMachine(String id) => _relay.revokeMachine(id);

  Future<void> endSession(String machineId) {
    return _relay.endSession(machineId);
  }

  Future<AppRuntimeListResponseDto> listRuntimes({
    required String machineId,
  }) async {
    return _relay.callRpcDecoded(
      machineId: machineId,
      method: 'runtime.list',
      decode: AppRuntimeListResponseDto.fromJson,
    );
  }

  Future<List<AcpSessionConfigSelectOptionDto>> codexModels(
    String machineId,
  ) async {
    final option = await _relay.callRpcDecoded(
      machineId: machineId,
      method: 'runtime.modelOptions',
      decode: (json) => AcpSessionConfigOptionDto.fromJson(
        (json['configOptions'] as List).single as Map<String, dynamic>,
      ),
    );
    return option.options.flatten();
  }

  Future<AppSessionCreateResponseDto> createSession({
    required String machineId,
    required String cwd,
    required String runtime,
    bool useWorktree = false,
    String? permissionMode,
    Map<String, dynamic>? codex,
  }) async {
    return _relay.callRpcDecoded(
      machineId: machineId,
      method: 'session.create',
      params: {
        if (codex != null) 'codex': codex,
        ...RpcSessionCreateParamsDto(
          cwd: cwd,
          runtime: runtime,
          useWorktree: useWorktree,
          permissionMode: permissionMode,
        ).toJson(),
      },
      decode: AppSessionCreateResponseDto.fromJson,
    );
  }

  Future<AppSessionLoadResponseDto> loadSession({
    required String machineId,
    required String sessionId,
    required String cwd,
    required String runtime,
    String? permissionMode,
    String? model,
    bool Function()? cancelled,
  }) async {
    final first = await _relay.callRpcDecoded(
      machineId: machineId,
      method: 'session.load',
      params: {
        ...RpcSessionLoadParamsDto(
          sessionId: sessionId,
          cwd: cwd,
          runtime: runtime,
          permissionMode: permissionMode,
          model: model,
        ).toJson(),
        'historyPages': true,
      },
      decode: (data) => data,
    );
    final result = await readHistoryPages(
      first,
      (token, offset) => _relay.callRpcDecoded(
        machineId: machineId,
        method: 'session.historyPage',
        params: {'token': token, 'offset': offset},
        decode: (data) => data,
      ),
      cancelled: cancelled,
    );
    if (cancelled?.call() == true) throw StateError('history load cancelled');
    return AppSessionLoadResponseDto.fromJson(result);
  }

  Future<void> deleteSession({
    required String machineId,
    required String sessionId,
    required String runtime,
  }) async {
    final deleted = await _relay.callRpcDecoded(
      machineId: machineId,
      method: 'session.delete',
      params: {'sessionId': sessionId, 'runtime': runtime},
      decode: (data) => data['deleted'] == true,
    );
    if (!deleted) throw StateError('Deletion was not confirmed');
  }

  Future<AppSessionAttachResponseDto> attachSession({
    required String machineId,
    required String sessionId,
    required String runtime,
  }) async {
    return _relay.callRpcDecoded(
      machineId: machineId,
      method: 'session.attach',
      params: RpcSessionAttachParamsDto(
        sessionId: sessionId,
        runtime: runtime,
      ).toJson(),
      decode: AppSessionAttachResponseDto.fromJson,
    );
  }

  Stream<DownloadChunk> downloadFile({
    required String machineId,
    required String sessionId,
    required String path,
  }) async* {
    // The default Relay budget is 50 MiB/minute with a 5 MiB burst.
    // Reserve room for both Base64 layers and concurrent chat traffic.
    final elapsed = Stopwatch()..start();
    await for (final chunk in readDownload(
      (offset, version) => _relay.callRpcDecoded(
        machineId: machineId,
        method: 'fs.download',
        params: {
          'sessionId': sessionId,
          'path': path,
          'offset': offset,
          if (version != null) 'version': version,
        },
        decode: (data) => data,
      ),
    )) {
      yield chunk;
      if (chunk.received < chunk.total && transportFor(machineId) == 'Relay') {
        final wait =
            chunk.data.length * 1000 ~/ (384 * 1024) -
            elapsed.elapsedMilliseconds;
        if (wait > 0) await Future<void>.delayed(Duration(milliseconds: wait));
      }
      elapsed.reset();
    }
  }

  Future<List<FsEntry>> listFiles({
    required String machineId,
    required String sessionId,
    required String path,
  }) async {
    final response = await _relay.callRpcDecoded(
      machineId: machineId,
      method: 'fs.list',
      params: RpcFsListParamsDto(sessionId: sessionId, path: path).toJson(),
      decode: RpcFsListResponseDto.fromJson,
    );
    return RpcResultMapper.toFsEntries(response.entries);
  }

  Future<List<FsEntry>> searchFiles({
    required String machineId,
    required String sessionId,
    required String query,
  }) async {
    final response = await _relay.callRpcDecoded(
      machineId: machineId,
      method: 'fs.search',
      params: RpcFsSearchParamsDto(sessionId: sessionId, query: query).toJson(),
      decode: RpcFsSearchResponseDto.fromJson,
    );
    return RpcResultMapper.toFsEntries(response.results);
  }

  Future<ReplaySummary> consumeResyncPages({
    required String machineId,
    required int lastSeq,
    int? streamEpoch,
    required ResyncPageConsumer onPage,
  }) async {
    try {
      return await _consumeResyncPagesPaged(
        machineId: machineId,
        lastSeq: lastSeq,
        streamEpoch: streamEpoch,
        onPage: onPage,
      );
    } catch (e) {
      if (!_isUnknownMethodError(e, 'events.resyncPage')) {
        rethrow;
      }
    }

    return _consumeResyncPagesLegacy(
      machineId: machineId,
      lastSeq: lastSeq,
      streamEpoch: streamEpoch,
      onPage: onPage,
    );
  }

  Future<ReplaySummary> _consumeResyncPagesLegacy({
    required String machineId,
    required int lastSeq,
    int? streamEpoch,
    required ResyncPageConsumer onPage,
  }) async {
    final response = await _relay.callRpcDecoded(
      machineId: machineId,
      method: 'events.resync',
      params: RpcResyncEventsParamsDto(
        lastSeq: lastSeq,
        streamEpoch: streamEpoch,
      ).toJson(),
      decode: RpcResyncResponseDto.fromJson,
    );
    final status = switch (response.status) {
      RpcResyncStatusDto.ok => ReplayResyncStatus.ok,
      RpcResyncStatusDto.gap => ReplayResyncStatus.gap,
      RpcResyncStatusDto.reset => ReplayResyncStatus.reset,
    };
    if (status == ReplayResyncStatus.ok && response.events.isNotEmpty) {
      await onPage(
        ReplayPage(
          streamEpoch: response.streamEpoch,
          events: _mapReplayWsEvents(
            machineId: machineId,
            eventsPayload: response.events,
          ),
        ),
      );
    }
    return ReplaySummary(
      status: status,
      streamEpoch: response.streamEpoch,
      replayedThroughSeq: response.replayedThroughSeq,
    );
  }

  Future<ReplaySummary> _consumeResyncPagesPaged({
    required String machineId,
    required int lastSeq,
    int? streamEpoch,
    required ResyncPageConsumer onPage,
  }) async {
    var pageAfterSeq = lastSeq;
    int? responseEpoch;
    int? initialHead;
    while (true) {
      final response = await _relay.callRpcDecoded(
        machineId: machineId,
        method: 'events.resyncPage',
        params: RpcResyncEventsPageParamsDto(
          lastSeq: pageAfterSeq,
          streamEpoch: streamEpoch,
          maxBytes: _pagedResyncMaxBytes,
          maxEvents: _pagedResyncMaxEvents,
        ).toJson(),
        decode: RpcResyncPageResponseDto.fromJson,
      );
      final pageStatus = switch (response.status) {
        RpcResyncStatusDto.ok => ReplayResyncStatus.ok,
        RpcResyncStatusDto.gap => ReplayResyncStatus.gap,
        RpcResyncStatusDto.reset => ReplayResyncStatus.reset,
      };
      initialHead ??= response.replayedThroughSeq;
      responseEpoch ??= response.streamEpoch;
      if (responseEpoch != response.streamEpoch) {
        throw Exception('inconsistent resync pagination epoch');
      }

      if (pageStatus == ReplayResyncStatus.ok && response.events.isNotEmpty) {
        await onPage(
          ReplayPage(
            streamEpoch: response.streamEpoch,
            events: _mapReplayWsEvents(
              machineId: machineId,
              eventsPayload: response.events,
            ),
          ),
        );
      }

      if (pageStatus != ReplayResyncStatus.ok || !response.hasMore) {
        return ReplaySummary(
          status: pageStatus,
          streamEpoch: responseEpoch,
          replayedThroughSeq: response.replayedThroughSeq,
        );
      }
      if (response.events.isEmpty ||
          response.nextAfterSeq <= pageAfterSeq ||
          response.nextAfterSeq != response.events.last['seq'] ||
          response.nextAfterSeq > response.replayedThroughSeq) {
        throw const FormatException('invalid resync pagination cursor');
      }
      pageAfterSeq = response.nextAfterSeq;
      // Bound catch-up by the first head. Live events beyond it are fenced
      // by EventRepository, even if the producer outpaces pagination.
      if (pageAfterSeq >= initialHead) {
        return ReplaySummary(
          status: pageStatus,
          streamEpoch: responseEpoch,
          replayedThroughSeq: pageAfterSeq,
        );
      }
      await Future<void>.delayed(Duration.zero);
    }
  }

  List<WsEvent> _mapReplayWsEvents({
    required String machineId,
    required List<Map<String, dynamic>> eventsPayload,
  }) {
    final events = <WsEvent>[];
    for (final payload in eventsPayload) {
      final enrichedPayload = Map<String, dynamic>.from(payload);
      enrichedPayload.putIfAbsent('machineId', () => machineId);
      events.add(
        WsEvent(type: WsMessageType.event.value, payload: enrichedPayload),
      );
    }
    return events;
  }

  Future<ReplayHeadSnapshot> fetchReplayHead({
    required String machineId,
  }) async {
    final response = await _relay.callRpcDecoded(
      machineId: machineId,
      method: 'events.head',
      params: const {},
      decode: RpcReplayHeadResponseDto.fromJson,
    );
    return ReplayHeadSnapshot(
      streamEpoch: response.streamEpoch,
      replayedThroughSeq: response.replayedThroughSeq,
    );
  }

  bool _isUnknownMethodError(Object error, String method) {
    final text = error.toString();
    return text.contains('unknown method: $method') ||
        text.contains('method "$method" not found') ||
        text.contains("method '$method' not found") ||
        text.contains('method not found');
  }

  Future<List<ResolvedSessionSnapshot>> listSessions({
    required String machineId,
    Set<String>? removed,
  }) async {
    final response = await _relay.callRpcDecoded(
      machineId: machineId,
      method: 'session.list',
      params: const {'limit': 0},
      decode: (data) {
        removed?.addAll(
          (data['removed'] as List? ?? const []).whereType<String>(),
        );
        return RpcSessionResolveResponseDto.fromJson(data);
      },
    );
    return RpcResultMapper.toResolvedSessions(response.sessions);
  }

  Future<List<ResolvedSessionSnapshot>> resolveSessions({
    required String machineId,
    required Iterable<String> sessionIds,
    String? runtime,
  }) async {
    final response = await _relay.callRpcDecoded(
      machineId: machineId,
      method: 'session.resolve',
      params: RpcSessionResolveParamsDto(
        sessionIds: sessionIds.toList(),
        runtime: runtime,
      ).toJson(),
      decode: RpcSessionResolveResponseDto.fromJson,
    );
    return RpcResultMapper.toResolvedSessions(response.sessions);
  }

  Future<List<ApprovalRequest>> listPendingApprovals({
    required String machineId,
  }) async {
    final response = await _relay.callRpcDecoded(
      machineId: machineId,
      method: 'approvals.pending',
      params: const {},
      decode: RpcPendingApprovalsResponseDto.fromJson,
    );
    return RpcResultMapper.toPendingApprovals(response.approvals);
  }

  Future<void> setMode({
    required String machineId,
    required String sessionId,
    required String permissionMode,
  }) async {
    final response = await _relay.callRpcDecoded(
      machineId: machineId,
      method: 'session.setMode',
      params: RpcSessionSetModeParamsDto(
        sessionId: sessionId,
        permissionMode: permissionMode,
      ).toJson(),
      decode: RpcOkResponseDto.fromJson,
    );
    if (!response.ok) {
      throw Exception('session.setMode was not acknowledged');
    }
  }

  Future<List<AcpSessionConfigOptionDto>> modelOptions({
    required String machineId,
    required String sessionId,
    required bool force,
  }) {
    return _relay.callRpcDecoded<List<AcpSessionConfigOptionDto>>(
      machineId: machineId,
      method: 'session.modelOptions',
      params: {'sessionId': sessionId, 'force': force},
      decode: (json) => (json['configOptions'] as List)
          .map(
            (item) => AcpSessionConfigOptionDto.fromJson(
              item as Map<String, dynamic>,
            ),
          )
          .toList(),
    );
  }

  Future<void> setConfigOption({
    required String machineId,
    required String sessionId,
    required String configId,
    required String value,
  }) async {
    final response = await _relay.callRpcDecoded(
      machineId: machineId,
      method: 'session.setConfigOption',
      params: RpcSessionSetConfigOptionParamsDto(
        sessionId: sessionId,
        configId: configId,
        value: value,
      ).toJson(),
      decode: RpcOkResponseDto.fromJson,
    );
    if (!response.ok) {
      throw Exception('session.setConfigOption was not acknowledged');
    }
  }

  Future<Map<String, dynamic>> uploadChunk(
    String machineId,
    Map<String, dynamic> params,
  ) => _relay.callRpcDecoded(
    machineId: machineId,
    method: 'fs.upload',
    params: params,
    decode: (json) => json,
  );

  Future<void> promptSession({
    required String machineId,
    required String sessionId,
    required List<PromptContentBlock> content,
    bool? interrupt,
    bool answeringQuestion = false,
  }) async {
    final params = RpcSessionPromptParamsDto(
      sessionId: sessionId,
      content: content.map(PromptContentBlockDto.fromDomain).toList(),
    );
    final response = await _relay.callRpcDecoded(
      machineId: machineId,
      method: 'session.prompt',
      params: {
        ...params.toJson(),
        if (answeringQuestion)
          'delivery': 'answer'
        else if (interrupt != null)
          'delivery': interrupt ? 'interrupt' : 'queue',
      },
      decode: RpcAcceptedResponseDto.fromJson,
    );
    if (!response.accepted) {
      throw Exception('session.prompt was not accepted');
    }
  }

  Future<void> replyApproval({
    required String machineId,
    required String sessionId,
    required String requestId,
    required String optionId,
  }) async {
    final response = await _relay.callRpcDecoded(
      machineId: machineId,
      method: 'approval.reply',
      params: RpcApprovalReplyParamsDto(
        sessionId: sessionId,
        requestId: requestId,
        optionId: optionId,
      ).toJson(),
      decode: RpcOkResponseDto.fromJson,
    );
    if (!response.ok) {
      throw Exception('approval.reply was not acknowledged');
    }
  }

  Future<void> cancelSession({
    required String machineId,
    required String sessionId,
  }) async {
    final response = await _relay.callRpcDecoded(
      machineId: machineId,
      method: 'session.cancel',
      params: RpcSessionCancelParamsDto(sessionId: sessionId).toJson(),
      decode: RpcOkResponseDto.fromJson,
    );
    if (!response.ok) {
      throw Exception('session.cancel was not acknowledged');
    }
  }

  Future<void> close() => _relay.close();

  Future<void> resetConnection({Object? reason}) {
    return _relay.resetConnection(reason: reason);
  }
}
