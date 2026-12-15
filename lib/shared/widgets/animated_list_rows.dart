import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';

/// How a list row is moving: joining the list, leaving it, or neither.
enum RowMotion { none, entering, leaving }

const _rowMotionDuration = Duration(milliseconds: 250);

/// More changes than this at once (a community switch, a filter, a first
/// load) replace the list without animating.
const _maxAnimatedRowChanges = 3;

/// [rows] with motion for the rows that just joined or left them.
///
/// A row that left stays at its old place, marked [RowMotion.leaving], while
/// [AnimatedListRow] collapses it; a row that joined is marked
/// [RowMotion.entering] while it grows in. Rows are matched by [idOf]; rows
/// without an ID never animate. Under Reduce Motion, or when more than a few
/// rows change at once, rows join and leave without motion.
///
/// Each build compares [rows] with the previous ones, so it costs one pass
/// over both lists.
List<({T row, RowMotion motion})> useAnimatedRows<T>(
  List<T> rows,
  Object? Function(T) idOf,
) {
  final context = useContext();
  final reduceMotion =
      MediaQuery.disableAnimationsOf(context) ||
      View.of(context).platformDispatcher.accessibilityFeatures.reduceMotion;
  final previous = useRef<List<T>?>(null);
  final leaving = useRef(<Object, ({T row, int index})>{});
  final entering = useRef(<Object>{});
  final timers = useRef(<Object, Timer>{});
  final expired = useState(0);
  useEffect(
    () => () {
      for (final timer in timers.value.values) {
        timer.cancel();
      }
    },
    const [],
  );

  void settleLater(Object id) {
    timers.value.remove(id)?.cancel();
    timers.value[id] = Timer(_rowMotionDuration, () {
      timers.value.remove(id);
      leaving.value.remove(id);
      entering.value.remove(id);
      expired.value++;
    });
  }

  final before = previous.value;
  previous.value = rows;
  // A list filling in for the first time (after loading) appears at once.
  if (before != null && before.isNotEmpty && !identical(before, rows)) {
    final now = {for (final row in rows) ?idOf(row)};
    final was = {for (final row in before) ?idOf(row)};
    leaving.value.removeWhere((id, _) => now.contains(id));
    final gone = [
      for (final (index, row) in before.indexed)
        if (idOf(row) case final id? when !now.contains(id)) (id, row, index),
    ];
    final added = now.difference(was);
    if (reduceMotion || gone.length + added.length > _maxAnimatedRowChanges) {
      for (final id in [...leaving.value.keys, ...entering.value]) {
        timers.value.remove(id)?.cancel();
      }
      leaving.value.clear();
      entering.value.clear();
    } else {
      for (final (id, row, index) in gone) {
        leaving.value[id] = (row: row, index: index);
        entering.value.remove(id);
        settleLater(id);
      }
      for (final id in added) {
        entering.value.add(id);
        settleLater(id);
      }
    }
  }

  final shown = [
    for (final row in rows)
      (
        row: row,
        motion: entering.value.contains(idOf(row))
            ? RowMotion.entering
            : RowMotion.none,
      ),
  ];
  final departing = leaving.value.values.toList()
    ..sort((a, b) => a.index.compareTo(b.index));
  for (final (:row, :index) in departing) {
    shown.insert(index.clamp(0, shown.length), (
      row: row,
      motion: RowMotion.leaving,
    ));
  }
  return shown;
}

/// Key for the [AnimatedListRow] around the row with id [value]. Its own type,
/// so it never collides with the key the row itself carries.
final class AnimatedRowKey extends ValueKey<Object?> {
  const AnimatedRowKey(super.value);
}

/// Grows [child] in, or collapses and fades it out, as [motion] says. A
/// leaving row ignores touches and is hidden from screen readers.
class AnimatedListRow extends HookWidget {
  const AnimatedListRow({super.key, required this.motion, required this.child});

  final RowMotion motion;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final controller = useAnimationController(
      duration: _rowMotionDuration,
      initialValue: motion == RowMotion.entering ? 0 : 1,
    );
    useEffect(() {
      switch (motion) {
        case RowMotion.leaving:
          controller.reverse();
        case RowMotion.entering:
          controller.forward();
        // Once its motion ends, the row is fully shown, even if frames were
        // skipped along the way.
        case RowMotion.none:
          controller.value = 1;
      }
      return null;
    }, [motion]);
    final leaving = motion == RowMotion.leaving;
    return AnimatedBuilder(
      animation: controller,
      child: IgnorePointer(
        ignoring: leaving,
        child: ExcludeSemantics(excluding: leaving, child: child),
      ),
      // The same widgets at rest keep the row's state; they only clip and
      // fade while moving.
      builder: (context, child) {
        final value = controller.value;
        return ClipRect(
          clipBehavior: value < 1 ? Clip.hardEdge : Clip.none,
          child: Align(
            alignment: Alignment.topCenter,
            heightFactor: Curves.easeInOut.transform(value),
            child: Opacity(opacity: value, child: child),
          ),
        );
      },
    );
  }
}
