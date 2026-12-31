import '../../domain/approval.dart';
import '../../domain/enums.dart';
import '../../domain/event.dart';
import '../../domain/message.dart';
import '../../domain/plan_entry.dart';
import '../../domain/run_diff_summary.dart';
import '../../domain/tool_activity.dart';
import '../../utils/diff_utils.dart';

// The daemon acknowledges enqueueing before the preceding response ends.
// Keep waiting input out of the transcript and its persisted snapshot.
class LocalPromptQueue {
  final List<Message> waiting;
  String? activeId;

  LocalPromptQueue(this.waiting);

  void submit(
    ChatState target,
    Message message, {
    required bool busy,
    required bool steer,
  }) {
    if (busy && steer) {
      // An in-turn instruction has no new run or separate completion.
      target.finalizeMessage(message);
      return;
    }
    if (busy || waiting.isNotEmpty) {
      waiting.add(message);
      return;
    }
    activeId = message.id;
    target.finalizeMessage(message);
  }

  bool afterEvent(ChatState target, AgentEvent event) {
    // Scoped history uses seq=0. Historical turns cannot release new input.
    if (event.seq <= 0 ||
        (event.type != EventType.runFinished &&
            event.type != EventType.runFailed)) {
      return false;
    }
    activeId = null;
    if (waiting.isEmpty) return false;
    final next = waiting.removeAt(0);
    activeId = next.id;
    target.finalizeMessage(next);
    return true;
  }

  void reject(ChatState target, String id) {
    waiting.removeWhere((message) => message.id == id);
    if (activeId == id) activeId = null;
    target.messages.remove(id);
    target.messageOrder.remove(id);
  }
}

class ChatState {
  final String sessionId;
  final messages = <String, Message>{};
  final messageOrder = <String>[];
  final tools = <String, ToolActivity>{};
  final approvals = <String, ApprovalRequest>{};
  var planEntries = <PlanEntry>[];
  final _pendingParts = <(String, String), int>{};

  final _diffSummaryCache = <String, RunDiffSummary?>{};

  ChatState({required this.sessionId});

  void applyDelta(MessagePartEvent delta) {
    if (delta.messageId.isEmpty || delta.role == null) {
      return;
    }

    final messageId = delta.messageId;
    final partId = delta.partId.isEmpty
        ? 'part-${DateTime.now().microsecondsSinceEpoch}'
        : delta.partId;

    // Get or create message
    var msg = messages[messageId];
    if (msg == null) {
      msg = Message(
        id: messageId,
        sessionId: sessionId,
        role: delta.role!,
        parts: [],
        createdAt: DateTime.now(),
      );
      messages[messageId] = msg;
      messageOrder.add(messageId);
    }

    // Find or create part
    final key = (messageId, partId);
    final partIndex = _pendingParts[key];
    if (partIndex == null) {
      // New part
      final part = MessagePart(
        partId: partId,
        type: PartType.fromValue(
          delta.partType.isEmpty ? 'text' : delta.partType,
        ),
        text: delta.fullText.isNotEmpty ? delta.fullText : delta.delta,
      );
      msg.parts.add(part);
      _pendingParts[key] = msg.parts.length - 1;
    } else {
      // Update existing part
      final part = msg.parts[partIndex];
      if (delta.fullText.isNotEmpty) {
        part.text = delta.fullText;
      } else {
        part.text = (part.text ?? '') + delta.delta;
      }
    }
  }

  void finalizeMessage(Message msg) {
    if (messages.containsKey(msg.id)) {
      _pendingParts.removeWhere((key, _) => key.$1 == msg.id);
    } else {
      messageOrder.add(msg.id);
    }
    messages[msg.id] = msg;
    // A cached response may resume streaming after the chat is reopened.
    for (var i = 0; i < msg.parts.length; i++) {
      final id = msg.parts[i].partId;
      if (id != null && id.isNotEmpty) _pendingParts[(msg.id, id)] = i;
    }
  }

