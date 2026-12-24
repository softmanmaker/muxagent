import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:get/get.dart';
import 'package:image_picker/image_picker.dart';
import 'package:record/record.dart';

import '../../data/repositories/event_repository.dart';
import '../../data/repositories/file_download.dart';
import '../../data/repositories/file_upload.dart';
import '../../data/repositories/prompt_delivery_preference.dart';
import '../../data/repositories/reconnect_recovery_coordinator.dart';
import '../../data/repositories/session_chat_cache_dto.dart';
import '../../data/repositories/session_chat_cache_repository.dart';
import '../../data/repositories/ws_session_repository.dart';
import '../../data/services/ws/event_envelope_parser.dart';
import '../../data/services/ws/models/acp_session_models.dart';
import '../../data/services/ws/session_config_mapper.dart';
import '../../data/services/ws/transport_error_classifier.dart';
import '../../domain/approval.dart';
import '../../domain/enums.dart';
import '../../domain/event.dart';
import '../../domain/fs_entry.dart';
import '../../domain/model_info.dart';
import '../../domain/mode_option.dart';
import '../../domain/message.dart';
import '../../domain/plan_entry.dart';
import '../../domain/prompt_content_block.dart';
import '../../domain/session_config_snapshot.dart';
import '../../domain/usage_info.dart';
import '../../i18n/tx.dart';
import '../../usecases/transcribe_audio.dart';
import '../../utils/app_toast.dart';
import 'chat_state.dart';
import '../../data/services/push/notification_inbox.dart';
import 'notification_focus.dart';
import 'widgets/mention_text_controller.dart';

enum ChatUiMode {
  initialLoading,
  normal,
  rebuildingReadonly,
  viewOnly,
  unsupported,
}

class ChatViewModel extends GetxController with WidgetsBindingObserver {
  final EventRepository _eventRepo;
  final ReconnectRecoveryCoordinator _recovery;
  final SessionChatCacheRepository _chatCacheRepo;
  final WsSessionRepository _wsRepo;
  final TranscribeAudioUseCase _transcribe;

  ChatViewModel({
    required EventRepository eventRepo,
    required ReconnectRecoveryCoordinator recovery,
    required SessionChatCacheRepository chatCacheRepo,
    required WsSessionRepository wsRepo,
    required TranscribeAudioUseCase transcribe,
  }) : _eventRepo = eventRepo,
       _recovery = recovery,
       _chatCacheRepo = chatCacheRepo,
       _wsRepo = wsRepo,
       _transcribe = transcribe;

  @visibleForTesting
  static bool shouldTriggerReconnectFallback({
    required ReconnectRecoveryResult result,
    required bool hasSeenDisconnect,
    required ConnState transportState,
    required bool hasSession,
  }) {
    return hasSeenDisconnect &&
        result.transcript == TranscriptRecoveryState.fallbackNeeded &&
        transportState == ConnState.connected &&
        hasSession &&
        result.sessionReady;
  }

  @visibleForTesting
  static bool shouldQueueReconnectFallback({
    required ReconnectRecoveryResult result,
    required bool hasSeenDisconnect,
    required ConnState transportState,
    required bool hasSession,
  }) {
    return hasSeenDisconnect &&
        result.transcript == TranscriptRecoveryState.fallbackNeeded &&
        transportState != ConnState.connected &&
        hasSession &&
        result.sessionReady;
  }

  @visibleForTesting
  static bool shouldResumeQueuedReconnectFallback({
    required bool hasQueuedReconnectFallback,
    required bool hasSeenDisconnect,
    required ConnState transportState,
    required bool hasSession,
  }) {
    return hasQueuedReconnectFallback &&
        hasSeenDisconnect &&
        transportState == ConnState.connected &&
        hasSession;
  }

  @visibleForTesting
  static bool shouldAttemptInitialPrompt({
    required bool didAttemptInitialPrompt,
    required String initialPrompt,
    required bool canPrompt,
  }) {
    return !didAttemptInitialPrompt &&
        initialPrompt.trim().isNotEmpty &&
        canPrompt;
  }

  @visibleForTesting
  static bool shouldClearPromptPendingFromSessionSnapshot({
    required bool applyPendingTruth,
  }) {
    return applyPendingTruth;
  }

  @visibleForTesting
  static bool shouldClearCancelPendingFromSessionSnapshot({
    required bool applyPendingTruth,
    required SessionStatus sessionStatus,
  }) {
    return applyPendingTruth &&
        sessionStatus != SessionStatus.running &&
        sessionStatus != SessionStatus.waitingApproval;
  }

  @visibleForTesting
  static bool shouldRepairCachedSession({
    required SessionChatCacheEntry? entry,
    required bool hasRenderableVisibleState,
    int transcriptWatermark = 0,
  }) {
    if (entry == null) {
      return !hasRenderableVisibleState;
    }
    if (!entry.isRenderable) {
      return true;
    }
    if (entry.cacheState == SessionChatCacheState.stale) {
      return true;
    }
    return transcriptWatermark > entry.lastAppliedSeq;
  }

  @visibleForTesting
  static bool shouldRetryRepairAfterSessionSnapshotSync({
    required ChatUiMode uiMode,
    required bool canRepair,
    required bool hasPendingRepair,
    required SessionChatCacheEntry? entry,
    required int transcriptWatermark,
    required bool isRebuilding,
    required bool hasActiveSessionLoad,
  }) {
    if (isRebuilding || hasActiveSessionLoad) {
      return false;
    }
    if (uiMode != ChatUiMode.viewOnly && uiMode != ChatUiMode.unsupported) {
      return false;
    }
    if (!hasPendingRepair) {
      return false;
    }
    return canRepair &&
        shouldRepairCachedSession(
          entry: entry,
          hasRenderableVisibleState: entry?.isRenderable ?? false,
          transcriptWatermark: transcriptWatermark,
        );
  }

  @visibleForTesting
  static ChatUiMode initialUiModeForCachedSession({
    required SessionChatCacheEntry entry,
    required bool canRepair,
    required bool needsRepair,
  }) {
    if (!needsRepair && entry.cacheState == SessionChatCacheState.ready) {
      return ChatUiMode.normal;
    }
    return canRepair ? ChatUiMode.rebuildingReadonly : ChatUiMode.viewOnly;
  }

  @visibleForTesting
  static bool shouldReplaceOptimisticUserMessage({
    required bool hasOptimisticUserMessage,
    required MessagePartEvent? part,
  }) {
    return hasOptimisticUserMessage &&
        part?.role == MessageRole.user &&
        part?.fromDesktop != true;
  }

  @visibleForTesting
  static bool shouldEnableComposer({
    required ChatUiMode uiMode,
    required ConnState transportState,
    required bool isRecoveringAfterReconnect,
  }) {
    return uiMode == ChatUiMode.normal &&
        transportState == ConnState.connected &&
        !isRecoveringAfterReconnect;
  }

  @visibleForTesting
  static bool shouldToastSessionLoadError({
    required Object error,
    required bool preserveVisible,
  }) {
    return !preserveVisible || !isRecoverableSessionTransportError(error);
  }

  @visibleForTesting
  static ChatUiMode restoredUiModeAfterSessionLoadFailure(
    ChatUiMode previousUiMode,
  ) {
    if (previousUiMode == ChatUiMode.rebuildingReadonly) {
      return ChatUiMode.viewOnly;
    }
    return previousUiMode;
  }

  @visibleForTesting
  static String restoreUnavailableCopy({
    required String runtime,
    required String cwd,
    Object? restoreError,
  }) {
    if (restoreError != null) {
      final message = restoreError.toString().trim().replaceFirst(
        RegExp(r'^(Exception|Bad state|TimeoutException):\s*'),
        '',
      );
      if (message == 'missing runtime for session.load') {
        return Tx.chatRestoreMissingRuntime.tr;
      }
      if (message == 'missing cwd for session.load') {
        return Tx.chatRestoreMissingCwd.tr;
      }
      return Tx.chatRestoreErrorWith(message);
    }

    final missingRuntime = runtime.trim().isEmpty;
    final missingCwd = cwd.trim().isEmpty;
    if (!missingRuntime && !missingCwd) return Tx.chatUnsupportedRestore.tr;
    if (missingRuntime && missingCwd) return Tx.chatRestoreMissingBoth.tr;
    if (missingRuntime) return Tx.chatRestoreMissingRuntime.tr;
    return Tx.chatRestoreMissingCwd.tr;
  }

  @visibleForTesting
  static bool hasPersistableVisibleTranscript({
    required Iterable<Message> messages,
    required Map<String, ApprovalRequest> approvals,
    required List<PlanEntry> planEntries,
  }) {
    return messages.isNotEmpty ||
        approvals.isNotEmpty ||
        planEntries.isNotEmpty;
  }

  @visibleForTesting
  static bool shouldPromoteCacheOnClose({required ChatUiMode uiMode}) {
    return uiMode == ChatUiMode.normal;
  }

  Stream<DownloadChunk> downloadFile(String path) => _wsRepo.downloadFile(
    machineId: machineId,
    sessionId: sessionId,
    path: path,
  );

  late final String machineId;
  late final String sessionId;
  late final String routeCwd;
  late final ChatState chatState;
  final effectiveCwd = ''.obs;
  final uiMode = ChatUiMode.initialLoading.obs;
  final restoreUnavailableMessage = ''.obs;

