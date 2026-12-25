import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:muxagent/ui/chat/widgets/chat_timeline.dart';

void main() {
  late TimelineController controller;
  setUp(() => controller = TimelineController());
  tearDown(() => controller.dispose());

  Widget chat({int count = 80, double tail = 120}) => MaterialApp(
    home: Scaffold(
      body: ChatTimeline(
        controller: controller,
        onMetricsChanged: () {},
        rows: List.generate(
          count,
          (i) => SizedBox(
            height: i == count - 1 ? tail : 80.0 + i % 5 * 20,
            child: Text('row $i'),
          ),
        ),
        turns: [
          for (var i = 0; i < count; i += 2) ChatTurn(i, () => 'prompt $i'),
        ],
      ),
    ),
  );

  testWidgets('follow only at tail, even when reading within 100px of it', (
    tester,
  ) async {
    await tester.pumpWidget(chat());
    await tester.pumpAndSettle();
    expect(controller.position.extentAfter, 0);
    await tester.pumpWidget(chat(tail: 1000));
    await tester.pumpAndSettle();
    expect(controller.position.extentAfter, 0);
    controller.jumpTo(controller.offset - 60);
    await tester.pumpAndSettle();
    final y = tester.getTopLeft(find.text('row 79')).dy;
    await tester.pumpWidget(chat(tail: 1200));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(find.text('row 79')).dy, y);
    controller.jumpTo(controller.offset - 1500);
    await tester.pumpAndSettle();
    final anchor = find.byType(Text).hitTestable().first;
    final text = tester.widget<Text>(anchor).data!;
    final top = tester.getTopLeft(anchor).dy;
    await tester.pumpWidget(chat(count: 84));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(find.text(text)).dy, top);
    controller.jumpTo(controller.position.maxScrollExtent);
    await tester.pumpAndSettle();
    await tester.pumpWidget(chat(count: 86));
    await tester.pumpAndSettle();
    expect(controller.position.extentAfter, 0);
  });

  testWidgets(
    'drag previews the prompt, seeks an unbuilt turn and tracks scrolling',
    (tester) async {
      await tester.pumpWidget(chat(count: 82));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('turn-handle')));
      await tester.pumpAndSettle();
      final thumb = find.byKey(const ValueKey('turn-thumb'));
      expect(tester.getCenter(thumb).dy, 560);
      expect(find.text('row 40'), findsNothing);
      final drag = await tester.startGesture(tester.getCenter(thumb));
      await drag.moveTo(const Offset(790, 300));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 4));
      expect(find.text('prompt 40'), findsOneWidget);
      await drag.up();
      await tester.pumpAndSettle();
      expect(find.text('prompt 40'), findsNothing);
      expect(tester.getTopLeft(find.text('row 40')).dy, closeTo(0, 1));
      expect(tester.getCenter(thumb).dy, 300);
      await tester.drag(find.byType(CustomScrollView), const Offset(0, 400));
      await tester.pumpAndSettle();
      expect(tester.getCenter(thumb).dy, lessThan(300));
      controller.scrollToTail();
      await tester.pumpAndSettle();
      expect(controller.position.extentAfter, 0);
      expect(find.text('row 81').hitTestable(), findsOneWidget);
      expect(tester.getCenter(thumb).dy, 560);
    },
  );

  testWidgets(
    'rail overlays the list and only rail interaction renews its timeout',
    (tester) async {
      await tester.pumpWidget(chat());
      await tester.pumpAndSettle();
      final handle = find.byKey(const ValueKey('turn-handle'));
      final rail = find.byKey(const ValueKey('turn-rail'));
      final row = find.text('row 79');
      final bounds = tester.getRect(row);
      expect(rail.hitTestable(), findsNothing);
      expect(tester.getCenter(handle).dy, 560);
      await tester.tap(handle);
      await tester.pumpAndSettle();
      expect(rail.hitTestable(), findsOneWidget);
      expect(tester.getRect(row), bounds);
      await tester.pump(const Duration(seconds: 2));
      await tester.tapAt(const Offset(790, 300));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 1));
      expect(rail.hitTestable(), findsOneWidget);
      controller.jumpTo(controller.offset - 400);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(rail.hitTestable(), findsNothing);
      expect(tester.getCenter(handle).dy, lessThan(300));
      controller.scrollToTail();
      await tester.pumpAndSettle();
      expect(tester.getCenter(handle).dy, 560);
    },
  );

  testWidgets(
    'short sessions remain bottom aligned without empty scroll range',
    (tester) async {
      await tester.pumpWidget(chat(count: 2));
      await tester.pumpAndSettle();
      expect(controller.position.extentBefore, 0);
      expect(controller.position.extentAfter, 0);
      expect(tester.getBottomLeft(find.text('row 1')).dy, 584);
    },
  );
}
