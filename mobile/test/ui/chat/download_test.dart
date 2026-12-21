import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:muxagent/data/repositories/file_download.dart';
import 'package:muxagent/domain/enums.dart';
import 'package:muxagent/domain/message.dart';
import 'package:muxagent/ui/chat/widgets/chat_message_bubble.dart';
import 'package:muxagent/ui/chat/widgets/download_dialog.dart';
import 'package:muxagent/ui/chat/widgets/file_link.dart';

void main() {
  test('paths are decoded once and web links never reach the file RPC', () {
    expect(downloadPath('sandbox:/mnt/data/a%20b.zip'), '/mnt/data/a b.zip');
    expect(downloadPath('file:///C:/work/a%2520b.zip'), 'C:/work/a%20b.zip');
    expect(downloadPath(r'C:\work\a.zip'), 'C:/work/a.zip');
    for (final s in [
      'https://a/b.zip',
      'file://host/share',
      '../foo',
      'x/%2e%2e/a',
      'javascript:alert(1)',
    ]) {
      expect(downloadPath(s), isNull);
    }
  });
  test('pages include empty files and reject inconsistent versions', () async {
    final empty = await readDownload(
      (offset, version) async => {
        'version': '1',
        'offset': 0,
        'total': 0,
        'data': '',
      },
    ).single;
    expect(empty.data, isEmpty);
    final broken = readDownload(
      (offset, version) async => {
        'version': 'v$offset',
        'offset': offset,
        'total': 2,
        'data': 'AQ==',
      },
    );
    await expectLater(broken.toList(), throwsFormatException);
  });
  testWidgets(
    'real Markdown link requests permission before any RPC and streams to the selected file',
    (tester) async {
      const channel = MethodChannel('muxagent/download');
      final calls = <String>[];
      var accept = false;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.method == 'pick') {
          expect(call.arguments, '包 (1).zip');
          return accept;
        }
        if (call.method == 'write')
          expect(call.arguments, [calls.where((m) => m == 'write').length]);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ChatMessageBubble(
              parts: [
                MessagePart(
                  type: PartType.text,
                  text: '**[下载](/work/包 (1).zip)** [site](https://example.org)',
                ),
              ],
              isUser: false,
              onDownload: (context, path) {
                expect(path, '/work/包 (1).zip');
                saveDownload(
                  context,
                  path,
                  (_) => readDownload((offset, version) async {
                    calls.add('rpc');
                    expect(version, offset == 0 ? null : 'v');
                    return {
                      'version': 'v',
                      'offset': offset,
                      'total': 2,
                      'data': offset == 0 ? 'AQ==' : 'Ag==',
                    };
                  }),
                );
              },
            ),
          ),
        ),
      );
      final icon = find.byIcon(Icons.download_outlined);
      expect(icon, findsOneWidget);
      await tester.tap(icon);
      await tester.pumpAndSettle();
      expect(calls, ['pick']);
      accept = true;
      await tester.tap(icon);
      await tester.pumpAndSettle();
      expect(calls, ['pick', 'pick', 'rpc', 'write', 'rpc', 'write', 'finish']);
    },
  );
}