  void applyToolEvent(ToolEvent event) {
    _childrenByParent = null;
    // Update the tool in tools map
    var tool = tools[event.callId];
    if (tool == null) {
      tool = ToolActivity(
        id: event.callId,
        name: event.name,
        kind: event.kind,
        status: event.status,
        title: event.title,
        input: event.input,
        output: event.output,
        error: event.error,
        diffs: event.diffs,
        claudeCode: event.claudeCode,
        locations: event.locations,
      );
      tools[event.callId] = tool;
    } else {
      tool.status = event.status;
      if (event.kind != null) tool.kind = event.kind;
      if (event.output != null) tool.output = event.output;
      if (event.error != null) tool.error = event.error;
      if (event.title != null) tool.title = event.title;
      if (event.input != null) tool.input = event.input;
      if (event.diffs != null) tool.diffs = event.diffs;
      if (event.claudeCode != null) tool.claudeCode = event.claudeCode;
      if (event.locations != null) tool.locations = event.locations;
    }

    // Also update in message parts if present
    final messageId = event.messageId.isEmpty
        ? 'tool-${event.callId}'
        : event.messageId;
    final msg = messages[messageId];
    if (msg != null) {
      // Find or create tool part in message
      bool found = false;
      for (final part in msg.parts) {
        if (part.type == PartType.tool && part.tool?.id == event.callId) {
          part.tool = tool;
          found = true;
          break;
        }
      }
      if (!found) {
        msg.parts.add(MessagePart(type: PartType.tool, tool: tool));
      }
    } else {
      // Create message with tool part
      final newMsg = Message(
        id: messageId,
        sessionId: sessionId,
        role: MessageRole.agent,
        parts: [MessagePart(type: PartType.tool, tool: tool)],
        createdAt: DateTime.now(),
      );
      messages[messageId] = newMsg;
      messageOrder.add(messageId);
    }
  }

  void addApproval(ApprovalRequest req) {
    approvals[req.id] = req;
  }

  void resolveApproval(String id) {
    final approval = approvals[id];
    if (approval != null && approval.kind == 'switch_mode') {
      // Keep plan approvals visible but mark as resolved (hides buttons)
      approval.resolved = true;
    } else {
      approvals.remove(id);
    }
  }

  void updatePlan(List<PlanEntry> entries) {
    planEntries = entries;
  }

  bool adoptLocalOptimisticUserMessage(
    String authoritativeMessageId, {
    String? localId,
  }) {
    if (authoritativeMessageId.isEmpty) {
      return false;
    }

    final optimisticMessageId =
        localId ??
        messageOrder.cast<String?>().firstWhere((messageId) {
          if (messageId == null) {
            return false;
          }
          final message = messages[messageId];
          return message != null &&
              message.role == MessageRole.user &&
              message.id.startsWith('local-');
        }, orElse: () => null);

    if (optimisticMessageId == null) {
      return false;
    }

    final optimisticMessage = messages.remove(optimisticMessageId);
    if (optimisticMessage == null) {
      messageOrder.remove(optimisticMessageId);
      return false;
    }

    final messageIndex = messageOrder.indexOf(optimisticMessageId);
    if (messageIndex >= 0) {
      messageOrder[messageIndex] = authoritativeMessageId;
    }

    _diffSummaryCache.remove(optimisticMessageId);
    _pendingParts.removeWhere((key, _) => key.$1 == optimisticMessageId);

    // Keep optimistic non-text parts like local image attachments. The daemon
    // replay only streams authoritative text deltas, so dropping these parts
    // makes image prompts blink or disappear as soon as the reply starts.
    final preservedParts = optimisticMessage.parts
        .where((part) => part.type != PartType.text)
        .map(
          (part) => MessagePart(
            type: part.type,
            text: part.text,
            media: part.media,
            tool: part.tool,
          ),
        )
        .toList();

    messages[authoritativeMessageId] = Message(
      id: authoritativeMessageId,
      sessionId: optimisticMessage.sessionId,
      role: optimisticMessage.role,
      parts: preservedParts,
      createdAt: optimisticMessage.createdAt,
    );
    return true;
  }

