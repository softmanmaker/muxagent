import 'dart:convert';
import 'dart:typed_data';

const frameLimit = 16 * 1024;
const messageLimit = 5 * 1024 * 1024;

// One ordered DataChannel per machine. The flag byte terminates a fragmented
// envelope. Reassemble bytes before decoding to preserve split UTF-8 sequences.
Iterable<Uint8List> fragmentEnvelope(Uint8List data) sync* {
  if (data.length > messageLimit) throw FormatException('Envelope too large');
  for (var i = 0; i < data.length; i += frameLimit - 1) {
    final end = (i + frameLimit - 1).clamp(0, data.length);
    final frame = Uint8List(end - i + 1);
    frame[0] = end == data.length ? 1 : 0;
    frame.setRange(1, frame.length, data, i);
    yield frame;
  }
}

class DirectReader {
  final _buffer = BytesBuilder(copy: false);
  bool get incomplete => _buffer.isNotEmpty;
  String? add(Uint8List data) {
    if (data.length < 2 ||
        data.length > frameLimit ||
        data.first > 1 ||
        _buffer.length + data.length - 1 > messageLimit) {
      _buffer.clear();
      throw FormatException('Invalid direct fragment');
    }
    _buffer.add(Uint8List.sublistView(data, 1));
    if (data.first == 0) return null;
    return utf8.decode(_buffer.takeBytes());
  }
}
