import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../../../config/theme.dart';
import '../notification_focus.dart';

class ChatTurn {
  final int row;
  final String Function() prompt;
  const ChatTurn(this.row, this.prompt);
}

class TimelineController extends ScrollController {
  TimelineController() : super(keepScrollOffset: false);

  double historyHeight = 0;
  bool alignTurn = false;
  bool _forceTail = false;
  VoidCallback? _returnToTail;

  void scrollToTail() {
    if (!hasClients) return;
    if (position.extentAfter > position.viewportDimension * 3) {
      _returnToTail?.call();
      return;
    }
    final end = position.maxScrollExtent;
    animateTo(
      end,
      duration: const Duration(milliseconds: 240),
      curve: Curves.easeOutCubic,
    ).then((_) {
      // Output can grow during the animation. Respect an interrupted gesture.
      if (hasClients &&
          (offset - end).abs() < 0.5 &&
          position.extentAfter > 0.5) {
        _returnToTail?.call();
      }
    });
  }

  @override
  ScrollPosition createScrollPosition(
    ScrollPhysics physics,
    ScrollContext context,
    ScrollPosition? oldPosition,
  ) => _TimelinePosition(
    this,
    physics: physics,
    context: context,
    oldPosition: oldPosition,
  );
}

class _TimelinePosition extends ScrollPositionWithSingleContext {
  _TimelinePosition(
    this.timeline, {
    required super.physics,
    required super.context,
    super.oldPosition,
  });
  final TimelineController timeline;

  @override
  bool applyContentDimensions(double min, double max) {
    // With an anchor of 1 Flutter clamps the minimum to zero. Exclude the
    // resulting empty space above conversations shorter than the viewport.
    min = math.min(max, viewportDimension - timeline.historyHeight);
    final seek = timeline.alignTurn;
    final follow =
        timeline._forceTail || !hasContentDimensions || extentAfter <= 0.5;
    final target = seek
        ? viewportDimension.clamp(min, max)
        : follow
        ? max
        : pixels;
    if (pixels != target) {
      correctPixels(target.toDouble());
      return false;
    }
    timeline.alignTurn = false;
    timeline._forceTail = false;
    return super.applyContentDimensions(min, max);
  }
}

class ChatTimeline extends StatefulWidget {
  const ChatTimeline({
    super.key,
    required this.controller,
    required this.rows,
    required this.turns,
    required this.onMetricsChanged,
    this.focus,
  });

  final TimelineController controller;
  final List<Widget> rows;
  final List<ChatTurn> turns;
  final VoidCallback onMetricsChanged;
  final NotificationFocus? focus;

  @override
  State<ChatTimeline> createState() => _ChatTimelineState();
}

class _ChatTimelineState extends State<ChatTimeline> {
  final _center = GlobalKey();
  final _history = GlobalKey();
  final _recent = GlobalKey();
  final _viewport = GlobalKey();
  final _current = ValueNotifier<int>(0);
  bool _scheduled = false;

  // Keep the split fixed while streaming. History builds backwards lazily,
  // but the live row and everything appended grow in the forward direction.
  late int _split = widget.rows.length - 1;

  @override
  void initState() {
    super.initState();
    widget.controller._returnToTail = _returnToTail;
  }

  void _returnToTail() {
    widget.controller.jumpTo(
      0.0.clamp(
        widget.controller.position.minScrollExtent,
        widget.controller.position.maxScrollExtent,
      ),
    );
    widget.controller.alignTurn = false;
    setState(() {
      _split = widget.rows.length - 1;
      widget.controller._forceTail = true;
    });
  }

  @override
  void dispose() {
    widget.controller._returnToTail = null;
    _current.dispose();
    super.dispose();
  }

