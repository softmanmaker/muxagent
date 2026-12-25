import 'dart:io';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:muxagent/data/local/session_database.dart';
import 'package:muxagent/ui/chat/chat_draft.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  late Directory dir;
  late String path;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('mux-draft-');
    path = '${dir.path}/draft.db';
    await SessionDatabase.resetForTest(databasePathOverride: path);
  });
  tearDown(() async {
    await SessionDatabase.resetForTest();
    await dir.delete(recursive: true);
  });

  ChatDraft draft() {
    final input = TextEditingController();
    final binding = ChatDraft(input, 'pc', 'a', () => false);
    addTearDown(input.dispose);
    addTearDown(binding.dispose);
    return binding;
  }

  test(
    'rapid edits survive reopening and database restart after v4 upgrade',
    () async {
      final old = await openDatabase(
        path,
        version: 4,
        onCreate: (db, _) =>
            db.execute('CREATE TABLE sessions (id TEXT PRIMARY KEY)'),
      );
      await old.close();
      final first = draft();
      await first.attach();
      first.input.text = '一';
      first.input.text = '  一二\n三🚀 ';
      first.dispose();
      expect(await SessionDatabase.readDraft('pc', 'a'), '  一二\n三🚀 ');
      await SessionDatabase.close();
      final second = draft();
      await second.attach();
      expect(second.input.text, '  一二\n三🚀 ');
      second.input.clear();
      expect(await SessionDatabase.readDraft('pc', 'a'), '');
    },
  );

  test('late restore and prompt replies respect newer edits', () async {
    await SessionDatabase.writeDraft('pc', 'a', 'old');
    final d = draft();
    final loading = d.attach();
    d.input.text = 'new';
    await loading;
    expect(d.input.text, 'new');
    final reject = d.beginSend('new');
    expect(await SessionDatabase.readDraft('pc', 'a'), 'new');
    reject(false);
    expect(d.input.text, 'new');
    final ack = d.beginSend('new');
    d.input.text = 'next';
    ack(true);
    expect(await SessionDatabase.readDraft('pc', 'a'), 'next');
    d.beginSend('next')(true);
    expect(await SessionDatabase.readDraft('pc', 'a'), '');
  });

  test('session and machine cleanup preserve other drafts', () async {
    await SessionDatabase.writeDraft('pc', 'a', 'a');
    await SessionDatabase.writeDraft('pc', 'b', 'b');
    await SessionDatabase.writeDraft('other', 'a', 'other');
    await SessionDatabase.deleteSession('a', machineId: 'pc');
    expect(await SessionDatabase.readDraft('pc', 'a'), '');
    expect(await SessionDatabase.readDraft('pc', 'b'), 'b');
    await SessionDatabase.deleteMachine('pc');
    expect(await SessionDatabase.readDraft('pc', 'b'), '');
    expect(await SessionDatabase.readDraft('other', 'a'), 'other');
  });
}
