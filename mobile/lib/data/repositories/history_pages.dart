import 'dart:convert';
import 'dart:io';

// A single event can exceed the transport limit. Stream the compressed
// snapshot through the decoders and publish only a complete JSON value.
Future<Map<String, dynamic>> readHistoryPages(
  Map<String, dynamic> first,
  Future<Map<String, dynamic>> Function(String token, int offset) next,
) async {
  if (!first.containsKey('token')) return first;
  final token = first['token'] as String;
  final total = first['total'] as int;
  Stream<List<int>> chunks() async* {
    var page = first;
    var offset = 0;
    while (true) {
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
      yield bytes;
      if (offset == total) break;
      page = await next(token, offset);
    }
  }

  final result = await chunks()
      .transform(gzip.decoder)
      .transform(utf8.decoder)
      .transform(json.decoder)
      .single;
  return result as Map<String, dynamic>;
}
