import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';

import '../theme/radii.dart';

AnimationController useSpringController() {
  final vsync = useSingleTickerProvider();
  final controller = useMemoized(
    () => AnimationController.unbounded(vsync: vsync),
  );
  useEffect(() => controller.dispose, [controller]);
  return controller;
}

/// The card and its chevron share unbounded progress so they can overshoot
/// either resting position. A second tap keeps the current velocity.
void animateExpansion(
  AnimationController controller, {
  required bool expanded,
  required bool reducedMotion,
}) {
  final target = expanded ? 1.0 : 0.0;
  if (reducedMotion) {
    controller.value = target;
    return;
  }
  controller.animateWith(
    SpringSimulation(
      MagneticStack.spring,
      controller.value,
      target,
      controller.velocity,
      snapToEnd: true,
    ),
  );
}

MagneticStack useMagneticStack() {
  final active = useSpringController();
  final adjacent = useSpringController();
  final gap = useSpringController();
  final corners = useAnimationController(
    duration: const Duration(milliseconds: 200),
    initialValue: 1,
  );
  final stack = useMemoized(
    () => MagneticStack._(active, adjacent, gap, corners),
  );
  useEffect(() => stack.dispose, [stack]);
  return stack;
}

typedef SwipeMotion = ({double offset, double gap, double reveal});

/// One drag for the entire feed, including the manual unread section.
/// Distances and velocities are positive toward the leading edge.
class MagneticStack extends ChangeNotifier {
  MagneticStack._(this.active, this.adjacent, this.gap, this._corners);
  // Android 16 QPR2 SystemUI MagneticNotificationRowManagerImpl.
  // https://android.googlesource.com/platform/frameworks/base/+/refs/heads/android16-qpr2-release/packages/SystemUI/src/com/android/systemui/statusbar/notification/stack/MagneticNotificationRowManagerImpl.kt
  // Give the read action more travel than the notification shade.
  static const detach = 88.0, reattach = 64.0, flick = 500.0;
  static const resistance = .5, follow = .12;
  static final breakFree = SpringDescription.withDampingRatio(
    mass: 1,
    stiffness: 800,
    ratio: .95,
  );
  static final reconnect = SpringDescription.withDampingRatio(
    mass: 1,
    stiffness: 850,
    ratio: .95,
  );
  static final recoil = SpringDescription.withDampingRatio(
    mass: 1,
    stiffness: 550,
    ratio: .6,
  );
  static final returnHome = SpringDescription.withDampingRatio(
    mass: 1,
    stiffness: 550,
    ratio: .52,
  );
  static final spring = SpringDescription.withDampingRatio(
    mass: 1,
    stiffness: 380,
    ratio: .8,
  );
  static final exit = SpringDescription.withDampingRatio(
    mass: 1,
    stiffness: 600,
    ratio: 1,
  );
  final AnimationController active, adjacent, gap;
  final AnimationController _corners;
  late final frames = Listenable.merge([this, active, adjacent, gap, _corners]);
  String? id;
  ({String id, String section})? exiting;
  int _gesture = 0;
  String? section;
  int index = -1;
  double travel = 0;
  bool detached = false, _settling = false, _reduced = false;
  // Gradually reduce tracking from 50% to 30% in the final 24 dp.
  // Thresholds use raw finger travel so the clicks stay in place.
  double get _dragOffset {
    if (detached) return travel;
    final endPull = (travel - reattach).clamp(0.0, detach - reattach);
    return travel * resistance - .1 * endPull * endPull / (detach - reattach);
  }

  double get offset => _settling ? active.value : _dragOffset + active.value;

  // A second drag reuses the same controllers. Freeze the departing row
  // at its current translation and height until that drag ends.
  SwipeMotion? _heldExit;
  SwipeMotion get _motion => (
    offset: offset,
    gap: gap.value,
    reveal: detached ? 1.0 : (travel / detach).clamp(0.0, 1.0),
  );

  SwipeMotion? motionFor(String key) {
    if (id == key) return _motion;
    return exiting?.id == key ? _heldExit : null;
  }

  // Every row samples the same spring, attenuated by its distance.
  double pullAt(int position, String rowSection) {
    final distance = (position - index).abs();
    if (section != rowSection || _reduced) return 0;
    return switch (distance) {
      1 => neighbor,
      2 => neighbor / 3,
      _ => 0,
    };
  }

  // SystemUI rounds a wider set than it translates. Preserve Buzz's
  // resting radii, including the outside corners of each section.
  static const _roundness = [1.0, .9, .7, .5];
  double _fromPull = 0, _fromGap = 0;
  bool _opening = false;
  double get _blend => Curves.fastOutSlowIn.transform(_corners.value);
  double get _pullShape {
    final target = _opening || _settling
        ? 0.0
        : (travel * resistance / detach).clamp(0.0, .5);
    return _fromPull + (target - _fromPull) * _blend;
  }

  double get _gapShape => _fromGap + ((_opening ? 1 : 0) - _fromGap) * _blend;

  void _transitionCorners(bool opening) {
    // A rapid reversal starts from the current shape, even mid-transition.
    _fromPull = _pullShape;
    _fromGap = _gapShape;
    _opening = opening;
    if (!_reduced) _corners.forward(from: 0);
  }