  final messages = <Message>[].obs;
  final approvals = <String, ApprovalRequest>{}.obs;
  final planEntries = <PlanEntry>[].obs;
  final sessionStatus = SessionStatus.idle.obs;
  final currentMode = Rxn<ModeOption>();
  final availableModes = <ModeOption>[].obs;
  final runtimeId = ''.obs;
  final sessionTitle = ''.obs;
  final isLoading = true.obs;
  final showScrollToBottomButton = false.obs;
  final pendingImages = <XFile>[].obs;
  final pendingFiles = <LocalAttachment>[].obs;
  final uploadProgress = Rxn<double>();
  bool _cancelUpload = false;

  void cancelUpload() => _cancelUpload = true;
  final pendingPreviews = <Uint8List>[].obs;
  final pendingMimeTypes = <String>[].obs;
  final inputController = MentionTextEditingController();
  final scrollController = ScrollController();
  final notificationFocus = Rxn<NotificationFocus>();
  Timer? _focusTimeout;

  void _clearFocus() {
    _focusTimeout?.cancel();
    notificationFocus.value?.dispose();
    notificationFocus.value = null;
  }

  void focusNotification(NotificationTarget target) {
    if (target.machineId != machineId || target.sessionId != sessionId) return;
    _clearFocus();
    notificationFocus.value = NotificationFocus(target, () {
      _focusTimeout?.cancel();
      _focusTimeout = Timer(const Duration(seconds: 3), _clearFocus);
    });
    _focusTimeout = Timer(const Duration(seconds: 30), () {
      _clearFocus();
      AppToast.show(Tx.notificationUnavailable.tr);
    });
  }

  final isVoiceRecording = false.obs;
  final isTranscribing = false.obs;
  final showModeDropdown = false.obs;
  final isChangingMode = false.obs;
  final pendingModeId = ''.obs;
  final showFilePicker = false.obs;
  final currentModel = Rxn<String>();
  final availableModels = <ModelInfo>[].obs;
  final modelConfigId = ''.obs;
  final filePickerEntries = <FsEntry>[].obs;
  final filePickerLoading = false.obs;
  final isFileSearchMode = false.obs;
  final usageVersion = 0.obs;
  final isRecoveringAfterReconnect = false.obs;
  String get cwd => effectiveCwd.value;
  String? get transportPath => _wsRepo.syncing(machineId)
      ? Tx.statusSyncing.tr
      : _wsRepo.transportFor(machineId);
  bool get takenOver => _wsRepo.takenOver(machineId);
  Rx<ConnState> get transportState => _wsRepo.stateFor(machineId);
  ConnState get currentTransportState => transportState.value;
  bool get canPrompt =>
      uploadProgress.value == null &&
      shouldEnableComposer(
        uiMode: uiMode.value,
        transportState: currentTransportState,
        isRecoveringAfterReconnect: isRecoveringAfterReconnect.value,
      ) &&
      !isPromptPending.value &&
      !isCancelingRun.value;
  bool get canMutateSession =>
      uiMode.value == ChatUiMode.normal &&
      currentTransportState == ConnState.connected &&
      !isCancelingRun.value;
  bool get _shouldPromoteCache => uiMode.value == ChatUiMode.normal;
  bool get canReplyApprovals =>
      uiMode.value == ChatUiMode.normal &&
      currentTransportState == ConnState.connected;
  bool get canCancelRun =>
      uiMode.value == ChatUiMode.normal &&
      currentTransportState == ConnState.connected &&
      !isCancelingRun.value &&
      (sessionStatus.value == SessionStatus.running ||
          sessionStatus.value == SessionStatus.waitingApproval);
  bool get inputReadOnly => !canPrompt;

  /// Live usage info for this session (cost, tokens, context window).
  UsageInfo? get usageInfo => _eventRepo.liveUsageFor(sessionId);

  bool get hasModeOptions => currentMode.value != null;
  bool get canOpenModeDropdown {
    return canOpenModeDropdownFor(
      currentMode: currentMode.value,
      availableModes: availableModes,
      isChangingMode: isChangingMode.value,
    );
  }

  @visibleForTesting
  static bool canOpenModeDropdownFor({
    required ModeOption? currentMode,
    required List<ModeOption> availableModes,
    required bool isChangingMode,
  }) {
    if (isChangingMode) {
      return false;
    }
    if (currentMode == null || availableModes.length < 2) {
      return false;
    }
    for (final mode in availableModes) {
      if (mode.id == currentMode.id) {
        return true;
      }
    }
    return false;
  }

  String _browsePath = '';
  int _atPosition = -1;
  String _lastMentionQuery = '';
  Timer? _searchDebounce;

  AudioRecorder? _voiceRecorder;
  final hasSttConfig = false.obs;
  bool _userIsScrolling = false;
  bool _isAnimatingToBottom = false;
  final queuedPrompts = <Message>[].obs;
  late final _localPrompts = LocalPromptQueue(queuedPrompts);
  final isPromptPending = false.obs;
  final isCancelingRun = false.obs;
  final pendingModelValue = ''.obs;
  bool _hasSeenDisconnect = false;
  int _recoveryEpoch = 0;
  bool _subscriptionsAttached = false;
  Timer? _cacheWriteDebounce;
  bool _cacheFlushInFlight = false;
  bool _cacheFlushQueued = false;
  bool _queuedPromoteReady = false;
  bool _queuedForceFlush = false;
  Completer<void>? _cacheFlushCompleter;
  bool _isRebuilding = false;
  final _rebuildBacklog = <AgentEvent>[];
  SessionChatCacheEntry? _lastCacheEntry;
  Future<bool>? _sessionLoadFuture;
  final refreshingHistory = false.obs;
  bool get canRefreshHistory =>
      !refreshingHistory.value &&
      !isLoading.value &&
      !isRecoveringAfterReconnect.value &&
      currentTransportState == ConnState.connected &&
      !takenOver;

  bool get canForceRefreshHistory =>
      canRefreshHistory && _canRepairSession() && !isPromptPending.value;

  // Both recoverMachine and its broadcast deliver the same result. A gap
  // must trigger one session.load, even when the user requested recovery.
  ReconnectRecoveryResult? _lastRecovery;
  Future<void>? _applyingRecovery;
  bool _pendingTranscriptRepair = false;
  bool _pendingReconnectFallback = false;
  int _visibleTranscriptWatermark = 0;
  ReplayHeadSnapshot? _coveredHistory;
  int _rebuildTranscriptWatermark = 0;
  String? _initialPrompt;
  bool _didAttemptInitialPrompt = false;
  ConnState _lastTransportState = ConnState.connected;

  StreamSubscription<AgentEvent>? _eventSub;
  StreamSubscription<void>? _sessionMetaSub;
  StreamSubscription<ReconnectRecoveryResult>? _recoverySub;
  Worker? _transportStateWorker;

