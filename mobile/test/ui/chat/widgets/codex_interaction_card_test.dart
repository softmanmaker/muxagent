import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:muxagent/domain/approval.dart';
import 'package:muxagent/ui/chat/widgets/codex_interaction_card.dart';
import '../../../support/localization_test_utils.dart';

void main() {
  setUp(registerTestTranslations);
  Widget page(Widget card) => localizedTestApp(
    child: Scaffold(body: SingleChildScrollView(child: card)),
  );
  testWidgets('async questions preserve item IDs, choices and free text', (
    tester,
  ) async {
    String? reply;
    await tester.pumpWidget(
      page(
        CodexInteractionCard(
          itemId: 'call_1',
          enabled: true,
          questionJson: jsonEncode([
            {
              'title': 'Choose',
              'options': ['A', 'B'],
            },
            {'title': 'Explain'},
          ]),
          submit: (value) async {
            reply = value;
            return true;
          },
        ),
      ),
    );
    await tester.tap(find.text('B'));
    await tester.pump();
    await tester.enterText(find.byType(TextFormField).last, '说明');
    await tester.pump();
    await tester.ensureVisible(find.byType(FilledButton));
    await tester.tap(find.byType(FilledButton));
    await tester.pump();
    final values = questionReplies(reply);
    expect(values.map((e) => e['answer']), ['B', '说明']);
    expect(
      values.last['questionItemId'],
      '["request_user_input_async","call_1",1]',
    );
    expect(find.byType(FilledButton), findsNothing);
  });
  testWidgets('MCP forms send typed fields', (tester) async {
    String? reply;
    await tester.pumpWidget(
      page(
        CodexInteractionCard(
          enabled: true,
          approval: ApprovalRequest(
            id: 'req',
            sessionId: 'thread',
            title: 'Survey',
            kind: 'form',
            createdAt: DateTime.now(),
            options: [],
            interaction: {
              'requestedSchema': {
                'required': ['n'],
                'properties': {
                  'n': {'type': 'integer'},
                  'flag': {'type': 'boolean'},
                },
              },
            },
          ),
          submit: (value) async {
            reply = value;
            return true;
          },
        ),
      ),
    );
    await tester.enterText(find.byType(TextFormField), '7');
    await tester.tap(find.byType(Switch));
    await tester.pump();
    await tester.tap(find.byType(FilledButton));
    await tester.pump();
    expect(jsonDecode(reply!.substring(6)), {'n': 7, 'flag': true});
  });
  testWidgets('verification stays on desktop', (tester) async {
    await tester.pumpWidget(
      page(
        CodexInteractionCard(
          enabled: true,
          approval: ApprovalRequest(
            id: 'req',
            sessionId: 'thread',
            title: 'Verify',
            kind: 'deviceVerification',
            createdAt: DateTime.now(),
            options: [],
          ),
          submit: (_) async => false,
        ),
      ),
    );
    expect(find.text('Complete this request on your computer'), findsOneWidget);
    expect(find.byType(FilledButton), findsNothing);
  });
}