  BorderRadius cornersAt(int position, String rowSection, BorderRadius rest) {
    final delta = position - index;
    final distance = delta.abs();
    if (_reduced || rowSection != section || distance >= _roundness.length) {
      return rest;
    }
    final pulling = _pullShape * _roundness[distance];
    double edge(bool top) {
      final facing = top ? delta >= 0 : delta <= 0;
      if (distance == 3 && !facing) return 0;
      return Radii.extraLarge *
          (pulling + (distance <= 1 && facing ? _gapShape : 0));
    }

    return BorderRadius.vertical(
      top: Radius.circular(math.max(rest.topLeft.x, edge(true))),
      bottom: Radius.circular(math.max(rest.bottomLeft.x, edge(false))),
    );
  }

  Duration? _lastTime;
  double get neighbor => _settling || detached
      ? adjacent.value
      : math.min(travel, detach) * follow + adjacent.value;

  void _resetMotion() {
    detached = _settling = false;
    travel = active.value = adjacent.value = gap.value = 0;
  }

  bool begin(String key, int position, String rowSection, bool reduced) {
    // A second finger cannot steal a live drag. A new drag can interrupt
    // the previous release, whose action has already run.
    if (id != null && !_settling) return false;
    if (exiting?.id == key) return false;
    _gesture++;
    if (exiting != null) _heldExit = _motion;
    if (_settling) _resetMotion();
    _corners.value = 1;
    _opening = false;
    _lastTime = null;
    index = position;
    section = rowSection;
    id = key;
    _reduced = reduced;
    notifyListeners();
    return true;
  }

  void cancelRemovedRow(String key) {
    // Hook cleanup can run during layout or as the whole feed is disposed.
    // An interrupted swipe must never change the item's read state.
    final gesture = _gesture;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_alive && gesture == _gesture && id == key && !_settling) {
        release(0, 0, null);
      }
    });
  }

  void update(double distance, Duration? time) {
    if (_settling) return;
    final elapsed = time != null && _lastTime != null
        ? (time - _lastTime!).inMicroseconds
        : 0;
    final velocity = elapsed > 0 && elapsed < 100000
        ? ((distance - travel) * 1e6 / elapsed).clamp(-3000.0, 3000.0)
        : 0.0;
    _lastTime = time;
    travel = distance.clamp(0.0, double.infinity);
    final oldOffset = offset, oldNeighbor = neighbor;
    if (detached ? travel <= reattach : travel >= detach) {
      _transitionCorners(!detached);
      detached = !detached;
      HapticFeedback.lightImpact();
      // Decay only the difference so the finger can keep moving mid-spring.
      _move(
        active,
        oldOffset - _dragOffset,
        0,
        velocity,
        detached ? breakFree : reconnect,
      );
      _move(
        adjacent,
        oldNeighbor - (detached ? 0 : travel * follow),
        0,
        0,
        detached ? recoil : reconnect,
      );
    }
    notifyListeners();
  }

  TickerFuture _move(
    AnimationController c,
    double from,
    double to, [
    double velocity = 0,
    SpringDescription? spec,
    Tolerance? tolerance,
  ]) {
    c.value = _reduced ? to : from;
    if (_reduced || (from == to && velocity == 0)) {
      return TickerFuture.complete();
    }
    return c.animateWith(
      SpringSimulation(
        spec ?? (c == adjacent ? recoil : spring),
        from,
        to,
        velocity,
        snapToEnd: true,
        tolerance:
            tolerance ??
            (c == gap
                ? const Tolerance(distance: .005, velocity: .1)
                : const Tolerance(distance: .5, velocity: 12)),
      ),
    );
  }

  Future<void> release(
    double velocity,
    double width,
    VoidCallback? action, {
    bool staysInPlace = false,
  }) async {
    if (_settling) return;
    final gesture = _gesture;
    final commit =
        action != null &&
        (detached ? velocity > -flick : travel > 0 && velocity >= flick);
    final x = offset, n = neighbor;
    final dismiss = commit && !staysInPlace;
    if (!dismiss || !_opening) _transitionCorners(dismiss);
    _settling = true;
    // Keep a prior exit in its original section until the new finger
    // lifts. Regrouping sooner can unmount the row under that finger.
    _heldExit = null;
    final nextExit = dismiss && !_reduced ? (id: id!, section: section!) : null;
    if (exiting != nextExit) {
      exiting = nextExit;
      notifyListeners();
    }
    // The row may be recycled while the springs run. Commit on release.
    if (commit) action();
    _move(
      adjacent,
      n,
      0,
      detached ? adjacent.velocity : velocity * follow,
      recoil,
    );
    try {
      await _move(
        active,
        x,
        // Aim beyond the edge. Start closing the gap once the trailing
        // edge clears the viewport, without waiting for an invisible tail.
        dismiss ? width * 1.08 : 0,
        dismiss
            ? velocity.clamp(detached ? 2000.0 : 0.0, 4000.0)
            : velocity.clamp(-500, 500),
        dismiss ? exit : returnHome,
        dismiss
            ? Tolerance(distance: width * .08, velocity: double.infinity)
            : null,
      ).orCancel;
      if (!_alive || gesture != _gesture) return;
      if (dismiss) {
        _transitionCorners(false);
        await _move(gap, 0, 1, 0, exit).orCancel;
      }
      if (!_alive || gesture != _gesture) return;
      exiting = null;
      id = null;
      index = -1;
      section = null;
      _resetMotion();
      notifyListeners();
    } on TickerCanceled {
      // The feed was disposed or a new drag interrupted the animation.
    }
  }

  bool _alive = true;
  @override
  void dispose() {
    _alive = false;
    super.dispose();
  }
}
