import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:muxagent/data/services/ws/direct_frames.dart';

void main() {
  test(
    'reassembles consecutive large direct envelopes across UTF-8 boundaries',
    () {
      final reader = DirectReader();
      for (final size in [16380, 200000]) {
        final raw = 'abc' + ('消息😀' * size);
        final frames = fragmentEnvelope(utf8.encode(raw)).toList();
        expect(frames.length, greaterThan(1));
        for (final frame in frames.take(frames.length - 1)) {
          expect(frame.length, frameLimit);
          expect(reader.add(frame), isNull);
        }
        expect(reader.add(frames.last), raw);
        expect(reader.incomplete, isFalse);
      }
    },
  );

  test('rejects invalid or excessive direct data', () {
    final reader = DirectReader();
    expect(() => reader.add(Uint8List.fromList([2, 1])), throwsFormatException);
    expect(() => reader.add(Uint8List(frameLimit + 1)), throwsFormatException);
    expect(
      () => fragmentEnvelope(Uint8List(messageLimit + 1)).toList(),
      throwsFormatException,
    );
  });
}
