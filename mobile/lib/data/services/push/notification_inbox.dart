import 'dart:async';

import '../../../domain/event.dart';
import '../../../domain/enums.dart';

typedef _Key = (String, String);

class NotificationTarget {
  final String id;
  final String machineId;
  final String? sessionId;
  final int seq;
  final String? messageId;
  final String? approvalId;
  final String? toolCallId;
  final String? textSuffix;
  final String? failure;
  final DateTime at;

  NotificationTarget(AgentEvent event)
    : id = event.notificationId!,
      machineId = event.machineId,
      sessionId = event.sessionId,
      seq = event.seq,
      at = event.at,
      approvalId = event.approval?.id,
      toolCallId =
          event.approval?.toolCallId ?? event.notificationAnchor?.toolCallId,
      textSuffix = event.notificationAnchor?.textSuffix,
      failure = event.error?.message,
      messageId = event.type == EventType.runFailed
          ? 'error-${event.at.millisecondsSinceEpoch}'
          : event.notificationAnchor?.messageId;
}

/// Push references are opaque. A matching event (live or replayed) is the
/// only source of content. A push must never advance the replay cursor.
class NotificationInbox {
  NotificationInbox({
    required this.recover,
    required this.acknowledge,
    required this.isForeground,
    this.resolve,
    this.grace = const Duration(seconds: 2),
  });
  final Future<void> Function(String machine) recover;
  final Future<void> Function(String machine, String id) acknowledge;
  final bool Function() isForeground;
  void Function(AgentEvent)? onVerification;
  void Function(String, String)? onResolved;
  final Duration grace;

  final Future<AgentEvent?> Function(String machine, String ref)? resolve;
  final _received = <_Key, NotificationTarget>{};
  final _pending = <_Key, Timer>{};

  NotificationTarget? lookup(String machine, String ref) =>
      _received[(machine, ref)];

  _Key? _tap;
  Timer? _deadline;
  int _generation = 0;
  void Function(NotificationTarget)? _navigate;
  void Function()? _unavailable;

  // Firebase can deliver the launch intent before the home route exists.
  void attach(
    void Function(NotificationTarget) navigate,
    void Function() unavailable,
  ) {
    _navigate = navigate;
    _unavailable = unavailable;
    _start();
  }

  void detach() {
    _navigate = null;
    _unavailable = null;
    _deadline?.cancel();
    _generation++;
  }

  void cancelRecovery(String machine) {
    if (_tap?.$1 == machine) {
      _generation++;
      _deadline?.cancel();
      _tap = null;
    }
    for (final key in _pending.keys.where((k) => k.$1 == machine).toList()) {
      _pending.remove(key)?.cancel();
    }
  }

  void open(Map<String, dynamic> data) {
    final key = _key(data);
    if (key == null || key == _tap) return;
    _tap = key;
    _pending.remove(key)?.cancel();
    _start();
  }

  void _start() {
    final key = _tap;
    if (key == null || _navigate == null) return;
    final generation = ++_generation;
    _deadline?.cancel();
    _deadline = Timer(const Duration(seconds: 45), () {
      _tap = null;
      _unavailable?.call();
    });
    if (_deliver(key)) return;
    unawaited(_recoverTap(key, generation));
  }

  Future<void> _recoverTap(_Key key, int generation) async {
    // A reconnect may already be running. Join it, then look behind the
    // cursor if necessary. Never feed an old lookup back into live state.
    for (final delay in [0, 3, 10]) {
      if (delay > 0) await Future<void>.delayed(Duration(seconds: delay));
      if (_tap != key || generation != _generation) return;
      try {
        await recover(key.$1);
        if (_tap != key || generation != _generation || resolve == null) return;
        final event = await resolve!(key.$1, key.$2);
        if (_tap != key || generation != _generation) return;
        if (event != null &&
            event.machineId == key.$1 &&
            event.notificationRef == key.$2 &&
            event.notificationId?.length == 36 &&
            event.seq > 0 &&
            event.sessionId?.isNotEmpty == true) {
          _deliver(key, NotificationTarget(event));
          return;
        }
      } catch (_) {
        // Reconnection or live replay can still satisfy this tap.
      }
    }
  }

  bool _deliver(_Key key, [NotificationTarget? resolved]) {
    final target = resolved ?? _received[key];
    if (key != _tap ||
        _navigate == null ||
        target == null ||
        target.sessionId?.isNotEmpty != true) {
      return false;
    }
    _tap = null;
    _deadline?.cancel();
    _navigate!(target);
    return true;
  }

  void applied(AgentEvent event) {
    if (event.type == EventType.approvalReplied && event.approval != null) {
      onResolved?.call(event.machineId, event.approval!.id);
    }
    final id = event.notificationId;
    final ref = event.notificationRef;
    if (id == null || id.length != 36 || ref == null || ref.isEmpty) return;
    final key = (event.machineId, ref);
    _pending.remove(key)?.cancel();
    if (_received.containsKey(key)) return;
    if (_received.length >= 512) _received.remove(_received.keys.first);
    _received[key] = NotificationTarget(event);
    if (event.type == EventType.approvalRequested &&
        event.approval?.kind == 'deviceVerification') {
      onVerification?.call(event);
    }
    _deliver(key);
    if (isForeground()) {
      unawaited(acknowledge(event.machineId, id).catchError((Object _) {}));
    }
  }

  _Key? _key(Map<String, dynamic> data) {
    final machine = data['machine_id'],
        nonce = data['nonce'],
        encrypted = data['encrypted_id'];
    if (machine is! String ||
        machine.isEmpty ||
        nonce is! String ||
        nonce.length != 32 ||
        encrypted is! String ||
        encrypted.length != 72) {
      return null;
    }
    return (machine, '$nonce.$encrypted');
  }

  void push(Map<String, dynamic> data) {
    final key = _key(data);
    if (key == null || key == _tap) return;
    final machine = key.$1;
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
