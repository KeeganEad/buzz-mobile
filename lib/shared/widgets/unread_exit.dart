import 'package:flutter/widgets.dart';
import 'package:flutter_hooks/flutter_hooks.dart';

/// The list owns each departure so offscreen items settle too. Selecting
/// an item again drops its clock without completing the removal.
Map<String, AnimationController> useUnreadExits(
  BuildContext context, {
  required Object visit,
  required Iterable<String> leaving,
  Set<String> immediate = const {},
  required bool reduce,
  required ValueChanged<String> onComplete,
}) {
  final exits = useMemoized(() => <String, AnimationController>{}, [visit]);
  final complete = useRef(onComplete)..value = onComplete;
  useEffect(
    () => () {
      for (final controller in exits.values) {
        controller.dispose();
      }
      exits.clear();
    },
    [exits],
  );
  useEffect(() {
    final ids = leaving.toSet();
    for (final id in exits.keys.toList()) {
      if (!ids.contains(id)) exits.remove(id)?.dispose();
    }
    for (final id in ids) {
      // Explicit reads have already had their gesture feedback. Skip the
      // grace period, including when a swipe overtakes a pending exit.
      final start = immediate.contains(id) ? UnreadExit._holdFraction : 0.0;
      final running = exits[id];
      if (running != null) {
        if (running.value >= start) continue;
        running.dispose();
      }
      final controller = AnimationController(
        value: start,
        vsync: Navigator.of(context),
        duration: reduce ? UnreadExit._hold : UnreadExit._total,
        animationBehavior: AnimationBehavior.preserve,
      );
      exits[id] = controller;
      void run() {
        if (exits[id] != controller) return;
        controller.forward().then((_) {
          if (controller.isCompleted && exits[id] == controller) {
            complete.value(id);
          }
        });
      }

      if (immediate.contains(id)) {
        // The read can rebuild the whole first section. Show its starting
        // layout before timing the slide, even when that frame runs long.
        WidgetsBinding.instance.addPostFrameCallback((_) => run());
      } else {
        run();
      }
    }
    return null;
  }, [exits, ...leaving.map((id) => (id, immediate.contains(id)))]);
  return exits;
}

/// Fade the row while the following rows slide up. Only a change of
/// selection waits 500 ms before starting the collapse.
class UnreadExit extends StatelessWidget {
  const UnreadExit({
    super.key,
    required this.animation,
    this.confirmation,
    required this.child,
  });
  static const collapseDuration = Duration(milliseconds: 300);
  static const collapseCurve = Curves.easeOutCubic;
  static const fadeCurve = Interval(0, .6);
  static const _hold = Duration(milliseconds: 500);
  static final _total = _hold + collapseDuration;
  static final _holdFraction = _hold.inMilliseconds / _total.inMilliseconds;

  /// Linear progress after the hold, shared with the incoming heading.
  static final collapseProgress = CurveTween(curve: Interval(_holdFraction, 1));

  final Animation<double> animation;

  /// Fit swipe feedback to the closing space. The original row only sizes it.
  final Widget? confirmation;
  final Widget child;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: animation,
    child: child,
    builder: (_, child) {
      final t = collapseProgress.transform(animation.value);
      final slot = Align(
        alignment: AlignmentDirectional.topStart,
        heightFactor: 1 - collapseCurve.transform(t),
        child: child,
      );
      return Opacity(
        opacity: 1 - fadeCurve.transform(t),
        child: confirmation == null
            ? ClipRect(
                clipBehavior: t == 0 ? Clip.none : Clip.hardEdge,
                child: slot,
              )
            : Stack(
                children: [
                  Opacity(opacity: 0, child: slot),
                  Positioned.fill(child: confirmation!),
                ],
              ),
      );
    },
  );
}
