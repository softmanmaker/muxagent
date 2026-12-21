import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:muxagent/data/repositories/history_pages.dart';

void main() {
  test(
    'loads a large Unicode event across arbitrary gzip boundaries without truncation',
    () async {
      final raw = {'text': '分割线粒子🚀' * 300000, 'complete': true};
      final data = gzip.encode(utf8.encode(jsonEncode(raw)));
      Map<String, dynamic> page(int start) => {
        'token': 'a',
        'offset': start,
        'total': data.length,
        'data': base64Encode(data.skip(start).take(101).toList()),
      };
      final result = await readHistoryPages(
        page(0),
        (token, offset) async => page(offset),
      );
      expect(result, raw);
      await expectLater(
        readHistoryPages(page(0), (token, offset) async => page(0)),
        throwsFormatException,
      );
    },
  );
}
