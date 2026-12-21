import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

import '../../data/repositories/event_repository.dart';
import '../../data/repositories/paired_machine_repository.dart';
import '../../data/repositories/reconnect_recovery_coordinator.dart';
import '../../data/repositories/ws_session_repository.dart';
import '../../data/services/ws/models/ws_models.dart';
import '../../data/services/ws/ws_types.dart';
import '../../domain/enums.dart';
import '../../domain/paired_machine.dart';
import '../../routing/routes.dart';
import '../../data/services/push/notification_inbox.dart';
import '../../i18n/tx.dart';
import '../../utils/app_toast.dart';
import '../chat/chat_viewmodel.dart';

class MainShellViewModel extends GetxController with WidgetsBindingObserver {
  final PairedMachineRepository _machineRepo;
  final ReconnectRecoveryCoordinator _recovery;
  final WsSessionRepository _wsRepo;
  final EventRepository _eventRepo;

  MainShellViewModel({
    required PairedMachineRepository machineRepo,
    required ReconnectRecoveryCoordinator recovery,
    required WsSessionRepository wsRepo,
    required EventRepository eventRepo,
  }) : _machineRepo = machineRepo,
       _recovery = recovery,
       _wsRepo = wsRepo,
       _eventRepo = eventRepo;

  RxBool get relayConnected => _wsRepo.relayConnected;
  Rx<ConnState> get relayConnectionState => _wsRepo.connectionState;
  ValueListenable<List<PairedMachine>> get machinesListenable =>
      _machineRepo.machinesListenable;
  List<PairedMachine> get machines => _machineRepo.machines;

  final tabIndex = 0.obs;

  StreamSubscription<WsMachineStatus>? _machineStatusSub;
  VoidCallback? _machinesListener;
  StreamSubscription<dynamic>? _network;
  StreamSubscription<String>? _loss;
  StreamSubscription<String>? _takeovers;
  final _unseenTakeovers = <String>{};

  void _onTakeover(String id) {
    _retries.remove(id)?.cancel();
    _failures.remove(id);
    _checking.remove(id);
    _recovery.supersede(id, resetSession: false);
    _eventRepo.notifications?.cancelRecovery(id);
    _unseenTakeovers.add(id);
    if (_foreground) _showTakeovers();
  }

  void _showTakeovers() {
    if (_unseenTakeovers.isEmpty) return;
    final names = _unseenTakeovers
        .where(_wsRepo.takenOver)
        .map(machineDisplayName)
        .join(', ');
    _unseenTakeovers.clear();
    if (names.isNotEmpty) AppToast.show('$names  ${Tx.sessionTakenOver.tr}');
  }

  StreamSubscription<String>? _gaps;
  Timer? _health;
  final _retries = <String, Timer>{};
  final _failures = <String, int>{};
  final _checking = <String, int>{};
  bool _foreground = true;
  String? _route;
  String? _addresses;
  int _sample = 0;
  DateTime? _lastSwitch;
  bool _changedInBackground = false;

  void _observeNetwork() {
    if (!Platform.isAndroid && !Platform.isIOS) return;
    _network = const EventChannel('muxagent/network')
        .receiveBroadcastStream()
        .listen((event) {
          final old = _route;
          _route = event.toString();
          if (old != null && old != _route) _networkChanged();
        }, onError: (Object _) {});
    unawaited(_sampleInterfaces());
  }