  void _sync() {
    if (_scheduled) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (!mounted || !widget.controller.hasClients) return;
      widget.onMetricsChanged();
      final turns = widget.turns;
      if (turns.isEmpty) return;
      final position = widget.controller.position;
      if (position.extentAfter <= 0.5) {
        _current.value = turns.length - 1;
        return;
      }
      final viewport = _viewport.currentContext!.findRenderObject()!;
      var first = widget.rows.length;
      void scan(GlobalKey key, bool backwards) {
        final list =
            key.currentContext?.findRenderObject() as RenderSliverList?;
        if (list == null || list.geometry?.visible != true) return;
        for (
          var row = list.firstChild;
          row != null;
          row = list.childAfter(row)
        ) {
          if (row.size.height == 0) continue;
          final top = row.localToGlobal(Offset.zero, ancestor: viewport).dy;
          if (top + row.size.height <= 0.5 ||
              top >= position.viewportDimension) {
            continue;
          }
          final i = list.indexOf(row);
          first = math.min(first, backwards ? _split - 1 - i : _split + i);
        }
      }

      scan(_history, true);
      scan(_recent, false);
      if (first == widget.rows.length) return;
      var lo = 0, hi = turns.length;
      while (lo + 1 < hi) {
        final mid = (lo + hi) ~/ 2;
        if (turns[mid].row <= first) {
          lo = mid;
        } else {
          hi = mid;
        }
      }
      _current.value = lo;
    });
  }

  void _seek(int index) {
    // Rebase the lazy list at the prompt, without estimating variable bubble
    // heights or laying out all the intervening history.
    widget.controller.jumpTo(
      0.0.clamp(
        widget.controller.position.minScrollExtent,
        widget.controller.position.maxScrollExtent,
      ),
    );
    widget.controller.alignTurn = true;
    setState(() => _split = widget.turns[index].row);
  }

  @override
  Widget build(BuildContext context) {
    _split = math.min(_split, widget.rows.length - 1);
    _sync();
    Widget row(int index) {
      final child = widget.rows[index];
      return KeyedSubtree(
        key: ValueKey(index),
        child: widget.focus?.track(index, child) ?? child,
      );
    }

    return Stack(
      key: _viewport,
      fit: StackFit.expand,
      children: [
        NotificationListener<ScrollMetricsNotification>(
          onNotification: (n) {
            if (n.depth == 0) _sync();
            return false;
          },
          child: NotificationListener<ScrollNotification>(
            onNotification: (n) {
              if (n.depth == 0) _sync();
              return false;
            },
            child: CustomScrollView(
              controller: widget.controller,
              anchor: 1,
              center: _center,
              slivers: [
                SliverLayoutBuilder(
                  builder: (_, constraints) {
                    widget.controller.historyHeight =
                        constraints.precedingScrollExtent;
                    return const SliverToBoxAdapter(child: SizedBox.shrink());
                  },
                ),
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
                  sliver: SliverList.builder(
                    key: _history,
                    itemCount: _split,
                    itemBuilder: (_, i) => row(_split - i - 1),
                  ),
                ),
                SliverPadding(
                  key: _center,
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                  sliver: SliverList.builder(
                    key: _recent,
                    itemCount: widget.rows.length - _split,
                    itemBuilder: (_, i) => row(_split + i),
                  ),
                ),
              ],
            ),
          ),
        ),
        if (widget.turns.length > 1)
          _TurnRail(turns: widget.turns, current: _current, onSeek: _seek),
      ],
    );
  }
}

class _TurnRail extends StatefulWidget {
  const _TurnRail({
    required this.turns,
    required this.current,
    required this.onSeek,
  });
  final List<ChatTurn> turns;
  final ValueNotifier<int> current;
  final ValueChanged<int> onSeek;

  @override
  State<_TurnRail> createState() => _TurnRailState();
}

class _TurnRailState extends State<_TurnRail> {
  Timer? _idle;
  bool _expanded = false;
  int? _drag;
  double? _fineOrigin;
  int _fineTurn = 0;

  void _scheduleCollapse() {
    _idle?.cancel();
    _idle = Timer(const Duration(seconds: 3), () {
      setState(() => _expanded = false);
    });
  }

