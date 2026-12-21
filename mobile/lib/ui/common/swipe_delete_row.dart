import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../../config/theme.dart';
import '../../i18n/tx.dart';

class SwipeDeleteRow extends StatefulWidget {
  const SwipeDeleteRow({
    super.key,
    this.failure,
    required this.onDelete,
    required this.child,
  });
  final String? failure;
  final Future<void> Function() onDelete;
  final Widget child;
  @override
  State<SwipeDeleteRow> createState() => _SwipeDeleteRowState();
}

class _SwipeDeleteRowState extends State<SwipeDeleteRow> {
  static const _width = 88.0;
  double _offset = 0;
  bool _dragging = false;
  bool _busy = false;
  Future<void> _delete() async {
    if (_busy) return;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _busy = true);
    try {
      await widget.onDelete();
    } catch (e) {
      if (messenger.mounted) {
        messenger.showSnackBar(
          SnackBar(
            content: Text(widget.failure ?? '${Tx.historyDeleteFailed.tr} $e'),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _offset = 0;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final duration = _dragging
        ? Duration.zero
        : const Duration(milliseconds: 160);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onHorizontalDragUpdate: _busy
          ? null
          : (d) => setState(() {
              _dragging = true;
              _offset = (_offset - d.delta.dx).clamp(0.0, _width);
            }),
      onHorizontalDragEnd: _busy
          ? null
          : (d) => setState(() {
              _dragging = false;
              final speed = d.velocity.pixelsPerSecond.dx;
              _offset = speed.abs() > 300
                  ? (speed < 0 ? _width : 0)
                  : (_offset > _width / 2 ? _width : 0);
            }),
      onHorizontalDragCancel: () => setState(() {
        _dragging = false;
        _offset = 0;
      }),
      child: ClipRect(
        child: Stack(
          children: [
            AnimatedContainer(
              duration: duration,
              transform: Matrix4.translationValues(-_offset, 0, 0),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: _offset == 0 || _busy
                    ? null
                    : () => setState(() => _offset = 0),
                child: IgnorePointer(
                  ignoring: _offset > 0 || _busy,
                  child: widget.child,
                ),
              ),
            ),
            AnimatedPositioned(
              duration: duration,
              right: _offset - _width,
              top: 0,
              bottom: 0,
              width: _width,
              child: ExcludeSemantics(
                excluding: _offset == 0,
                child: FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: AppTheme.errorText,
                    foregroundColor: Colors.white,
                    shape: const RoundedRectangleBorder(),
                    padding: EdgeInsets.zero,
                  ),
                  onPressed: _busy || _offset == 0 ? null : _delete,
                  child: _busy
                      ? const SizedBox.square(
                          dimension: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Text(Tx.toolDelete.tr),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
