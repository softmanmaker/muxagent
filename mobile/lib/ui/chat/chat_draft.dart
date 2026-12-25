import 'dart:async';
import 'package:flutter/widgets.dart';

import '../../data/local/session_database.dart';

class ChatDraft {
  ChatDraft(this.input, this.machine, this.session, this.removed);

  final TextEditingController input;
  final String machine;
  final String session;
  final bool Function() removed;
  bool _disposed = false;
  String _last = '';
  int _revision = 0;

  Future<void> attach() async {
    input.addListener(_changed);
    try {
      final saved = await SessionDatabase.readDraft(machine, session);
      if (_disposed || _revision != 0 || saved.isEmpty || removed()) return;
      _setText(saved);
    } catch (error) {
      debugPrint('Could not restore chat draft: ${error.runtimeType}');
    }
  }

  void _setText(String text) {
    _last = text;
    input.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
  }

  void _changed() {
    if (_last == input.text || removed()) return;
    _last = input.text;
    _revision++;
    unawaited(_persist(SessionDatabase.writeDraft(machine, session, _last)));
  }

  Future<void> _persist(Future<void> operation) async {
    try {
      await operation;
    } catch (error) {
      debugPrint('Could not persist chat draft: ${error.runtimeType}');
    }
  }

  // Clear only the visible input until the daemon acknowledges this prompt.
  // An edit during attachment upload or while waiting for ACK takes priority.
  void Function(bool) beginSend(String text) {
    final revision = ++_revision;
    final matches = input.text == text;
    if (matches) _setText('');
    return (accepted) {
      if (_revision != revision || removed()) return;
      if (accepted && matches) {
        unawaited(
          _persist(SessionDatabase.confirmDraft(machine, session, text)),
        );
      } else if (!accepted && !_disposed && input.text.isEmpty) {
        input.text = text;
      }
    };
  }

  void dispose() {
    _disposed = true;
    input.removeListener(_changed);
  }
}