  void reset() {
    messages.clear();
    messageOrder.clear();
    tools.clear();
    _childrenByParent = null;
    approvals.clear();
    planEntries = [];
    _pendingParts.clear();
    _diffSummaryCache.clear();
  }

  void replaceWith(ChatState other) {
    reset();
    messages.addAll(other.messages);
    // Late deltas for a replayed part must continue that part.
    _pendingParts.addAll(other._pendingParts);
    messageOrder.addAll(other.messageOrder);
    tools.addAll(other.tools);
    approvals.addAll(other.approvals);
    planEntries = List<PlanEntry>.from(other.planEntries);
  }

  Map<String, List<ToolActivity>>? _childrenByParent;

  List<ToolActivity> childToolsOf(String parentToolId) {
    // Building a long transcript asks for children of every tool.
    // Index once per batch instead of scanning the entire history per row.
    final index = _childrenByParent ??= _indexChildren();
    return index[parentToolId] ?? const [];
  }

  Map<String, List<ToolActivity>> _indexChildren() {
    final index = <String, List<ToolActivity>>{};
    for (final tool in tools.values) {
      final parent = tool.parentToolCallId;
      if (parent != null) (index[parent] ??= []).add(tool);
    }
    return index;
  }

  /// Computes an aggregate diff summary for the agent run following the user
  /// message identified by [userMessageId]. Returns null if no edit diffs
  /// exist in that run. Results are cached per user message ID.
  RunDiffSummary? runDiffSummaryAfter(String userMessageId, {int? index}) {
    if (_diffSummaryCache.containsKey(userMessageId)) {
      return _diffSummaryCache[userMessageId];
    }

    final startIdx =
        index != null &&
            index >= 0 &&
            index < messageOrder.length &&
            messageOrder[index] == userMessageId
        ? index
        : messageOrder.indexOf(userMessageId);
    if (startIdx < 0) return null;

    // Collect all agent messages until the next user message (or end).
    // Per-file: track first oldText and last newText to aggregate.
    final fileOld = <String, String?>{}; // path → first oldText
    final fileNew = <String, String>{}; // path → last newText

    void collectDiffs(ToolActivity tool) {
      if (tool.effectiveKind != ToolKind.edit || tool.diffs == null) return;
      for (final diff in tool.diffs!) {
        if (!fileOld.containsKey(diff.path)) {
          fileOld[diff.path] = diff.oldText;
        }
        fileNew[diff.path] = diff.newText;
      }
      // Also collect child tool diffs (subagent edits).
      for (final child in childToolsOf(tool.id)) {
        collectDiffs(child);
      }
    }

    for (var i = startIdx + 1; i < messageOrder.length; i++) {
      final msg = messages[messageOrder[i]];
      if (msg == null) continue;
      if (msg.role == MessageRole.user) break;
      for (final part in msg.parts) {
        if (part.type == PartType.tool && part.tool != null) {
          collectDiffs(part.tool!);
        }
      }
    }

    if (fileNew.isEmpty) {
      _diffSummaryCache[userMessageId] = null;
      return null;
    }

    int totalAdd = 0;
    int totalDel = 0;
    final files = <FileDiffStat>[];

    for (final path in fileNew.keys) {
      final oldSrc = fileOld[path] ?? '';
      final newSrc = fileNew[path]!;
      final result = computeLineDiff(oldSrc, newSrc);
      if (result.additions > 0 || result.deletions > 0) {
        files.add(
          FileDiffStat(
            path: path,
            additions: result.additions,
            deletions: result.deletions,
            oldText: oldSrc,
            newText: newSrc,
          ),
        );
        totalAdd += result.additions;
        totalDel += result.deletions;
      }
    }

    if (files.isEmpty) {
      _diffSummaryCache[userMessageId] = null;
      return null;
    }

    final summary = RunDiffSummary(
      files: files,
      totalAdditions: totalAdd,
      totalDeletions: totalDel,
    );
    _diffSummaryCache[userMessageId] = summary;
    return summary;
  }

  List<Message> get orderedMessages {
    return messageOrder
        .where((id) => messages.containsKey(id))
        .map((id) => messages[id]!)
        .toList();
  }
}