  Future<void> _sampleInterfaces() async {
    if (!Platform.isAndroid && !Platform.isIOS) return;
    final sample = ++_sample;
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
      );
      if (isClosed || sample != _sample) return;
      final next =
          (interfaces
                  .expand(
                    (i) => i.addresses.map((a) => '${i.name}/${a.address}'),
                  )
                  .toList()
                ..sort())
              .join(',');
      final old = _addresses;
      _addresses = next;
      if (old != null &&
          old != next &&
          (_lastSwitch == null ||
              DateTime.now().difference(_lastSwitch!) >
                  const Duration(seconds: 2))) {
        _networkChanged();
      }
    } catch (_) {
      /* Native callbacks and encrypted heartbeat remain available. */
    }
  }

  void _networkChanged() {
    if (isClosed) return;
    if (!_foreground) {
      _changedInBackground = true;
      return;
    }
    _lastSwitch = DateTime.now();
    _changedInBackground = false;
    if (_route == 'offline') {
      // A LAN without Internet may still have a healthy DataChannel.
      for (final m in machines) {
        unawaited(_check(m.machineId, resume: true));
      }
      return;
    }
    _wsRepo.networkChanged();
    for (final m in machines) {
      _restart(m.machineId, resetSession: false);
    }
  }

  void _restart(String id, {bool resetSession = true}) {
    if (isClosed ||
        _wsRepo.yielded(id) ||
        !machines.any((m) => m.machineId == id)) {
      return;
    }
    _checking.remove(id);
    _retries.remove(id)?.cancel();
    _recovery.supersede(id, resetSession: resetSession);
    if (_foreground) unawaited(_recover(id));
  }

  void _cancelRetries() {
    for (final timer in _retries.values) {
      timer.cancel();
    }
    _retries.clear();
  }

  void _retry(String id) {
    if (isClosed ||
        !_foreground ||
        _wsRepo.yielded(id) ||
        _retries.containsKey(id) ||
        !machines.any((m) => m.machineId == id)) {
      return;
    }
    final n = _failures[id] ?? 0;
    _failures[id] = n + 1;
    final seconds = n >= 5 ? 30 : 1 << n;
    _retries[id] = Timer(Duration(seconds: seconds), () {
      _retries.remove(id);
      if (machines.any((m) => m.machineId == id)) unawaited(_recover(id));
    });
  }

  Future<void> _recover(String id) async {
    if (isClosed || !_foreground || _wsRepo.yielded(id)) return;
    final epoch = _recovery.version(id);
    try {
      final result = await _recovery.recoverMachine(id);
      if (epoch != _recovery.version(id) || isClosed) return;
      if (!_eventRepo.needsReplay(id) &&
          result.sessionReady &&
          result.resyncOutcome != ResyncOutcome.failed &&
          result.metadata == MetadataRecoveryState.complete) {
        _failures.remove(id);
        _retries.remove(id)?.cancel();
      } else {
        _retry(id);
      }
    } catch (_) {
      if (epoch == _recovery.version(id)) _retry(id);
    }
  }

  Future<void> _check(String id, {bool resume = false}) async {
    if (isClosed || !_foreground || _wsRepo.yielded(id)) return;
    final epoch = _recovery.version(id);
    if (!resume && (_checking[id] == epoch || _retries.containsKey(id))) return;
    _checking[id] = epoch;
    try {
      if (!_wsRepo.hasSession(id)) {
        if (resume) {
          _restart(id);
        } else {
          await _recover(id);
        }
        return;
      }
      // A suspended socket can still look connected. Verify it before replay.
      final healthy = await _wsRepo.probe(id);
      if (isClosed || epoch != _recovery.version(id)) return;
      if (!healthy) {
        _restart(id);
        return;
      }
      if (resume || _eventRepo.needsReplay(id)) {
        await _recover(id);
      }
    } finally {
      if (_checking[id] == epoch) _checking.remove(id);
    }
  }

  void _startHealth() {
    _health?.cancel();
    _health = Timer.periodic(const Duration(seconds: 12), (_) {
      unawaited(_sampleInterfaces());
      for (final m in machines) {
        unawaited(_check(m.machineId));
      }
    });
  }

  @override
  void onInit() {
    super.onInit();
    WidgetsBinding.instance.addObserver(this);
    _subscribeToMachineCatalog();
    _wsRepo.activeSessionIdsListenable.addListener(_onConnectionsChanged);
    _connected = _wsRepo.activeSessionIdsListenable.value;
    for (final id in _connected) {
      unawaited(_recover(id));
    }
    unawaited(_loadMachines());
    _subscribeToMachineStatus();
    _takeovers = _wsRepo.takeovers.listen(_onTakeover);
    _loss = _wsRepo.reconnects.listen(
      (id) => _restart(id, resetSession: false),
    );
    _gaps = _eventRepo.gaps.listen((id) {
      unawaited(_recover(id));
    });
    _observeNetwork();
    _startHealth();
  }

  int _tapGeneration = 0;

  @override
  void onReady() {
    super.onReady();
    _eventRepo.notifications?.attach(_openNotification, _unavailable);
  }

  void _unavailable() => AppToast.show(Tx.notificationUnavailable.tr);

  Future<void> _openNotification(NotificationTarget target) async {
    final generation = ++_tapGeneration;
    bool current() => !isClosed && generation == _tapGeneration;
    final machine = target.machineId;
    final id = target.sessionId!;
    try {
      if (await _machineRepo.getMachine(machine) == null) {
        if (current()) _unavailable();
        return;
      }
      var session = _eventRepo.sessionById(id);
      if (session == null || session.runtime.isEmpty) {
        await _recovery.recoverMachine(machine);
        session = _eventRepo.sessionById(id);
      }
      if (!current()) return;
      if (session == null || session.machineId != machine) {
        _unavailable();
        return;
      }

      // ChatBinding registers a single controller. Reuse the current chat
      // or let its route finish disposing before binding a different chat.
      if (Get.isRegistered<ChatViewModel>()) {
        final chat = Get.find<ChatViewModel>();
        if (chat.sessionId == id && chat.machineId == machine) {
          Get.until(
            (route) => route.settings.name == Routes.chat || route.isFirst,
          );
          chat.focusNotification(target);
          return;
        }
        if (!await chat.prepareForClose() || !current()) return;
        Future<dynamic>? closed;
        Get.until((route) {
          if (route.settings.name == Routes.chat &&
              route is TransitionRoute<dynamic>) {
            closed = route.completed;
          }
          return route.settings.name == Routes.home || route.isFirst;
        });
        await closed;
        await WidgetsBinding.instance.endOfFrame;
      }
      if (!current()) return;
      Get.toNamed(
        Routes.chat,
        arguments: {
          ...chatRouteArguments(
            sessionId: id,
            machineId: machine,
            runtime: session.runtime,
            cwd: session.cwd,
            title: session.title,
          ),
          'notificationTarget': target,
        },
      );
    } catch (_) {
      if (current()) _unavailable();
    }
  }

  @override
  void onClose() {
    _eventRepo.notifications?.detach();
    _health?.cancel();
    _network?.cancel();
    _loss?.cancel();
    _takeovers?.cancel();
    _gaps?.cancel();
    _foreground = false;
    _cancelRetries();
    WidgetsBinding.instance.removeObserver(this);
    _wsRepo.activeSessionIdsListenable.removeListener(_onConnectionsChanged);
    _machineStatusSub?.cancel();
    if (_machinesListener != null) {
      _machineRepo.machinesListenable.removeListener(_machinesListener!);
    }
    super.onClose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _foreground = true;
      _showTakeovers();
      _startHealth();
      unawaited(_sampleInterfaces());
      if (_changedInBackground) {
        _networkChanged();
        return;
      }
      for (final m in machines) {
        unawaited(_check(m.machineId, resume: true));
      }
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _foreground = false;
      _health?.cancel();
      _cancelRetries();
      unawaited(_eventRepo.flushCursors());
    }
  }

  void switchTab(int index) {
    tabIndex.value = index;
  }

  int get pendingApprovalCount => _eventRepo.pendingApprovals.length;

  bool isMachineConnected(String machineId) {
    return _wsRepo.activeSessionIds.contains(machineId);
  }

  String machineDisplayName(String machineId) {
    for (final machine in machines) {
      if (machine.machineId == machineId) {
        return machine.hostname ?? machineId;
      }
    }
    return machineId;
  }

  Future<void> refreshMachines() async {
    await _machineRepo.refresh();
  }

  void navigateToNewSession() {
    Get.toNamed(Routes.newSession);
  }

  void navigateToChat(
    String sessionId,
    String machineId,
    String runtime,
    String cwd,
    String title,
  ) {
    Get.toNamed(
      Routes.chat,
      arguments: chatRouteArguments(
        sessionId: sessionId,
        machineId: machineId,
        runtime: runtime,
        cwd: cwd,
        title: title,
      ),
    );
  }

  @visibleForTesting
  static Map<String, dynamic> chatRouteArguments({
    required String sessionId,
    required String machineId,
    required String runtime,
    required String cwd,
    required String title,
  }) {
    return {
      'sessionId': sessionId,
      'machineId': machineId,
      'runtime': runtime,
      'cwd': cwd,
      'sessionTitle': title,
    };
  }

  // --- Private ---

  Future<void> _loadMachines() async {
    await _machineRepo.refresh();
    _connectKnownMachines();
  }

  void _subscribeToMachineCatalog() {
    _machinesListener = _handleMachineCatalogChanged;
    _machineRepo.machinesListenable.addListener(_machinesListener!);
  }

  void _handleMachineCatalogChanged() {
    final known = machines.map((machine) => machine.machineId).toSet();
    for (final id in _failures.keys.toList()) {
      if (!known.contains(id)) {
        _retries.remove(id)?.cancel();
        _failures.remove(id);
      }
    }
    _connectKnownMachines();
  }

  Set<String> _connected = const {};

  // Pairing and manual attachment can open sessions outside the shell.
  // The coordinator shares any recovery already running for this machine.
  void _onConnectionsChanged() {
    final next = _wsRepo.activeSessionIdsListenable.value;
    final added = next.difference(_connected);
    _connected = next;
    for (final id in added) {
      unawaited(_recover(id));
    }
  }

  void _connectKnownMachines() {
    for (final machine in machines) {
      if (!_wsRepo.hasSession(machine.machineId)) {
        unawaited(_connectMachineInBackground(machine));
      }
    }
  }

  Future<void> _connectMachineInBackground(PairedMachine machine) =>
      _recover(machine.machineId);

  Stream<void> get sessionChanges => _eventRepo.sessionsChanged;
  bool machineBusy(String id) => _eventRepo.machineBusy(id);

  Future<void> deleteMachine(PairedMachine machine) async {
    final id = machine.machineId;
    if (machineBusy(id)) throw StateError(Tx.machineBusy.tr);
    await _wsRepo.ensureConnected(relayHttpUrl: machine.relayHttpUrl);
    if (_wsRepo.hasSession(id) && !await _wsRepo.machineIdle(id)) {
      throw StateError(Tx.machineBusy.tr);
    }
    if (machineBusy(id)) throw StateError(Tx.machineBusy.tr);
    await _wsRepo.revokeMachine(id);
    _retries.remove(id)?.cancel();
    _failures.remove(id);
    _checking.remove(id);
    _unseenTakeovers.remove(id);
    _recovery.supersede(id, resetSession: false);
    _eventRepo.notifications?.cancelRecovery(id);
    await _eventRepo.removeMachineData(id);
    await _machineRepo.removeMachine(id);
  }

  Future<ReconnectRecoveryResult> connectMachine(PairedMachine machine) async {
    try {
      final id = machine.machineId;
      _retries.remove(id)?.cancel();
      _recovery.supersede(id, explicit: true);
      final result = await _recovery.recoverMachine(id);
      if (!result.sessionReady) _retry(id);
      return result;
    } catch (e) {
      return ReconnectRecoveryResult(
        machineId: machine.machineId,
        transcript: TranscriptRecoveryState.failed,
        metadata: MetadataRecoveryState.skipped,
        sessionReady: false,
        statusesOk: false,
        knownSessionsOk: false,
        approvalsOk: false,
        transportError: e,
      );
    }
  }

  void _subscribeToMachineStatus() {
    _machineStatusSub = _wsRepo.machineStatus.listen((status) {
      if (status.type == WsMessageType.machineOnline.value) {
        final machine = machines.firstWhereOrNull(
          (m) => m.machineId == status.machineId,
        );
        // A restarted daemon can come back before its old DataChannel
        // reports closure. Probe immediately, preserving a healthy direct
        // channel across a mere Relay reconnect.
        if (machine != null) {
          unawaited(_check(machine.machineId, resume: true));
        }
      }
    });
  }
}
