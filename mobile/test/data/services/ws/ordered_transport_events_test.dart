import 'package:flutter_test/flutter_test.dart';
import 'package:muxagent/data/services/ws/ordered_transport_events.dart';

void main() {
  test('delivers interleaved transport events in order once', () {
    final delivered = <String>[];
    final stream = OrderedTransportEvents<String>(
      deliver: delivered.add,
      onGap: () => fail('no gap expected'),
    );
    addTearDown(stream.close);

    stream.add('legacy-id', 'legacy');
    stream.add('webrtc-event-2', 'relay');
    expect(delivered, ['legacy']);
    stream.add('webrtc-event-1', 'direct');
    stream.add('webrtc-event-2', 'duplicate');
    expect(delivered, ['legacy', 'direct', 'relay']);
  });

  testWidgets('requests recovery before skipping an event', (tester) async {
    final delivered = <String>[];
    var gaps = 0;
    final stream = OrderedTransportEvents<String>(
      deliver: delivered.add,
      onGap: () => gaps++,
    );
    addTearDown(stream.close);

    stream.add('webrtc-event-2', 'later');
    await tester.pump(const Duration(seconds: 2));
    stream.add('webrtc-event-1', 'too late');
    expect(gaps, 1);
    expect(delivered, isEmpty);
  });
}
