import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:muxagent/data/repositories/file_upload.dart';

void main() {
  late File file;

  setUp(() async {
    final dir = await Directory.systemTemp.createTemp();
    file = File('${dir.path}/sample.bin');
    await file.writeAsBytes([0, 255, 42]);
    addTearDown(() => dir.delete(recursive: true));
  });

  test(
    'returns a reference only after the final byte is acknowledged',
    () async {
      final progress = <double>[];
      final paths = await uploadAttachments(
        files: [LocalAttachment(file, 'sample.bin', 3)],
        sessionId: 'session',
        cancelled: () => false,
        onProgress: progress.add,
        send: (chunk) async {
          expect(chunk['sessionId'], 'session');
          expect(chunk['offset'], 0);
          expect(chunk['total'], 3);
          expect(base64Decode(chunk['data'] as String), [0, 255, 42]);
          return {'id': 'one', 'offset': 3, 'path': '/tmp/sample.bin'};
        },
      );
      expect(paths, ['/tmp/sample.bin']);
      expect(progress, [1.0]);
    },
  );

  test('rejects an incomplete acknowledgement', () async {
    await expectLater(
      uploadAttachments(
        files: [LocalAttachment(file, 'sample.bin', 3)],
        sessionId: 'session',
        cancelled: () => false,
        onProgress: (_) => fail('invalid progress'),
        send: (_) async => {'id': 'one', 'offset': 2, 'path': '/tmp/partial'},
      ),
      throwsStateError,
    );
  });

  test('cancel after the first chunk releases the upload', () async {
    const size = 512 * 1024 + 1;
    await file.writeAsBytes(List.filled(size, 1));
    var cancelled = false;
    final requests = <Map<String, dynamic>>[];
    await expectLater(
      uploadAttachments(
        files: [LocalAttachment(file, 'sample.bin', size)],
        sessionId: 'session',
        cancelled: () => cancelled,
        onProgress: (_) => cancelled = true,
        send: (chunk) async {
          requests.add(chunk);
          return {'id': 'one', 'offset': size - 1};
        },
      ),
      throwsStateError,
    );
    expect(requests.last, {
      'sessionId': 'session',
      'id': 'one',
      'cancel': true,
    });
  });
}
