import 'dart:async';

import '../../../domain/event.dart';

/// Push references are opaque. A matching event (live or replayed) is the
/// only source of content. A push must never advance the replay cursor.
class NotificationInbox {
  NotificationInbox({
    required this.recover,
    required this.acknowledge,
    required this.isForeground,
    this.grace = const Duration(seconds: 2),
  });
  final Future<void> Function(String machine) recover;
  final Future<void> Function(String machine, String id) acknowledge;
  final bool Function() isForeground;
  final Duration grace;
  final _received =
      <(String, String), ({String id, String? sessionId, int seq})>{};
  final _pending = <(String, String), Timer>{};

  ({String id, String? sessionId, int seq})? lookup(
    String machine,
    String ref,
  ) => _received[(machine, ref)];

  void applied(AgentEvent event) {
    final id = event.notificationId;
    final ref = event.notificationRef;
    if (id == null || id.length != 36 || ref == null || ref.isEmpty) return;
    final key = (event.machineId, ref);
    _pending.remove(key)?.cancel();
    if (_received.containsKey(key)) return;
    if (_received.length >= 512) _received.remove(_received.keys.first);
    _received[key] = (id: id, sessionId: event.sessionId, seq: event.seq);
    if (isForeground()) {
      unawaited(acknowledge(event.machineId, id).catchError((Object _) {}));
    }
  }

  void push(Map<String, dynamic> data) {
    final machine = data['machine_id'],
        nonce = data['nonce'],
        encrypted = data['encrypted_id'];
    if (machine is! String ||
        machine.isEmpty ||
        nonce is! String ||
        nonce.length != 32 ||
        encrypted is! String ||
        encrypted.length != 72)
      return;
    final key = (machine, '$nonce.$encrypted');
    if (_received.containsKey(key) || _pending.containsKey(key)) return;
    if (_pending.length >= 128) _pending.remove(_pending.keys.first)?.cancel();
    _pending[key] = Timer(grace, () async {
      _pending.remove(key);
      if (_received.containsKey(key)) return;
      try {
        await recover(machine);
      } catch (_) {
        // The next resume/reconnect also requests replay.
      }
    });
  }
}
