import 'dart:convert';
import 'dart:typed_data';

typedef DownloadChunk = ({Uint8List data, int received, int total});

Stream<DownloadChunk> readDownload(
  Future<Map<String, dynamic>> Function(int offset, String? version) read,
) async* {
  var offset = 0;
  String? version;
  int? total;
  do {
    final page = await read(offset, version);
    version ??= page['version'] as String;
    total ??= page['total'] as int;
    final bytes = base64Decode(page['data'] as String);
    if (version.isEmpty ||
        page['version'] != version ||
        page['offset'] != offset ||
        page['total'] != total ||
        (bytes.isEmpty && total != 0) ||
        offset + bytes.length > total) {
      throw const FormatException('Invalid download page');
    }
    offset += bytes.length;
    yield (data: bytes, received: offset, total: total);
  } while (offset < total);
}
