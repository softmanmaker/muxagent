import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../../domain/paired_machine.dart';
import '../../i18n/tx.dart';
import '../common/swipe_delete_row.dart';
import 'main_shell_viewmodel.dart';

class MachineDeleteRow extends StatelessWidget {
  const MachineDeleteRow({
    super.key,
    required this.machine,
    required this.child,
  });
  final PairedMachine machine;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final shell = Get.find<MainShellViewModel>();
    return StreamBuilder<void>(
      stream: shell.sessionChanges,
      builder: (context, _) {
        if (shell.machineBusy(machine.machineId)) return child;
        return SwipeDeleteRow(
          failure: Tx.machineRemoveFailed.tr,
          onDelete: () async {
            final approved = await showDialog<bool>(
              context: context,
              builder: (ctx) => AlertDialog(
                title: Text(machine.hostname ?? machine.machineId),
                content: Text(Tx.machineRevoke.tr),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx),
                    child: Text(Tx.commonCancel.tr),
                  ),
                  TextButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: Text(Tx.toolDelete.tr),
                  ),
                ],
              ),
            );
            if (approved == true) await shell.deleteMachine(machine);
          },
          child: child,
        );
      },
    );
  }
}