  @override
  void onInit() {
    super.onInit();
    WidgetsBinding.instance.addObserver(this);
    final args = Get.arguments as Map<String, dynamic>;
    machineId = args['machineId'] as String;
    sessionId = args['sessionId'] as String;
    final target = args['notificationTarget'];
    if (target is NotificationTarget) focusNotification(target);
    routeCwd = args['cwd'] as String? ?? '';
    sessionTitle.value = args['sessionTitle'] as String? ?? '';
    if (sessionTitle.value.isEmpty) {
      sessionTitle.value = _eventRepo.sessionById(sessionId)?.title ?? '';
    }
    chatState = ChatState(sessionId: sessionId);

    // Initialize status from shared session metadata (not hardcoded idle)
    final existing = _eventRepo.sessionById(sessionId);
    if (existing != null) {
      sessionStatus.value = existing.status;
      runtimeId.value = existing.runtime;
      if (routeCwd.isEmpty && existing.cwd.isNotEmpty) {
        effectiveCwd.value = existing.cwd;
      }
    }
    final routeRuntime = (args['runtime'] as String?)?.trim() ?? '';
    if (routeRuntime.isNotEmpty) {
      runtimeId.value = routeRuntime;
    }
    if (routeCwd.isNotEmpty) {
      effectiveCwd.value = routeCwd;
    }

    _eventRepo.markViewing(sessionId);
    _eventRepo.markAsRead(sessionId);
    _lastTransportState = currentTransportState;

    scrollController.addListener(_onScrollChanged);
    inputController.addListener(_detectMention);
    _checkSttConfig();

    _syncSessionSnapshotFromRepository();

    _initialPrompt = args['initialPrompt'] as String?;
    final isNewSession = args['isNewSession'] as bool? ?? false;

    if (isNewSession) {
      _attachSubscriptions();
      _syncSessionSnapshotFromRepository();
      unawaited(_refreshSessionConfigInBackground());
      restoreUnavailableMessage.value = '';
      uiMode.value = ChatUiMode.normal;
      isLoading.value = false;
      _scheduleScrollStateSync();
      _maybeSendInitialPrompt();
    } else {
      unawaited(_openExistingSession());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && runtimeId.value == 'codex') {
      unawaited(_refreshSessionConfigInBackground());
    }
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(_flushSnapshotForBackground());
    }
  }

  void _attachSubscriptions() {
    if (_subscriptionsAttached) {
      return;
    }
    _subscriptionsAttached = true;
    subscribeEvents();
    _subscribeSessionSnapshot();
    _subscribeRecoveryNotifications();
    _subscribeTransportState();
  }

  @visibleForTesting
  void subscribeEvents() {
    _eventSub = _eventRepo.events
        .where((e) => e.machineId == machineId && e.sessionId == sessionId)
        .listen(_handleEvent);
  }

  void _subscribeSessionSnapshot() {
    _sessionMetaSub = _eventRepo.sessionsChanged.listen((_) {
      if (isClosed) return;
      if (_isRebuilding) return;
      _syncSessionSnapshotFromRepository();
      unawaited(_maybeResumeRepairAfterSessionSnapshotSync());
    });
  }

  void _subscribeRecoveryNotifications() {
    _recoverySub = _recovery.recoveries
        .where((result) => result.machineId == machineId)
        .listen((result) {
          unawaited(_acceptRecovery(result));
        });
  }

  void _subscribeTransportState() {
    _transportStateWorker = ever<ConnState>(transportState, (state) {
      unawaited(_handleTransportStateChange(state));
    });
    if (currentTransportState == ConnState.disconnected) {
      _hasSeenDisconnect = true;
    } else if (currentTransportState == ConnState.reconnecting) {
      _hasSeenDisconnect = true;
    }
  }

  Future<void> _handleTransportStateChange(ConnState state) async {
    final previous = _lastTransportState;
    _lastTransportState = state;
    if (state == ConnState.disconnected) {
      _hasSeenDisconnect = true;
      return;
    }
    if (state == ConnState.reconnecting) {
      _hasSeenDisconnect = true;
      return;
    }
    if (previous != ConnState.connected) {
      _syncSessionSnapshotFromRepository();
      await _maybeRunQueuedReconnectFallback();
      if (runtimeId.value == 'codex') {
        unawaited(_refreshSessionConfigInBackground());
      }
      _maybeSendInitialPrompt();
    }
  }

  Future<void> _openExistingSession() async {
    final token = _recoveryEpoch;
    _isRebuilding = true;
    _attachSubscriptions();
    final hydrated =
        _chatCacheRepo.hydratedCacheForSession(sessionId) ??
        await _chatCacheRepo.reloadHydratedSession(sessionId);
    if (isClosed || token != _recoveryEpoch) return;
    if (hydrated != null) {
      _applyHydratedCache(hydrated);
      _lastCacheEntry = hydrated.entry;
      final initialNeedsRepair = _needsRepair(
        hydrated.entry,
        hasRenderableVisibleState: true,
      );
      _pendingTranscriptRepair = initialNeedsRepair;
      uiMode.value = initialUiModeForCachedSession(
        entry: hydrated.entry,
        canRepair: _canRepairSession(),
        needsRepair: initialNeedsRepair,
      );
      isLoading.value = false;
      _scheduleScrollStateSync();
    }

    _syncSessionSnapshotFromRepository();
    _lastCacheEntry =
        hydrated?.entry ?? _chatCacheRepo.cacheForSession(sessionId);
    await _restoreBufferedEvents(token);
    if (isClosed || token != _recoveryEpoch) return;

    final needsRepair = _needsRepair(
      _lastCacheEntry,
      hasRenderableVisibleState: hydrated != null,
    );
    _pendingTranscriptRepair = needsRepair;
    if (!needsRepair) {
      unawaited(_refreshSessionConfigInBackground());
      restoreUnavailableMessage.value = '';
      uiMode.value = ChatUiMode.normal;
      _scrollToBottom();
      _maybeSendInitialPrompt();
      return;
    }

    if (!_canRepairSession()) {
      unawaited(_refreshSessionConfigInBackground());
      restoreUnavailableMessage.value = restoreUnavailableCopy(
        runtime: runtimeId.value,
        cwd: effectiveCwd.value,
      );
      uiMode.value = hydrated != null
          ? ChatUiMode.viewOnly
          : ChatUiMode.unsupported;
      isLoading.value = false;
      return;
    }

    await _performSessionLoad(preserveVisible: hydrated != null);
    unawaited(_refreshSessionConfigInBackground());
    _maybeSendInitialPrompt();
  }

  void _applyHydratedCache(SessionChatCacheHydrated hydrated) {
    chatState.replaceWith(hydrated.chatState);
    _visibleTranscriptWatermark = hydrated.entry.lastAppliedSeq;
    final epoch = _eventRepo.streamEpochFor(machineId);
    if (epoch != null &&
        hydrated.entry.cacheState == SessionChatCacheState.ready) {
      _coveredHistory = ReplayHeadSnapshot(
        streamEpoch: epoch,
        replayedThroughSeq: hydrated.entry.lastAppliedSeq,
      );
    }
    if (hydrated.entry.title.isNotEmpty) {
      sessionTitle.value = hydrated.entry.title;
    }
    messages.value = chatState.orderedMessages;
    approvals.value = Map.from(chatState.approvals);
    planEntries.value = List<PlanEntry>.from(chatState.planEntries);
  }

  bool _needsRepair(
    SessionChatCacheEntry? entry, {
    required bool hasRenderableVisibleState,
  }) {
    return shouldRepairCachedSession(
      entry: entry,
      hasRenderableVisibleState: hasRenderableVisibleState,
      transcriptWatermark: _eventRepo.transcriptWatermarkFor(sessionId),
    );
  }

  bool _canRepairSession() {
    final runtime = runtimeId.value.trim();
    final cwdValue = effectiveCwd.value.trim();
    return runtime.isNotEmpty && cwdValue.isNotEmpty;
  }

  void _maybeSendInitialPrompt() {
    final prompt = _initialPrompt?.trim() ?? '';
    if (_didAttemptInitialPrompt) {
      return;
    }
    if (prompt.isEmpty) {
      _didAttemptInitialPrompt = true;
      return;
    }
    if (!shouldAttemptInitialPrompt(
      didAttemptInitialPrompt: _didAttemptInitialPrompt,
      initialPrompt: prompt,
      canPrompt: canPrompt,
    )) {
      return;
    }
    _didAttemptInitialPrompt = true;
    unawaited(sendMessage(prompt));
  }

  void _syncSessionSnapshotFromRepository({bool applyPendingTruth = false}) {
    final session = _eventRepo.sessionById(sessionId);
    if (session != null) {
      sessionStatus.value = session.status;
      if (isPromptPending.value &&
          shouldClearPromptPendingFromSessionSnapshot(
            applyPendingTruth: applyPendingTruth,
          )) {
        isPromptPending.value = false;
      }
      if (isCancelingRun.value &&
          shouldClearCancelPendingFromSessionSnapshot(
            applyPendingTruth: applyPendingTruth,
            sessionStatus: session.status,
          )) {
        isCancelingRun.value = false;
      }
      if (session.title.isNotEmpty) {
        sessionTitle.value = session.title;
      }
      if (session.runtime.isNotEmpty) {
        runtimeId.value = session.runtime;
      }
      if (session.cwd.isNotEmpty) {
        effectiveCwd.value = session.cwd;
      }
      _applyRepositoryConfigSnapshot(session.configSnapshot);
    }

    for (final approval in _eventRepo.approvalsForSession(sessionId)) {
      final existing = chatState.approvals[approval.id];
      if (existing == null) {
        chatState.approvals[approval.id] = approval;
        continue;
      }
      chatState.approvals[approval.id] = ApprovalRequest(
        id: existing.id,
        sessionId: existing.sessionId,
        toolCallId: existing.toolCallId ?? approval.toolCallId,
        runtime: existing.runtime ?? approval.runtime,
        title: existing.title.isNotEmpty ? existing.title : approval.title,
        kind: existing.kind ?? approval.kind,
        bodyText: existing.bodyText ?? approval.bodyText,
        interaction: approval.interaction ?? existing.interaction,
        command: existing.command ?? approval.command,
        cwd: existing.cwd ?? approval.cwd,
        reason: existing.reason ?? approval.reason,
        planMarkdown: existing.planMarkdown ?? approval.planMarkdown,
        allowedPrompts: existing.allowedPrompts.isNotEmpty
            ? existing.allowedPrompts
            : approval.allowedPrompts,
        options: existing.options.isNotEmpty
            ? existing.options
            : approval.options,
        createdAt: existing.createdAt,
        resolved: existing.resolved,
      );
    }
    approvals.value = Map.from(chatState.approvals);
  }

  Future<void> _acceptRecovery(ReconnectRecoveryResult result) {
    if (identical(result, _lastRecovery)) return _applyingRecovery!;
    _lastRecovery = result;
    return _applyingRecovery = _handleRecoveryNotification(result);
  }

  Future<void> refreshHistory({bool force = false}) async {
    if (force ? !canForceRefreshHistory : !canRefreshHistory) return;
    refreshingHistory.value = true;
    try {
      if (force) {
        // Always request a full scoped replay, even with a ready cache and
        // unchanged transcript watermark. Keep the current view until valid.
        final ok = await _performSessionLoad(preserveVisible: true);
        if (!ok || isClosed) return;
        _pendingReconnectFallback = false;
        unawaited(_refreshSessionConfigInBackground());
      } else {
        final result = await _recovery.recoverMachine(machineId);
        if (isClosed) return;
        await _acceptRecovery(result);
        final recovered = switch (result.transcript) {
          TranscriptRecoveryState.complete => true,
          TranscriptRecoveryState.fallbackNeeded =>
            !_pendingTranscriptRepair && !_pendingReconnectFallback,
          _ => false,
        };
        if (!result.sessionReady || !recovered) {
          throw StateError('History sync incomplete');
        }
      }
      if (!isClosed) AppToast.show(Tx.chatRefreshDone.tr);
    } catch (error) {
      if (!isClosed) AppToast.show(Tx.chatRefreshFailed.tr);
    } finally {
      refreshingHistory.value = false;
    }
  }

  // MainShell owns retries for every paired machine, including off-screen chats.
  // A complete machine recovery only needs repo-derived UI refresh. Any
  // fallback-needed transcript recovery escalates to active-session replay via
  // session.load so the open transcript is rebuilt from daemon history.
  Future<void> _handleRecoveryNotification(
    ReconnectRecoveryResult result,
  ) async {
    if (isClosed) return;

    debugPrint(
      '[ChatRecovery] session=$sessionId machine=$machineId '
      'transcript=${result.transcript} metadata=${result.metadata} '
      'hasSeenDisconnect=$_hasSeenDisconnect '
      'transport=$currentTransportState '
      'hasSession=${_wsRepo.hasSession(machineId)} '
      'sessionReady=${result.sessionReady}',
    );
    _syncSessionSnapshotFromRepository(
      applyPendingTruth: result.knownSessionsOk || result.statusesOk,
    );
    if (result.transcript == TranscriptRecoveryState.fallbackNeeded) {
      _hasSeenDisconnect = true;
    }
    if (!_hasSeenDisconnect) return;

    if (result.transcript == TranscriptRecoveryState.skipped) {
      unawaited(_refreshSessionConfigInBackground());
      return;
    }

    if (result.transcript == TranscriptRecoveryState.complete) {
      _pendingReconnectFallback = false;
      unawaited(_refreshSessionConfigInBackground());
      _hasSeenDisconnect = false;
      _maybeSendInitialPrompt();
      return;
    }
    final hasSession = _wsRepo.hasSession(machineId);
    if (shouldQueueReconnectFallback(
      result: result,
      hasSeenDisconnect: _hasSeenDisconnect,
      transportState: currentTransportState,
      hasSession: hasSession,
    )) {
      _pendingReconnectFallback = true;
      return;
    }
    if (!shouldTriggerReconnectFallback(
      result: result,
      hasSeenDisconnect: _hasSeenDisconnect,
      transportState: currentTransportState,
      hasSession: hasSession,
    )) {
      return;
    }

    await _runReconnectFallback();
  }

  Future<void> _maybeRunQueuedReconnectFallback() async {
    if (!shouldResumeQueuedReconnectFallback(
      hasQueuedReconnectFallback: _pendingReconnectFallback,
      hasSeenDisconnect: _hasSeenDisconnect,
      transportState: currentTransportState,
      hasSession: _wsRepo.hasSession(machineId),
    )) {
      return;
    }
    await _runReconnectFallback();
  }

  Future<void> _runReconnectFallback() async {
    _pendingReconnectFallback = false;
    debugPrint(
      '[ChatRecovery] session=$sessionId machine=$machineId '
      'triggering=session.load-fallback',
    );
    final refreshed = await _chatCacheRepo.reloadSession(sessionId);
    if (isClosed) return;
    _lastCacheEntry = refreshed;
    _pendingTranscriptRepair = true;
    if (!_canRepairSession()) {
      unawaited(_refreshSessionConfigInBackground());
      if (refreshed != null && refreshed.isRenderable) {
        uiMode.value = ChatUiMode.viewOnly;
      } else {
        restoreUnavailableMessage.value = restoreUnavailableCopy(
          runtime: runtimeId.value,
          cwd: effectiveCwd.value,
        );
      }
      _maybeSendInitialPrompt();
      return;
    }
    await _performSessionLoad(
      preserveVisible:
          _hasVisibleTranscript || (refreshed?.isRenderable ?? false),
    );
    unawaited(_refreshSessionConfigInBackground());
    if (!isClosed) {
      _hasSeenDisconnect = false;
    }
    _maybeSendInitialPrompt();
  }

  void _applyRepositoryConfigSnapshot(SessionConfigSnapshot snapshot) {
    modelConfigId.value = snapshot.modelConfigId ?? '';
    currentModel.value = snapshot.currentModel;
    availableModels.value = snapshot.availableModels;
    availableModes.value = snapshot.availableModes;
    currentMode.value = snapshot.currentMode;
    if (pendingModeId.value.isNotEmpty &&
        currentMode.value?.id == pendingModeId.value) {
      pendingModeId.value = '';
      isChangingMode.value = false;
    }
    if (pendingModelValue.value.isNotEmpty &&
        currentModel.value == pendingModelValue.value) {
      pendingModelValue.value = '';
    }
    if (!canOpenModeDropdown) {
      showModeDropdown.value = false;
    }
  }

  Future<void> _maybeResumeRepairAfterSessionSnapshotSync() async {
    final repairStillNeeded = shouldRepairCachedSession(
      entry: _lastCacheEntry,
      hasRenderableVisibleState: _lastCacheEntry?.isRenderable ?? false,
      transcriptWatermark: _eventRepo.transcriptWatermarkFor(sessionId),
    );
    if (!repairStillNeeded) {
      _pendingTranscriptRepair = false;
    }
    if (!ChatViewModel.shouldRetryRepairAfterSessionSnapshotSync(
      uiMode: uiMode.value,
      canRepair: _canRepairSession(),
      hasPendingRepair: _pendingTranscriptRepair,
      entry: _lastCacheEntry,
      transcriptWatermark: _eventRepo.transcriptWatermarkFor(sessionId),
      isRebuilding: _isRebuilding,
      hasActiveSessionLoad: _sessionLoadFuture != null,
    )) {
      return;
    }
    await _performSessionLoad(
      preserveVisible:
          _hasVisibleTranscript || (_lastCacheEntry?.isRenderable ?? false),
    );
    unawaited(_refreshSessionConfigInBackground());
    _maybeSendInitialPrompt();
  }

  Future<void> _refreshSessionConfigInBackground() async {
    if (isClosed ||
        machineId.isEmpty ||
        currentTransportState != ConnState.connected ||
        _sessionLoadFuture != null) {
      return;
    }
    if (runtimeId.value == 'codex') {
      await refreshModelOptions();
      if (!optionsFailed.value) return;
    }
    try {
      await _eventRepo.refreshSessionConfig(
        machineId: machineId,
        sessionId: sessionId,
        runtime: runtimeId.value.trim().isEmpty ? null : runtimeId.value.trim(),
      );
    } catch (e) {
      debugPrint('[ChatVM] refresh session config failed: $e');
    }
  }

  Future<void> _reconcileSessionTruthAfterAck() async {
    try {
      if (isClosed ||
          machineId.isEmpty ||
          currentTransportState != ConnState.connected) {
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
      if (isClosed || currentTransportState != ConnState.connected) {
        return;
      }
      final result = await _eventRepo.syncKnownSessions(machineId);
      if (!result.ok) {
        debugPrint('[ChatVM] session truth reconcile failed: ${result.error}');
        return;
      }
      _syncSessionSnapshotFromRepository(applyPendingTruth: true);
    } catch (e) {
      debugPrint('[ChatVM] session truth reconcile threw: $e');
    }
  }

  Future<void> _clearModePendingAfterTimeout(String requestedModeId) async {
    await Future<void>.delayed(const Duration(seconds: 5));
    if (isClosed || pendingModeId.value != requestedModeId) {
      return;
    }
    isChangingMode.value = false;
    pendingModeId.value = '';
  }

  Future<void> _clearModelPendingAfterTimeout(String requestedModel) async {
    await Future<void>.delayed(const Duration(seconds: 5));
    if (isClosed || pendingModelValue.value != requestedModel) {
      return;
    }
    pendingModelValue.value = '';
  }

  Future<void> _clearCancelPendingAfterTimeout() async {
    await Future<void>.delayed(const Duration(seconds: 10));
    if (isClosed) {
      return;
    }
    isCancelingRun.value = false;
  }

  Future<bool> _performSessionLoad({required bool preserveVisible}) async {
    final inFlight = _sessionLoadFuture;
    if (inFlight != null) {
      return inFlight;
    }

    final future = _runSessionLoad(preserveVisible: preserveVisible);
    _sessionLoadFuture = future;
    try {
      return await future;
    } finally {
      if (identical(_sessionLoadFuture, future)) _sessionLoadFuture = null;
    }
  }

  Future<bool> _runSessionLoad({required bool preserveVisible}) async {
    final loadToken = ++_recoveryEpoch;
    final loadRuntime = runtimeId.value.trim();
    final loadCwd = effectiveCwd.value.trim();
    final previousUiMode = uiMode.value;

    _cacheWriteDebounce?.cancel();
    isRecoveringAfterReconnect.value = preserveVisible;
    if (preserveVisible) {
      _isRebuilding = true;
      _rebuildTranscriptWatermark = 0;
      _rebuildBacklog.clear();
      uiMode.value = ChatUiMode.rebuildingReadonly;
      isLoading.value = false;
    } else {
      _isRebuilding = true;
      _rebuildTranscriptWatermark = 0;
      _rebuildBacklog.clear();
      _resetTranscriptState();
      uiMode.value = ChatUiMode.initialLoading;
      isLoading.value = true;
    }

    try {
      if (loadCwd.isEmpty) throw Exception('missing cwd for session.load');
      if (loadRuntime.isEmpty) {
        throw Exception('missing runtime for session.load');
      }
      final session = _eventRepo.sessionById(sessionId);
      final mode = session?.mode ?? '';
      final model = session?.model ?? '';
      final baselineConfigRevision = _eventRepo.sessionConfigRevisionFor(
        sessionId,
      );

      // Scoped history has seq=0. Capture the head BEFORE loading so a
      // concurrent machine replay cannot append the same deltas again.
      // Events produced during the load must remain eligible for delivery.
      final knownBeforeLoad = _eventRepo.transcriptWatermarkFor(sessionId);
      ReplayHeadSnapshot? head;
      try {
        head = await _wsRepo.fetchReplayHead(machineId: machineId);
      } catch (error) {
        // Older daemons can still serve session.load without events.head.
        debugPrint('[ChatRecovery] unavailable replay head: $error');
      }
      if (isClosed || loadToken != _recoveryEpoch) return false;
      final response = await _wsRepo.loadSession(
        machineId: machineId,
        sessionId: sessionId,
        cwd: loadCwd,
        runtime: loadRuntime,
        permissionMode: mode.isNotEmpty && mode != 'default' ? mode : null,
        model: model,
        cancelled: () => isClosed || loadToken != _recoveryEpoch,
      );
      if (!response.app.ok) {
        throw Exception('session.load failed');
      }
      if (response.app.sessionId != sessionId) {
        throw FormatException(
          'session.load returned sessionId ${response.app.sessionId} for $sessionId',
        );
      }

      if (isClosed || loadToken != _recoveryEpoch) return false;
      if (!response.app.replay.complete) {
        throw StateError('session.load replay incomplete');
      }

      final replayState = await _buildChatStateFromScopedReplay(
        response.app.replay.events,
        loadToken,
      );
      if (isClosed || loadToken != _recoveryEpoch) return false;
      final loadedRuntime = response.app.runtime;
      final loadedCwd = response.app.cwd.isNotEmpty
          ? response.app.cwd
          : loadCwd;
      if (loadedRuntime.isNotEmpty) runtimeId.value = loadedRuntime;
      final snapshot = SessionConfigMapper.snapshotFromConfigOptions(
        runtimeId: runtimeId.value,
        configOptions: response.acp.configOptions ?? const [],
        modes: response.acp.modes,
      );
      await _eventRepo.applySessionLoadSnapshot(
        machineId: machineId,
        sessionId: sessionId,
        runtime: loadedRuntime.isNotEmpty ? loadedRuntime : loadRuntime,
        cwd: loadedCwd,
        title: response.app.title,
        status: response.app.status,
        updatedAt: response.app.updatedAt,
        baselineConfigRevision: baselineConfigRevision,
        configSnapshot: snapshot,
      );
      if (isClosed || loadToken != _recoveryEpoch) return false;
      _syncSessionSnapshotFromRepository(applyPendingTruth: true);

      for (var i = 0; i < _rebuildBacklog.length; i++) {
        if (i > 0 && i % 32 == 0) {
          await Future<void>.delayed(Duration.zero);
          if (isClosed || loadToken != _recoveryEpoch) return false;
        }
        final event = _rebuildBacklog[i];
        if (_coveredByHistory(event, head)) continue;
        _applyTranscriptEventToState(
          event,
          replayState,
          updateVisibleCollections: false,
          allowOptimisticAdoption: false,
        );
      }

      final refreshedSession = _eventRepo.sessionById(sessionId);
      if (refreshedSession != null && refreshedSession.cwd.isNotEmpty) {
        effectiveCwd.value = refreshedSession.cwd;
      } else {
        effectiveCwd.value = loadedCwd;
      }

      _coveredHistory = head;
      chatState.replaceWith(replayState);
      // Events arriving while the cache write awaits must go straight
      // into the replaced state, not into a backlog about to be cleared.
      _rebuildBacklog.clear();
      _isRebuilding = false;
      _visibleTranscriptWatermark = _rebuildTranscriptWatermark;
      if (knownBeforeLoad > _visibleTranscriptWatermark &&
          (head == null || knownBeforeLoad <= head.replayedThroughSeq)) {
        _visibleTranscriptWatermark = knownBeforeLoad;
      }
      _syncVisibleStateFromChatState();
      _syncSessionSnapshotFromRepository();
      await _flushVisibleSnapshot(promoteReady: true, force: true);
      if (!isClosed && loadToken == _recoveryEpoch) {
        _pendingTranscriptRepair = false;
        restoreUnavailableMessage.value = '';
        uiMode.value = ChatUiMode.normal;
        isLoading.value = false;
      }
      return true;
    } catch (e) {
      if (isClosed || loadToken != _recoveryEpoch) return false;
      if (preserveVisible && _rebuildBacklog.isNotEmpty) {
        await _restoreBufferedEvents(loadToken);
        if (isClosed || loadToken != _recoveryEpoch) return false;
      }
      if (refreshingHistory.value ||
          shouldToastSessionLoadError(
            error: e,
            preserveVisible: preserveVisible,
          )) {
        AppToast.show(
          restoreUnavailableCopy(
            runtime: loadRuntime,
            cwd: loadCwd,
            restoreError: e,
          ),
        );
      } else {
        debugPrint(
          '[ChatRecovery] session.load recovered with preserved UI: $e',
        );
      }
      if (preserveVisible) {
        if (!isClosed && loadToken == _recoveryEpoch) {
          uiMode.value = restoredUiModeAfterSessionLoadFailure(previousUiMode);
        }
      } else if (!isClosed && loadToken == _recoveryEpoch) {
        restoreUnavailableMessage.value = restoreUnavailableCopy(
          runtime: loadRuntime,
          cwd: loadCwd,
          restoreError: e,
        );
        uiMode.value = ChatUiMode.unsupported;
      }
      return false;
    } finally {
      _isRebuilding = false;
      _rebuildTranscriptWatermark = 0;
      _rebuildBacklog.clear();
      isRecoveringAfterReconnect.value = false;
      if (!isClosed && loadToken == _recoveryEpoch) {
        if (uiMode.value != ChatUiMode.initialLoading) {
          isLoading.value = false;
        }
        _syncSessionSnapshotFromRepository();
        _syncVisibleStateFromChatState();
        _scheduleScrollStateSync();
      }
    }
  }

  void _resetTranscriptState() {
    chatState.reset();
    _visibleTranscriptWatermark = 0;
    _coveredHistory = null;
    messages.clear();
    approvals.clear();
    planEntries.clear();
    showScrollToBottomButton.value = false;
    _userIsScrolling = false;
    _isAnimatingToBottom = false;
  }

  bool get _hasVisibleTranscript =>
      chatState.orderedMessages.isNotEmpty ||
      chatState.approvals.isNotEmpty ||
      chatState.planEntries.isNotEmpty;

  bool get _hasPersistableVisibleTranscript => hasPersistableVisibleTranscript(
    messages: chatState.orderedMessages,
    approvals: chatState.approvals,
    planEntries: chatState.planEntries,
  );

  Future<ChatState> _buildChatStateFromScopedReplay(
    List<Map<String, dynamic>> replayEvents,
    int loadToken,
  ) async {
    final target = ChatState(sessionId: sessionId);
    for (var i = 0; i < replayEvents.length; i++) {
      if (i > 0 && i % 32 == 0) {
        await Future<void>.delayed(Duration.zero);
        if (isClosed || loadToken != _recoveryEpoch) break;
      }
      final payload = replayEvents[i];
      final event = EventEnvelopeParser.parseScopedReplayEvent(
        payload,
        machineId: machineId,
      );
      if (event.sessionId != sessionId) {
        throw const FormatException('Replay event belongs to another session');
      }
      _applyTranscriptEventToState(
        event,
        target,
        updateVisibleCollections: false,
        allowOptimisticAdoption: false,
      );
    }
    return target;
  }

  bool _coveredByHistory(AgentEvent event, ReplayHeadSnapshot? head) =>
      head != null &&
      event.seq > 0 &&
      event.seq <= head.replayedThroughSeq &&
      eventAffectsTranscript(event.type) &&
      head.streamEpoch == _eventRepo.streamEpochFor(machineId);

  void _handleEvent(AgentEvent event) {
    _observeCommittedEventEvidence(event);
    if (_isRebuilding) {
      _rebuildBacklog.add(event);
      _rebuildTranscriptWatermark = _advanceTranscriptWatermark(
        _rebuildTranscriptWatermark,
        event,
      );
      return;
    }
    _applyVisibleEvent(event);
  }

  Future<void> _restoreBufferedEvents(int token) async {
    // Continue buffering until the last batch is committed so events
    // arriving at a yield cannot overtake already queued deltas.
    for (var i = 0; i < _rebuildBacklog.length; i++) {
      if (i > 0 && i % 32 == 0) {
        await Future<void>.delayed(Duration.zero);
        if (isClosed || token != _recoveryEpoch) return;
      }
      _applyVisibleEvent(_rebuildBacklog[i]);
    }
    _isRebuilding = false;
    if (_rebuildBacklog.isNotEmpty) _refreshMessages();
    _rebuildBacklog.clear();
  }

  void _applyVisibleEvent(AgentEvent event) {
    _visibleTranscriptWatermark = _advanceTranscriptWatermark(
      _visibleTranscriptWatermark,
      event,
    );
    if (_coveredByHistory(event, _coveredHistory)) return;
    _applyEventToState(event, chatState, updateVisibleCollections: true);
  }

  void _observeCommittedEventEvidence(AgentEvent event) {
    if (event.seq <= 0) return;
    if (isPromptPending.value) {
      final messagePart = event.messagePart;
      if (messagePart?.role == MessageRole.user ||
          event.type == EventType.sessionStatus ||
          event.type == EventType.runFinished ||
          event.type == EventType.runFailed) {
        isPromptPending.value = false;
      }
    }
    if (isCancelingRun.value && event.type == EventType.sessionStatus) {
      final status = event.session?.status;
      if (status != SessionStatus.running &&
          status != SessionStatus.waitingApproval) {
        isCancelingRun.value = false;
      }
    }
  }

  int _advanceTranscriptWatermark(int current, AgentEvent event) {
    if (!eventAffectsTranscript(event.type) || event.seq <= 0) {
      return current;
    }
    return event.seq > current ? event.seq : current;
  }

  void _applyTranscriptEventToState(
    AgentEvent event,
    ChatState target, {
    required bool updateVisibleCollections,
    bool allowOptimisticAdoption = true,
  }) {
    switch (event.type) {
      case EventType.reasoning:
      case EventType.messageDelta:
        if (event.messagePart != null) {
          if (allowOptimisticAdoption &&
              shouldReplaceOptimisticUserMessage(
                hasOptimisticUserMessage: _localPrompts.activeId != null,
                part: event.messagePart,
              )) {
            target.adoptLocalOptimisticUserMessage(
              event.messagePart!.messageId,
              localId: _localPrompts.activeId,
            );
            _localPrompts.activeId = null;
          }
          target.applyDelta(event.messagePart!);
          if (updateVisibleCollections && !isLoading.value) {
            _refreshMessages();
          }
        }

      case EventType.toolStarted:
      case EventType.toolUpdated:
      case EventType.toolCompleted:
      case EventType.toolFailed:
        if (event.tool != null) {
          target.applyToolEvent(event.tool!);
          if (updateVisibleCollections && !isLoading.value) {
            _refreshMessages();
          }
        }

      case EventType.approvalRequested:
        if (event.approval != null) {
          target.addApproval(event.approval!);
          if (updateVisibleCollections) {
            _refreshApprovals();
          }
        }

      case EventType.approvalReplied:
        if (event.approval != null) {
          target.resolveApproval(event.approval!.id);
          if (updateVisibleCollections) {
            _refreshApprovals();
          }
        }

      case EventType.runFailed:
        if (event.error != null && event.error!.message.isNotEmpty) {
          final errorMsg = Message(
            id: 'error-${event.at.millisecondsSinceEpoch}',
            sessionId: sessionId,
            role: MessageRole.agent,
            parts: [
              MessagePart(
                type: PartType.text,
                text: event.error!.code == 'session_writer_busy'
                    ? Tx.chatWriterBusy.tr
                    : event.error!.message,
              ),
            ],
            createdAt: event.at,
          );
          target.finalizeMessage(errorMsg);
          if (updateVisibleCollections && !isLoading.value) {
            _refreshMessages();
          }
        }

      case EventType.planUpdated:
        final entries = event.planUpdate?.entries;
        if (entries != null) {
          target.updatePlan(entries);
          if (updateVisibleCollections) {
            planEntries.value = entries;
            _scheduleSnapshotWrite();
          }
        }

      case EventType.sessionCatalogChanged:
      case EventType.runFinished:
      case EventType.sessionStatus:
      case EventType.usageUpdate:
      case EventType.modeChanged:
      case EventType.modelChanged:
      case null:
        break;
    }

    // Render the previous turn's final text or error before its successor.
    if (_localPrompts.afterEvent(target, event) && updateVisibleCollections) {
      _refreshMessages();
    }
  }

  void _applyEventToState(
    AgentEvent event,
    ChatState target, {
    required bool updateVisibleCollections,
  }) {
    _applyTranscriptEventToState(
      event,
      target,
      updateVisibleCollections: updateVisibleCollections,
    );

    switch (event.type) {
      case EventType.reasoning:
      case EventType.messageDelta:
      case EventType.toolStarted:
      case EventType.toolUpdated:
      case EventType.toolCompleted:
      case EventType.toolFailed:
      case EventType.approvalRequested:
      case EventType.approvalReplied:
      case EventType.runFailed:
      case EventType.planUpdated:
        break;

      case EventType.sessionCatalogChanged:
        break;
      case EventType.sessionStatus:
        if (event.session != null && updateVisibleCollections) {
          sessionStatus.value = event.session!.status;
          if (event.session!.title.isNotEmpty) {
            sessionTitle.value = event.session!.title;
          }
        }

      case EventType.usageUpdate:
        if (updateVisibleCollections) {
          usageVersion.value++;
        }

      case EventType.runFinished:
        if (updateVisibleCollections) {
          usageVersion.value++;
        }

      case EventType.modeChanged:
      case EventType.modelChanged:
        if (updateVisibleCollections) {
          _syncSessionSnapshotFromRepository();
          if (runtimeId.value == 'codex') {
            _configDebounce?.cancel();
            _configDebounce = Timer(
              const Duration(milliseconds: 120),
              () => unawaited(refreshModelOptions()),
            );
          }
        }

      case null:
        break;
    }
  }

  bool get _isAtBottom {
    if (!scrollController.hasClients) return true;
    return scrollController.position.pixels <= 100;
  }

  void _onScrollChanged() {
    if (_isAnimatingToBottom) return;
    if (showModeDropdown.value) showModeDropdown.value = false;
    _syncScrollState();
  }

  void toggleModeDropdown() {
    if (!canOpenModeDropdown) return;
    showModeDropdown.toggle();
  }

  Future<void> changeMode(ModeOption mode) async {
    if (!canMutateSession || isChangingMode.value) return;
    showModeDropdown.value = false;
    if (mode.id == currentMode.value?.id) return;

    isChangingMode.value = true;
    pendingModeId.value = mode.id;
    try {
      await _wsRepo.setMode(
        machineId: machineId,
        sessionId: sessionId,
        permissionMode: mode.id,
      );
      unawaited(_refreshSessionConfigInBackground());
      unawaited(_clearModePendingAfterTimeout(mode.id));
    } catch (e) {
      debugPrint('[ChatVM] changeMode failed: $e');
      isChangingMode.value = false;
      pendingModeId.value = '';
    }
  }

  final codexOptions = <String, AcpSessionConfigOptionDto>{}.obs;
  final optionsBusy = false.obs;
  final optionsFailed = false.obs;
  Timer? _configDebounce;
  bool _refreshAgain = false;

  Future<void> refreshModelOptions({
    bool force = false,
    String? key,
    String? value,
  }) async {
    if (isClosed || runtimeId.value != 'codex') return;
    if (optionsBusy.value) {
      if (key == null) _refreshAgain = true;
      return;
    }
    optionsBusy.value = true;
    optionsFailed.value = false;
    try {
      if (key != null && value != null) {
        if (!canMutateSession) return;
        await _wsRepo.setConfigOption(
          machineId: machineId,
          sessionId: sessionId,
          configId: key,
          value: value,
        );
      }
      final baseline = _eventRepo.sessionConfigRevisionFor(sessionId);
      final options = await _wsRepo.modelOptions(
        machineId: machineId,
        sessionId: sessionId,
        force: force,
      );
      if (isClosed) return;
      final snapshot = SessionConfigMapper.snapshotFromConfigOptions(
        runtimeId: runtimeId.value,
        configOptions: options,
      );
      if (snapshot.modelConfigId == null && snapshot.modeConfigId == null) {
        throw const FormatException('Missing Codex settings');
      }
      final session = _eventRepo.sessionById(sessionId);
      if (session != null &&
          !await _eventRepo.applySessionConfigSnapshotIfUnchanged(
            sessionId,
            baselineRevision: baseline,
            snapshot: snapshot,
            updatedAt: session.updatedAt,
          )) {
        _refreshAgain = true;
        return;
      }
      if (isClosed) return;
      _applyRepositoryConfigSnapshot(snapshot);
      codexOptions.assignAll({for (final o in options) o.id: o});
    } catch (_) {
      optionsFailed.value = true;
    } finally {
      optionsBusy.value = false;
      if (_refreshAgain && !isClosed) {
        _refreshAgain = false;
        unawaited(refreshModelOptions());
      }
    }
  }

  Future<void> changeModel(String value) async {
    if (!canMutateSession) return;
    if (value == currentModel.value) return;
    if (codexOptions.containsKey('model')) {
      await refreshModelOptions(key: 'model', value: value);
      return;
    }
    final configId = modelConfigId.value;
    if (configId.isEmpty) return;

    debugPrint(
      '[ChatVM] changeModel: $currentModel → $value (configId=$configId)',
    );

    pendingModelValue.value = value;
    try {
      await _wsRepo.setConfigOption(
        machineId: machineId,
        sessionId: sessionId,
        configId: configId,
        value: value,
      );
      unawaited(_refreshSessionConfigInBackground());
      unawaited(_clearModelPendingAfterTimeout(value));
    } catch (e) {
      debugPrint('[ChatVM] changeModel failed: $e');
      pendingModelValue.value = '';
    }
  }

  void _scrollToBottom() {
    _scrollToBottomInternal(animated: false, force: false);
  }

  void _setFollowBottom(bool userIsScrolling) {
    _userIsScrolling = userIsScrolling;
    showScrollToBottomButton.value = userIsScrolling;
  }

  void _syncScrollState() {
    if (!scrollController.hasClients) return;
    _setFollowBottom(!_isAtBottom);
  }

  void _scheduleScrollStateSync() {
    void sync() {
      if (_isAnimatingToBottom || !scrollController.hasClients) return;
      _syncScrollState();
    }

    WidgetsBinding.instance.addPostFrameCallback((_) => sync());
    Future.delayed(const Duration(milliseconds: 80), sync);
  }

  void _scrollToBottomInternal({required bool animated, required bool force}) {
    if (!force && (notificationFocus.value != null || _userIsScrolling)) {
      _scheduleScrollStateSync();
      return;
    }

    _setFollowBottom(false);

    if (!scrollController.hasClients) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!scrollController.hasClients) return;
        if (scrollController.position.pixels > 0.5) scrollController.jumpTo(0);
        _syncScrollState();
      });
      return;
    }

    if (scrollController.position.pixels <= 0.5) return;

    if (animated) {
      _isAnimatingToBottom = true;
      scrollController
          .animateTo(
            0,
            duration: const Duration(milliseconds: 240),
            curve: Curves.easeOutCubic,
          )
          .whenComplete(() {
            _isAnimatingToBottom = false;
            _syncScrollState();
          });
    } else {
      scrollController.jumpTo(0);
    }
  }

  void animateToBottom() {
    _scrollToBottomInternal(animated: true, force: true);
  }

  bool _messageRefreshPending = false;

  void _refreshMessages() {
    if (_messageRefreshPending) return;
    _messageRefreshPending = true;
    SchedulerBinding.instance.scheduleFrameCallback((_) {
      _messageRefreshPending = false;
      if (isClosed || _isRebuilding) return;
      messages.value = chatState.orderedMessages;
      _scrollToBottom();
      _scheduleScrollStateSync();
      _scheduleSnapshotWrite();
    });
  }

  void _refreshApprovals() {
    approvals.value = Map.from(chatState.approvals);
    _scrollToBottom();
    _scheduleScrollStateSync();
    _scheduleSnapshotWrite();
  }

  void _syncVisibleStateFromChatState() {
    messages.value = chatState.orderedMessages;
    approvals.value = Map.from(chatState.approvals);
    planEntries.value = List<PlanEntry>.from(chatState.planEntries);
    _scrollToBottom();
    _scheduleScrollStateSync();
  }

  void _scheduleSnapshotWrite() {
    _cacheWriteDebounce?.cancel();
    _cacheWriteDebounce = Timer(const Duration(milliseconds: 250), () {
      unawaited(_flushVisibleSnapshot(promoteReady: false));
    });
  }

  Future<void> _flushSnapshotForBackground() async {
    _cacheWriteDebounce?.cancel();
    _cacheWriteDebounce = null;
    await _flushVisibleSnapshot(promoteReady: _shouldPromoteCache, force: true);
  }

  Future<void> _flushVisibleSnapshot({
    required bool promoteReady,
    bool force = false,
  }) async {
    if (isClosed || _isRebuilding) {
      return;
    }
    _cacheFlushQueued = true;
    _queuedPromoteReady = _queuedPromoteReady || promoteReady;
    _queuedForceFlush = _queuedForceFlush || force;
    if (_cacheFlushInFlight) {
      await _cacheFlushCompleter?.future;
      return;
    }

    while (_cacheFlushQueued && !_isRebuilding && !isClosed) {
      final queuedPromoteReady = _queuedPromoteReady;
      final queuedForce = _queuedForceFlush;
      _cacheFlushQueued = false;
      _queuedPromoteReady = false;
      _queuedForceFlush = false;

      if (!queuedForce &&
          uiMode.value == ChatUiMode.initialLoading &&
          !_hasPersistableVisibleTranscript &&
          (_lastCacheEntry == null ||
              _lastCacheEntry!.cacheState == SessionChatCacheState.empty)) {
        continue;
      }

      _cacheFlushInFlight = true;
      _cacheFlushCompleter = Completer<void>();
      try {
        final nextState = _cacheStateForFlush(promoteReady: queuedPromoteReady);
        final entry = await _chatCacheRepo.persistSnapshot(
          sessionId: sessionId,
          machineId: machineId,
          title: sessionTitle.value,
          chatState: chatState,
          configSnapshot: _eventRepo.sessionConfigSnapshotFor(sessionId),
          cacheState: nextState,
          // Repository delivery is asynchronous. Never persist a cursor
          // ahead of the events actually represented by this snapshot.
          lastAppliedSeq: _visibleTranscriptWatermark,
        );
        _lastCacheEntry = entry;
      } finally {
        _cacheFlushInFlight = false;
        _cacheFlushCompleter?.complete();
        _cacheFlushCompleter = null;
      }
    }
  }

  SessionChatCacheState _cacheStateForFlush({required bool promoteReady}) {
    if (!_hasPersistableVisibleTranscript) {
      return SessionChatCacheState.empty;
    }
    return promoteReady
        ? SessionChatCacheState.ready
        : SessionChatCacheState.stale;
  }

  Future<void> pickFiles() async {
    try {
      final result = await FilePicker.platform.pickFiles(
        allowMultiple: true,
        withData: false,
      );
      if (result == null || isClosed) return;
      final files = <LocalAttachment>[];
      var total = pendingFiles.fold<int>(0, (n, f) => n + f.size);
      for (final item in result.files) {
        final file = File(item.path!);
        final size = await file.length();
        total += size;
        if (total > maxUploadBytes ||
            pendingFiles.length + files.length >= 20) {
          AppToast.show(Tx.chatFileLimit.tr);
          return;
        }
        files.add(LocalAttachment(file, item.name, size));
      }
      if (!isClosed) pendingFiles.addAll(files);
    } catch (_) {
      if (!isClosed) AppToast.show(Tx.chatFileFailed.tr);
    }
  }

  Future<void> pickImage() async {
    final remaining = 20 - pendingImages.length;
    if (remaining <= 0) return;
    final images = await ImagePicker().pickMultiImage(
      limit: remaining,
      maxWidth: 2000,
      maxHeight: 2000,
      requestFullMetadata: false,
    );
    for (final img in images) {
      pendingImages.add(img);
      pendingPreviews.add(await img.readAsBytes());
      pendingMimeTypes.add(_mimeType(img.name));
    }
  }

  void removeImage(int index) {
    if (index >= 0 && index < pendingImages.length) {
      pendingImages.removeAt(index);
      pendingPreviews.removeAt(index);
      pendingMimeTypes.removeAt(index);
    }
  }

  Future<void> _checkSttConfig() async {
    hasSttConfig.value = await _transcribe.hasConfig();
  }

  Future<void> startVoiceInput() async {
    // Show stop button immediately for responsive feedback.
    isVoiceRecording.value = true;

    _voiceRecorder = AudioRecorder();
    if (!await _voiceRecorder!.hasPermission()) {
      AppToast.show(Tx.newRecordingPermissionDenied.tr);
      isVoiceRecording.value = false;
      _voiceRecorder = null;
      return;
    }

    final path =
        '${Directory.systemTemp.path}/voice_${DateTime.now().millisecondsSinceEpoch}.m4a';
    try {
      await _voiceRecorder!.start(
        const RecordConfig(
          encoder: AudioEncoder.aacLc,
          sampleRate: 16000,
          numChannels: 1,
        ),
        path: path,
      );
    } catch (e) {
      AppToast.show(Tx.newRecordingStartFailed.tr);
      isVoiceRecording.value = false;
      await _voiceRecorder!.dispose();
      _voiceRecorder = null;
      return;
    }

    if (!await _voiceRecorder!.isRecording()) {
      AppToast.show(Tx.newMicrophoneUnavailable.tr);
      isVoiceRecording.value = false;
      await _voiceRecorder!.dispose();
      _voiceRecorder = null;
      return;
    }
  }

  Future<void> stopVoiceInput() async {
    if (_voiceRecorder == null) {
      isVoiceRecording.value = false;
      return;
    }

    final path = await _voiceRecorder!.stop();
    await _voiceRecorder!.dispose();
    _voiceRecorder = null;

    if (path == null) {
      isVoiceRecording.value = false;
      AppToast.show(Tx.newRecordingFailed.tr);
      return;
    }

    final file = File(path);
    final size = await file.length();
    if (size < 100) {
      isVoiceRecording.value = false;
      AppToast.show(Tx.newNoAudioCaptured.tr);
      try {
        await file.delete();
      } catch (_) {}
      return;
    }

    // Transition directly: recording → transcribing (no gap/flash).
    isTranscribing.value = true;
    isVoiceRecording.value = false;
    try {
      final bytes = await file.readAsBytes();
      final result = await _transcribe.call(bytes, 'audio/m4a');
      if (result.text.isNotEmpty) {
        final current = inputController.text;
        if (current.isNotEmpty && !current.endsWith(' ')) {
          inputController.text = '$current ${result.text}';
        } else {
          inputController.text = '$current${result.text}';
        }
        // Move cursor to end
        inputController.selection = TextSelection.collapsed(
          offset: inputController.text.length,
        );
      }
    } catch (e) {
      AppToast.show(Tx.transcriptionFailed(e));
    } finally {
      isTranscribing.value = false;
      try {
        await File(path).delete();
      } catch (_) {}
    }
  }

  // ── File mention detection ──

  void _detectMention() {
    final value = inputController.value;

    // Skip during IME composing (e.g. Chinese pinyin input)
    if (value.composing.isValid && !value.composing.isCollapsed) return;

    final text = value.text;
    final cursorPos = value.selection.baseOffset;
    if (cursorPos < 0) return;

    // Scan backwards from cursor for nearest valid @
    int atPos = -1;
    for (var i = cursorPos - 1; i >= 0; i--) {
      if (text[i] == '@') {
        // Valid @ must be at start of text or preceded by whitespace
        if (i == 0 || text[i - 1] == ' ' || text[i - 1] == '\n') {
          atPos = i;
        }
        break; // Stop at first @ found regardless of validity
      }
      // Stop scanning if we hit whitespace before finding @
      if (text[i] == ' ' || text[i] == '\n') break;
    }

    if (atPos < 0) {
      if (showFilePicker.value) _dismissFilePicker();
      return;
    }

    final query = text.substring(atPos + 1, cursorPos);

    // Space in query terminates mention
    if (query.contains(' ')) {
      if (showFilePicker.value) _dismissFilePicker();
      return;
    }

    _atPosition = atPos;

    if (query.isEmpty) {
      // Browse mode
      isFileSearchMode.value = false;
      if (!showFilePicker.value) {
        showFilePicker.value = true;
        _browsePath = '';
        _fetchListing(_browsePath);
      }
    } else {
      // Search mode
      isFileSearchMode.value = true;
      showFilePicker.value = true;
      if (query != _lastMentionQuery) {
        _lastMentionQuery = query;
        _searchDebounce?.cancel();
        _searchDebounce = Timer(const Duration(milliseconds: 300), () {
          _fetchSearch(query);
        });
      }
    }
  }

  Future<void> _fetchListing(String path) async {
    filePickerLoading.value = true;
    try {
      filePickerEntries.value = await _wsRepo.listFiles(
        machineId: machineId,
        sessionId: sessionId,
        path: path,
      );
    } catch (e) {
      debugPrint('[ChatVM] fs.list failed: $e');
      filePickerEntries.clear();
    } finally {
      filePickerLoading.value = false;
    }
  }

  Future<void> _fetchSearch(String query) async {
    filePickerLoading.value = true;
    try {
      filePickerEntries.value = await _wsRepo.searchFiles(
        machineId: machineId,
        sessionId: sessionId,
        query: query,
      );
    } catch (e) {
      debugPrint('[ChatVM] fs.search failed: $e');
      filePickerEntries.clear();
    } finally {
      filePickerLoading.value = false;
    }
  }

  void onFileEntryDrillDown(FsEntry entry) {
    _browsePath = entry.path;
    _fetchListing(_browsePath);
  }

  void onFileEntryTap(FsEntry entry) {
    // Insert file path replacing @query
    final text = inputController.text;
    final cursorPos = inputController.selection.baseOffset;
    if (_atPosition < 0 || _atPosition >= text.length) {
      _dismissFilePicker();
      return;
    }

    final before = text.substring(0, _atPosition);
    final after = cursorPos < text.length ? text.substring(cursorPos) : '';
    final insertion = '@${entry.path} ';
    final newText = '$before$insertion$after';
    final newCursor = before.length + insertion.length;

    inputController.value = TextEditingValue(
      text: newText,
      selection: TextSelection.collapsed(offset: newCursor),
    );
    _dismissFilePicker();
  }

  void _dismissFilePicker() {
    showFilePicker.value = false;
    filePickerEntries.clear();
    filePickerLoading.value = false;
    isFileSearchMode.value = false;
    _atPosition = -1;
    _browsePath = '';
    _lastMentionQuery = '';
    _searchDebounce?.cancel();
  }

  Future<void> sendMessage(String text) async {
    if (!canPrompt) {
      AppToast.show(Tx.chatReadOnly.tr);
      return;
    }
    if (showFilePicker.value) _dismissFilePicker();

    final trimmed = text.trim();
    final hasImages = pendingImages.isNotEmpty;
    final files = pendingFiles.toList();
    if (trimmed.isEmpty && !hasImages && files.isEmpty) return;

    var paths = <String>[];
    if (files.isNotEmpty) {
      _cancelUpload = false;
      uploadProgress.value = 0;
      try {
        paths = await uploadAttachments(
          files: files,
          sessionId: sessionId,
          send: (params) => _wsRepo.uploadChunk(machineId, params),
          cancelled: () => isClosed || _cancelUpload,
          onProgress: (value) {
            if (!isClosed) uploadProgress.value = value;
          },
        );
      } catch (_) {
        if (!isClosed && !_cancelUpload) AppToast.show(Tx.chatFileFailed.tr);
        return;
      } finally {
        uploadProgress.value = null;
      }
      if (isClosed || _cancelUpload || !canPrompt) return;
    }

    final busy =
        sessionStatus.value == SessionStatus.running ||
        sessionStatus.value == SessionStatus.waitingApproval;
    final interrupt = Get.find<PromptDeliveryPreference>().interrupt.value;
    inputController.clear();

    // Snapshot pending images and clear state
    final imagesToSend = List<XFile>.from(pendingImages);
    final previewsToSend = List<Uint8List>.from(pendingPreviews);
    final mimeTypesToSend = List<String>.from(pendingMimeTypes);
    pendingImages.clear();
    pendingFiles.clear();
    pendingPreviews.clear();
    pendingMimeTypes.clear();

    // Build optimistic message parts
    final parts = <MessagePart>[];
    for (final file in files) {
      parts.add(MessagePart(type: PartType.text, text: '📎 ${file.name}\n'));
    }
    for (var i = 0; i < previewsToSend.length; i++) {
      parts.add(
        MessagePart(
          type: PartType.media,
          media: MediaPart(
            base64: base64Encode(previewsToSend[i]),
            mimeType: mimeTypesToSend[i],
          ),
        ),
      );
    }
    if (trimmed.isNotEmpty) {
      parts.add(MessagePart(type: PartType.text, text: trimmed));
    }

    final userMsg = Message(
      id: 'local-${DateTime.now().microsecondsSinceEpoch}',
      sessionId: sessionId,
      role: MessageRole.user,
      parts: parts,
      createdAt: DateTime.now(),
    );
    _localPrompts.submit(chatState, userMsg, busy: busy, interrupt: interrupt);
    if (_localPrompts.activeId == userMsg.id) {
      _refreshMessages();
      _setFollowBottom(false);
      _scrollToBottom();
    }
    isPromptPending.value = true;

    // Build content blocks for the RPC
    final content = <PromptContentBlock>[];
    for (final path in paths) {
      content.add(PromptContentBlock.text('Attached file: "$path"\n'));
    }
    for (var i = 0; i < previewsToSend.length; i++) {
      content.add(
        PromptContentBlock.imageBase64(
          mimeType: mimeTypesToSend[i],
          data: base64Encode(previewsToSend[i]),
        ),
      );
    }
    if (trimmed.isNotEmpty) {
      content.add(PromptContentBlock.text(trimmed));
    }

    // Await ACK from daemon — prompt runs asynchronously on daemon side,
    // so this returns quickly. Failure means daemon rejected the request.
    try {
      await _wsRepo.promptSession(
        machineId: machineId,
        sessionId: sessionId,
        content: content,
        interrupt: interrupt,
      );
      if (busy && !isClosed) {
        isPromptPending.value = false;
        AppToast.show(interrupt ? Tx.chatInterrupt.tr : Tx.chatQueue.tr);
      }
      unawaited(_reconcileSessionTruthAfterAck());
    } catch (e) {
      debugPrint('Prompt rejected: $e');
      if (!isClosed) AppToast.show(Tx.chatSendFailed.tr);
      isPromptPending.value = false;
      _localPrompts.reject(chatState, userMsg.id);
      _refreshMessages();
      pendingImages.assignAll(imagesToSend);
      pendingFiles.assignAll(files);
      pendingPreviews.assignAll(previewsToSend);
      pendingMimeTypes.assignAll(mimeTypesToSend);
      inputController.text = text;
      inputController.selection = TextSelection.collapsed(
        offset: inputController.text.length,
      );
    }
  }

  static String _mimeType(String filename) {
    final ext = filename.split('.').last.toLowerCase();
    switch (ext) {
      case 'png':
        return 'image/png';
      case 'gif':
        return 'image/gif';
      case 'webp':
        return 'image/webp';
      case 'heic':
        return 'image/heic';
      default:
        return 'image/jpeg';
    }
  }

  Future<bool> answerQuestions(String text) async {
    if (!canReplyApprovals) return false;
    try {
      await _wsRepo.promptSession(
        machineId: machineId,
        sessionId: sessionId,
        content: [PromptContentBlock.text(text)],
        answeringQuestion: true,
      );
      return true;
    } catch (_) {
      AppToast.show(Tx.commonError.tr);
      return false;
    }
  }

  Future<bool> replyApproval(String requestId, String optionId) async {
    if (!canReplyApprovals) return false;
    try {
      await _wsRepo.replyApproval(
        machineId: machineId,
        sessionId: sessionId,
        requestId: requestId,
        optionId: optionId,
      );
      unawaited(_reconcileSessionTruthAfterAck());
      return true;
    } catch (_) {
      AppToast.show(Tx.commonError.tr);
      return false;
    }
  }

  Future<void> cancelSession() async {
    if (!canCancelRun) return;
    isCancelingRun.value = true;
    try {
      await _wsRepo.cancelSession(machineId: machineId, sessionId: sessionId);
      unawaited(_reconcileSessionTruthAfterAck());
      unawaited(_clearCancelPendingAfterTimeout());
    } catch (e) {
      debugPrint('Failed to cancel session: $e');
      isCancelingRun.value = false;
    }
  }

  Future<bool> prepareForClose() async {
    _cacheWriteDebounce?.cancel();
    _cacheWriteDebounce = null;
    // Never wait for an incomplete rebuild or a database write to pop.
    if (_isRebuilding) {
      _recoveryEpoch++;
      return true;
    }
    unawaited(
      _flushVisibleSnapshot(
        promoteReady: _shouldPromoteCache,
        force: true,
      ).catchError((Object error) {
        debugPrint('[ChatCache] close snapshot failed: $error');
      }),
    );
    return true;
  }

  @override
  void onClose() {
    _recoveryEpoch++;
    _configDebounce?.cancel();
    _cacheWriteDebounce?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _eventRepo.markNotViewing(sessionId);
    _eventSub?.cancel();
    _sessionMetaSub?.cancel();
    _recoverySub?.cancel();
    _transportStateWorker?.dispose();
    _searchDebounce?.cancel();
    _focusTimeout?.cancel();
    notificationFocus.value?.dispose();
    scrollController.dispose();
    inputController.removeListener(_detectMention);
    inputController.dispose();
    _voiceRecorder?.dispose();
    super.onClose();
  }
}
