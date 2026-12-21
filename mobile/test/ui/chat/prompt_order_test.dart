import 'package:flutter_test/flutter_test.dart';
import 'package:muxagent/domain/enums.dart';
import 'package:muxagent/domain/event.dart';
import 'package:muxagent/domain/message.dart';
import 'package:muxagent/ui/chat/chat_state.dart';

void main() {
  Message prompt(String id) => Message(
    id: id,
    sessionId: 's',
    role: MessageRole.user,
    parts: [MessagePart(type: PartType.text, text: id)],
    createdAt: DateTime.utc(2026),
  );

  AgentEvent event(EventType type, int seq) => AgentEvent(
    type: type,
    seq: seq,
    sessionId: 's',
    machineId: 'pc',
    at: DateTime.utc(2026),
  );

  test('each queued prompt follows the preceding summary', () {
    final state = ChatState(sessionId: 's');
    final queue = LocalPromptQueue([]);
    queue.submit(state, prompt('local-1'), busy: false, interrupt: false);
    queue.submit(state, prompt('local-2'), busy: true, interrupt: false);
    queue.submit(state, prompt('local-3'), busy: true, interrupt: false);
    expect(state.messageOrder, ['local-1']);
    expect(queue.afterEvent(state, event(EventType.runFinished, 0)), isFalse);
    expect(queue.afterEvent(state, event(EventType.sessionStatus, 1)), isFalse);
    for (var i = 1; i <= 2; i++) {
      state.applyDelta(
        MessagePartEvent(
          messageId: 'summary-$i',
          partId: 'part-$i',
          role: MessageRole.agent,
          delta: 'done',
        ),
      );
      expect(
        queue.afterEvent(state, event(EventType.runFinished, i + 1)),
        isTrue,
      );
    }
    expect(state.messageOrder, [
      'local-1',
      'summary-1',
      'local-2',
      'summary-2',
      'local-3',
    ]);
    expect(queue.waiting, isEmpty);
    expect(
      state.adoptLocalOptimisticUserMessage('user-3', localId: queue.activeId),
      isTrue,
    );
    expect(state.messageOrder.first, 'local-1');
    expect(state.messageOrder.last, 'user-3');
  });

  test('interrupt jumps ahead and rejected input never enters history', () {
    final state = ChatState(sessionId: 's');
    final queue = LocalPromptQueue([]);
    queue.submit(state, prompt('queued'), busy: true, interrupt: false);
    queue.submit(state, prompt('rejected'), busy: true, interrupt: false);
    queue.reject(state, 'rejected');
    queue.submit(state, prompt('interrupt'), busy: true, interrupt: true);
    queue.afterEvent(state, event(EventType.runFinished, 1));
    expect(state.messageOrder, ['interrupt']);
    queue.afterEvent(state, event(EventType.runFailed, 2));
    expect(state.messageOrder, ['interrupt', 'queued']);
  });
}
