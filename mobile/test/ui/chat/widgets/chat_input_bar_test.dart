import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:muxagent/domain/enums.dart';
import 'package:muxagent/ui/chat/widgets/chat_input_bar.dart';

import '../../../support/localization_test_utils.dart';

void main() {
  setUp(registerTestTranslations);

  testWidgets('chat input uses newline action instead of send', (tester) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      localizedTestApp(
        child: Scaffold(
          body: ChatInputBar(
            controller: controller,
            sessionStatus: SessionStatus.idle,
            onSend: () {},
            onCancel: () {},
            onAttach: () {},
            imagePreviews: const [],
            onRemoveImage: (_) {},
          ),
        ),
      ),
    );

    final textField = tester.widget<TextField>(find.byType(TextField));

    expect(textField.keyboardType, TextInputType.multiline);
    expect(textField.textInputAction, TextInputAction.newline);
    expect(textField.onSubmitted, isNull);
  });
  testWidgets('running turn allows typing and selecting interrupt', (
    tester,
  ) async {
    final input = TextEditingController();
    addTearDown(input.dispose);
    bool? interrupt;
    await tester.pumpWidget(
      localizedTestApp(
        child: Scaffold(
          body: ChatInputBar(
            controller: input,
            sessionStatus: SessionStatus.running,
            onInterruptChanged: (value) => interrupt = value,
            onSend: () {},
            onCancel: () {},
            onAttach: () {},
            imagePreviews: const [],
            onRemoveImage: (_) {},
          ),
        ),
      ),
    );
    await tester.enterText(find.byType(TextField), 'next');
    expect(input.text, 'next');
    expect(find.byIcon(Icons.stop_rounded), findsOneWidget);
    expect(find.byType(ChoiceChip), findsNWidgets(2));
    await tester.tap(find.byType(ChoiceChip).last);
    expect(interrupt, isTrue);
  });
}
