import 'package:flutter_test/flutter_test.dart';
import 'package:muxagent/data/services/push/notification_inbox.dart';
import 'package:muxagent/domain/event.dart';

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
}