  @override
  void dispose() {
    _idle?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (_, constraints) {
      final height = constraints.maxHeight;
      if (height < 100) return const SizedBox.shrink();
      final last = widget.turns.length - 1;
      final travel = height - 80;
      void select(Offset point) {
        // Pull inward for one detent per 16 logical pixels in long sessions.
        if (point.dx < -32 && _drag != null && last * 16 > travel) {
          if (_fineOrigin == null) {
            _fineOrigin = point.dy;
            _fineTurn = _drag!;
          }
        } else {
          _fineOrigin = null;
        }
        final raw = _fineOrigin == null
            ? (point.dy - 40) / travel * last
            : _fineTurn + (point.dy - _fineOrigin!) / 16;
        final turn = raw.round().clamp(0, last);
        if (_drag == turn) return;
        HapticFeedback.selectionClick();
        setState(() => _drag = turn);
      }

      void finish() {
        if (_drag != null) widget.onSeek(_drag!.clamp(0, last));
        setState(() => _drag = null);
      }

      return ValueListenableBuilder<int>(
        valueListenable: widget.current,
        builder: (_, current, _) {
          final index = (_drag ?? current).clamp(0, last);
          final y = 40 + travel * index / last;
          return Stack(
            children: [
              Positioned(
                right: 0,
                top: 0,
                bottom: 0,
                width: 28,
                child: IgnorePointer(
                  ignoring: !_expanded,
                  child: AnimatedSlide(
                    duration: const Duration(milliseconds: 180),
                    curve: Curves.easeOutCubic,
                    offset: _expanded ? Offset.zero : const Offset(1, 0),
                    child: Listener(
                      onPointerDown: (_) => _idle?.cancel(),
                      onPointerUp: (_) => _scheduleCollapse(),
                      onPointerCancel: (_) => _scheduleCollapse(),
                      child: GestureDetector(
                        key: const ValueKey('turn-rail'),
                        behavior: HitTestBehavior.opaque,
                        onPanStart: (d) => select(d.localPosition),
                        onPanUpdate: (d) => select(d.localPosition),
                        onPanEnd: (_) => finish(),
                        onPanCancel: () => setState(() => _drag = null),
                        onTapUp: (d) {
                          select(d.localPosition);
                          finish();
                        },
                        child: Stack(
                          children: [
                            Positioned(
                              top: 40,
                              bottom: 40,
                              right: 8,
                              child: Container(
                                width: 2,
                                color: AppTheme.primary.withValues(alpha: .12),
                              ),
                            ),
                            Positioned(
                              top: y - 14,
                              right: 6,
                              child: Container(
                                key: const ValueKey('turn-thumb'),
                                width: 6,
                                height: 28,
                                decoration: BoxDecoration(
                                  color: AppTheme.primary.withValues(
                                    alpha: _drag == null ? .48 : .95,
                                  ),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              if (!_expanded)
                Positioned(
                  right: 0,
                  top: y - 24,
                  width: 26,
                  height: 48,
                  child: GestureDetector(
                    key: const ValueKey('turn-handle'),
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      setState(() => _expanded = true);
                      _scheduleCollapse();
                    },
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: Container(
                        width: 5,
                        height: 26,
                        decoration: BoxDecoration(
                          color: AppTheme.primary.withValues(alpha: .34),
                          borderRadius: const BorderRadius.horizontal(
                            left: Radius.circular(5),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              if (_drag != null)
                Positioned(
                  right: 32,
                  top: (y - 48).clamp(0.0, height - 100),
                  child: IgnorePointer(
                    child: Material(
                      color: AppTheme.primary,
                      elevation: 4,
                      borderRadius: BorderRadius.circular(12),
                      child: Container(
                        width: math.min(280, constraints.maxWidth - 48),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 10,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '${index + 1} / ${last + 1}',
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 12,
                              ),
                            ),
                            Text(
                              widget.turns[index].prompt(),
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 14,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          );
        },
      );
    },
  );
}
