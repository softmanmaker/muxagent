import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

// Keep only compressed pages on the UI isolate. A small gzip page can
// expand to many megabytes of JSON and block socket and frame callbacks.
Future<Map<String, dynamic>> readHistoryPages(
  Map<String, dynamic> first,
  Future<Map<String, dynamic>> Function(String token, int offset) next, {
  bool Function()? cancelled,
}) async {
  if (!first.containsKey('token')) return first;
  final token = first['token'] as String;
  final total = first['total'] as int;
  final compressed = <Uint8List>[];
  var page = first;
  var offset = 0;
  while (true) {
    if (cancelled?.call() == true) throw StateError('history load cancelled');
    if (token.isEmpty ||
        page['token'] != token ||
        page['offset'] != offset ||
        page['total'] != total) {
      throw const FormatException('Invalid history page');
    }
    final bytes = base64Decode(page['data'] as String);
    offset += bytes.length;
    if (bytes.isEmpty || offset > total) {
      throw const FormatException('Invalid history size');
    }
    compressed.add(bytes);
    if (offset == total) break;
    page = await next(token, offset);
  }

  return _decodeHistory(compressed);
}

Future<Map<String, dynamic>> _decodeHistory(List<Uint8List> chunks) =>
    Isolate.run(() async {
      final result = await Stream<List<int>>.fromIterable(chunks)
          .transform(gzip.decoder)
          .transform(utf8.decoder)
          .transform(json.decoder)
          .single;
      return result as Map<String, dynamic>;
    });
