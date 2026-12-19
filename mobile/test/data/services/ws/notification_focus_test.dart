import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:muxagent/data/services/push/notification_inbox.dart';
import 'package:muxagent/data/services/ws/event_envelope_parser.dart';
import 'package:muxagent/data/services/ws/models/ws_models.dart';
import 'package:muxagent/domain/enums.dart';
import 'package:muxagent/domain/message.dart';
import 'package:muxagent/ui/chat/notification_focus.dart';

void main() {
  final event = EventEnvelopeParser.parseCommitted(
    WsEvent(
      type: 'event',
      payload: {
        'type': 'run.finished',
        'sessionId': 's',
        'machineId': 'pc',
        'seq': 10,
        'at': '2026-03-14T04:10:00.000Z',
        'notificationId': '30ea1eca-36b8-4e77-9c9e-17baf39f8906',
        'notificationAnchor': {'messageId': 'reply', 'textSuffix': 'done'},
        'runFinished': {
          'app': {'stopReason': 'end_turn'},
        },
      },
    ),
  );
  final target = NotificationTarget(event);
  Message reply(String id, String text) => Message(
    id: id,
    sessionId: 's',
    role: MessageRole.agent,
    parts: [MessagePart(type: PartType.text, text: text)],
    createdAt: event.at,
  );
  test(
    'completion matches its own reply even with newer messages, avoids ambiguous restored IDs',
    () {
      final focus = NotificationFocus(target, () {});
      expect(
        focus.match([reply('reply', 'done'), reply('new', 'done')]),
        'reply',
      );
      expect(
        focus.match([reply('restored', 'all done'), reply('new', 'later')]),
        'restored',
      );
      expect(focus.match([reply('one', 'done'), reply('two', 'done')]), isNull);
    },
  );
  testWidgets('reveals a previously unbuilt row in a long reversed chat', (
    tester,
  ) async {
    final scroll = ScrollController();
    var located = false;
    final focus = NotificationFocus(target, () {
      located = true;
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            focus.reveal(scroll, 162);
            return ListView.builder(
              controller: scroll,
              reverse: true,
              itemCount: 200,
              itemBuilder: (context, i) {
                final row = SizedBox(
                  height: 70.0 + (i % 4) * 12,
                  child: Text('row $i'),
                );
                return focus.track(i, i == 162 ? focus.highlight(row) : row);
              },
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(located, isTrue);
    expect(find.text('row 162').hitTestable(), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    focus.dispose();
    scroll.dispose();
  });
}
