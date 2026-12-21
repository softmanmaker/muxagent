import 'package:flutter_test/flutter_test.dart';
import 'package:muxagent/data/services/push/notification_inbox.dart';
import 'package:muxagent/domain/event.dart';
import 'package:muxagent/domain/enums.dart';
import 'package:muxagent/domain/approval.dart';

void main() {
  final nonce = 'a' * 32;
  final encrypted = 'b' * 72;
  final data = {'machine_id': 'pc', 'nonce': nonce, 'encrypted_id': encrypted};
  final event = AgentEvent(
    machineId: 'pc',
    sessionId: 'chat',
    seq: 42,
    at: DateTime.now(),
    notificationId: '30ea1eca-36b8-4e77-9c9e-17baf39f8906',
    notificationRef: '$nonce.$encrypted',
  );
  late NotificationInbox inbox;
  late List<String> receipts;
  late List<String> syncs;
  late bool foreground;
  setUp(() {
    foreground = true;
    receipts = [];
    syncs = [];
    inbox = NotificationInbox(
      isForeground: () => foreground,
      recover: (machine) async {
        syncs.add(machine);
      },
      acknowledge: (machine, id) async {
        receipts.add(id);
      },
    );
  });
  test('a verification alerts once and desktop resolution dismisses it', () {
    final actions = <String>[];
    inbox.onVerification = (e) => actions.add(e.approval!.id);
    inbox.onResolved = (machine, id) => actions.add('cancel:$id');
    final approval = ApprovalRequest(
      id: 'verify',
      sessionId: 'chat',
      title: 'Verify',
      kind: 'deviceVerification',
      options: [],
      createdAt: DateTime.now(),
    );
    final request = AgentEvent(
      machineId: 'pc',
      sessionId: 'chat',
      type: EventType.approvalRequested,
      approval: approval,
      at: DateTime.now(),
      notificationId: event.notificationId,
      notificationRef: event.notificationRef,
    );
    inbox.applied(request);
    inbox.applied(request);
    inbox.applied(
      AgentEvent(
        machineId: 'pc',
        sessionId: 'chat',
        type: EventType.approvalReplied,
        approval: approval,
        at: DateTime.now(),
      ),
    );
    expect(actions, ['verify', 'cancel:verify']);
    expect(inbox.lookup('pc', event.notificationRef!)?.approvalId, 'verify');
  });
  testWidgets('push arrives first, live event cancels recovery', (
    tester,
  ) async {
    inbox.push(data);
    await tester.pump(const Duration(milliseconds: 500));
    expect(receipts, isEmpty);
    inbox.applied(event);
    await tester.pump(const Duration(seconds: 3));
    expect(syncs, isEmpty);
    expect(receipts, [event.notificationId]);
    expect(inbox.lookup('pc', event.notificationRef!)?.seq, 42);
    expect(inbox.lookup('other', event.notificationRef!), isNull);
  });
  testWidgets(
    'direct received first, duplicate push and replay do not reapply',
    (tester) async {
      inbox.applied(event);
      inbox.push(data);
      inbox.applied(event);
      await tester.pump(const Duration(seconds: 3));
      expect(receipts, [event.notificationId]);
      expect(syncs, isEmpty);
    },
  );
  testWidgets('suspended phone misses direct event and recovers once on push', (
    tester,
  ) async {
    inbox.push(data);
    inbox.push(data);
    await tester.pump(const Duration(seconds: 3));
    expect(syncs, ['pc']);
    expect(receipts, isEmpty);
    inbox.applied(event);
    expect(inbox.lookup('pc', event.notificationRef!)?.sessionId, 'chat');
  });
  test('background processing does not suppress the system notification', () {
    foreground = false;
    inbox.applied(event);
    expect(receipts, isEmpty);
  });

  testWidgets('cold tap waits for home and matching committed event', (
    tester,
  ) async {
    final opened = <NotificationTarget>[];
    inbox.open(data);
    expect(syncs, isEmpty);
    inbox.attach(opened.add, failUnavailable);
    expect(syncs, ['pc']);
    inbox.applied(
      AgentEvent(
        machineId: 'other',
        at: event.at,
        notificationId: event.notificationId,
        notificationRef: event.notificationRef,
        sessionId: 'chat',
        seq: 42,
      ),
    );
    expect(opened, isEmpty);
    inbox.applied(event);
    inbox.applied(event);
    await tester.pump();
    expect(opened.single.sessionId, 'chat');
  });

  test(
    'receiving a push alone does not navigate, tapping an applied event does',
    () {
      final opened = <NotificationTarget>[];
      inbox.attach(opened.add, failUnavailable);
      inbox.applied(event);
      inbox.push(data);
      expect(opened, isEmpty);
      inbox.open(data);
      expect(opened.single.id, event.notificationId);
      expect(syncs, isEmpty);
    },
  );

  testWidgets(
    'tap behind the cursor resolves without acknowledging or reapplying',
    (tester) async {
      final opened = <NotificationTarget>[];
      final fresh = NotificationInbox(
        isForeground: () => true,
        recover: (_) async {},
        acknowledge: (_, id) async {
          receipts.add(id);
        },
        resolve: (machine, ref) async => event,
      );
      fresh.attach(opened.add, failUnavailable);
      fresh.open(data);
      await tester.pump();
      expect(opened.single.seq, 42);
      expect(receipts, isEmpty);
      expect(fresh.lookup('pc', event.notificationRef!), isNull);
    },
  );

  testWidgets(
    'new tap supersedes old intent even if stale lookup finishes later',
    (tester) async {
      final opened = <NotificationTarget>[];
      final fresh = NotificationInbox(
        isForeground: () => true,
        recover: (_) async {},
        acknowledge: (_, id) async {},
        resolve: (machine, ref) async => event,
      );
      fresh.attach(opened.add, failUnavailable);
      fresh.open(data);
      final next = 'c' * 72;
      fresh.open({...data, 'encrypted_id': next});
      await tester.pump();
      expect(opened, isEmpty);
      fresh.applied(
        AgentEvent(
          machineId: 'pc',
          sessionId: 'next',
          seq: 43,
          notificationId: event.notificationId,
          notificationRef: '$nonce.$next',
          at: event.at,
        ),
      );
      await tester.pump(const Duration(seconds: 4));
      expect(opened.single.sessionId, 'next');
    },
  );
}

void failUnavailable() => fail('unexpected timeout');
