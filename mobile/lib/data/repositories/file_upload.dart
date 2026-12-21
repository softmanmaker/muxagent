import 'dart:convert';
import 'dart:io';

const maxUploadBytes = 50 * 1024 * 1024;

class LocalAttachment {
  const LocalAttachment(this.file, this.name, this.size);

  final File file;
  final String name;
  final int size;
}

typedef UploadSender =
    Future<Map<String, dynamic>> Function(Map<String, dynamic>);

Future<List<String>> uploadAttachments({
  required List<LocalAttachment> files,
  required String sessionId,
  required UploadSender send,
  required bool Function() cancelled,
  required void Function(double) onProgress,
}) async {
  final total = files.fold<int>(0, (n, f) => n + f.size);
  if (total > maxUploadBytes || files.length > 20) {
    throw StateError('Attachment limit exceeded');
  }
  final paths = <String>[];
  var sent = 0;
  final clock = Stopwatch()..start();
  var nextSend = 0;
  for (final file in files) {
    final path = await _uploadAttachment(
      attachment: file,
      sessionId: sessionId,
      cancelled: cancelled,
      onProgress: (n) => onProgress(total == 0 ? 1.0 : (sent + n) / total),
      send: (params) async {
        if (params['cancel'] == true) return send(params);
        // Include base64 and encryption overhead in the 50 MiB/min budget.
        final wait = nextSend - clock.elapsedMilliseconds;
        if (wait > 0) await Future<void>.delayed(Duration(milliseconds: wait));
        if (cancelled()) throw StateError('Upload cancelled');
        final bytes = (params['data'] as String).length;
        nextSend = clock.elapsedMilliseconds + (bytes * 1800 ~/ (1024 * 1024));
        return send(params);
      },
    );
    if (cancelled()) throw StateError('Upload cancelled');
    paths.add(path);
    sent += file.size;
  }
  return paths;
}

Future<String> _uploadAttachment({
  required LocalAttachment attachment,
  required String sessionId,
  required UploadSender send,
  required bool Function() cancelled,
  required void Function(int) onProgress,
}) async {
  final input = await attachment.file.open();
  var id = '';
  var offset = 0;
  var complete = false;
  try {
    if (attachment.size > maxUploadBytes ||
        await input.length() != attachment.size) {
      throw StateError('File size changed or exceeds upload limit');
    }
    do {
      if (cancelled()) throw StateError('Upload cancelled');
      final remaining = attachment.size - offset;
      final count = remaining.clamp(0, 512 * 1024).toInt();
      final data = await input.read(count);
      if (data.length != count) throw StateError('Incomplete file read');
      final reply = await send({
        'sessionId': sessionId,
        'id': id,
        'name': attachment.name,
        'total': attachment.size,
        'offset': offset,
        'data': base64Encode(data),
      });
      final next = reply['id'];
      if (next is! String ||
          next.isEmpty ||
          (id.isNotEmpty && id != next) ||
          reply['offset'] != offset + count) {
        throw StateError('Invalid upload acknowledgement');
      }
      id = next;
      offset += count;
      onProgress(offset);
      if (offset == attachment.size) {
        final path = reply['path'];
        if (path is! String || path.isEmpty) {
          throw StateError('Missing attachment path');
        }
        complete = true;
        return path;
      }
    } while (true);
  } finally {
    await input.close();
    if (!complete && id.isNotEmpty) {
      try {
        await send({'sessionId': sessionId, 'id': id, 'cancel': true});
      } catch (_) {
        // The daemon expires abandoned uploads after ten minutes.
      }
    }
  }
}
