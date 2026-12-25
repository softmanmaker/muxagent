import 'dart:async';
import 'package:flutter/material.dart';

import '../../data/services/push/notification_inbox.dart';
import '../../domain/enums.dart';
import '../../domain/message.dart';

/// One tap can span several builds while cache hydration and session.load run.
class NotificationFocus {
  final NotificationTarget target;
  final VoidCallback onLocated;
  NotificationFocus(this.target, this.onLocated);

  final _highlight = GlobalKey();
  final _rows = <int, GlobalKey>{};
  bool _searching = false;
  bool _disposed = false;
  bool _located = false;
  void dispose() => _disposed = true;

  String? match(List<Message> messages) {
    if (messages.any((m) => m.id == target.messageId)) return target.messageId;
    final tool = target.toolCallId;
    if (tool != null && tool.isNotEmpty) {
      for (final m in messages) {
        if (m.parts.any((p) => p.tool?.id == tool)) return m.id;
      }
    }
    // Some ACP providers assign new IDs on history load. Only accept an
    // unambiguous match, never guess based on the most recent message.
    final suffix = target.textSuffix;
    if (suffix == null || suffix.trim().isEmpty) return null;
    String? found;
    for (final m in messages) {
      if (m.role != MessageRole.agent) continue;
      final text = m.parts
          .where((p) => p.type == PartType.text)
          .map((p) => p.text ?? '')
          .join();
      if (!text.endsWith(suffix)) continue;
      if (found != null) return null;
      found = m.id;
    }
    return found;
  }

  Widget highlight(Widget child) => DecoratedBox(
    key: _highlight,
    decoration: BoxDecoration(
      color: const Color(0x24F5AE23),
      borderRadius: BorderRadius.circular(12),
    ),
    child: child,
  );

  Widget track(int index, Widget child) {
    if (_located) return child;
    return KeyedSubtree(
      key: _rows.putIfAbsent(index, () => GlobalKey()),
      child: child,
    );
  }

  int _index = 0;
  void reveal(ScrollController scroll, int index) {
    _index = index;
    if (_searching || _located) return;
    _searching = true;
    unawaited(_seek(scroll));
  }

  Future<void> _seek(ScrollController scroll) async {
    // Lazy lists may not have built the target yet. Bracket it
    // using mounted row indices, then align the actual bubble or card.
    double? low;
    double? high;
    try {
      for (int attempt = 0; attempt < 40; attempt++) {
        await WidgetsBinding.instance.endOfFrame;
        if (_disposed || !scroll.hasClients) return;
        final context = _highlight.currentContext;
        if (context != null && context.mounted) {
          await Scrollable.ensureVisible(context, alignment: 0.35);
          if (!_disposed) {
            _located = true;
            onLocated();
          }
          return;
        }
        final mounted = _rows.entries
            .where((e) => e.value.currentContext != null)
            .map((e) => e.key);
        if (mounted.isEmpty) return;
        final pos = scroll.position;
        if (mounted.every((i) => i < _index)) {
          low = pos.pixels;
        } else if (mounted.every((i) => i > _index)) {
          high = pos.pixels;
        } else {
          continue;
        }
        final next =
            ((low ?? pos.minScrollExtent) + (high ?? pos.maxScrollExtent)) / 2;
        scroll.jumpTo(
          next.clamp(pos.minScrollExtent, pos.maxScrollExtent).toDouble(),
        );
      }
    } finally {
      _searching = false;
    }
  }
}
