import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';

/// The current time, rebuilding the widget at the start of each minute, for
/// labels that change with the time and nothing else.
DateTime useMinuteClock() =>
    _useClockUntil((now) => now.add(_untilNextMinute(now)));

/// Today's local date, rebuilding the widget at local midnight, for Today and
/// Yesterday labels.
DateTime useToday() => DateUtils.dateOnly(
  _useClockUntil((now) => DateTime(now.year, now.month, now.day + 1)),
);

DateTime _useClockUntil(DateTime Function(DateTime now) next) {
  final now = clock.now();
  final at = next(now);
  final ticks = useState(0);
  useEffect(() {
    void tick() => ticks.value++;
    var timer = Timer(clockDelay(now, at), tick);
    // Timers stop while the device sleeps, so check the boundary again on
    // resume: rebuild when it has moved, or else wait the rest of the way.
    final lifecycle = AppLifecycleListener(
      onResume: () {
        final current = clock.now();
        if (next(current) != at) return tick();
        timer.cancel();
        timer = Timer(clockDelay(current, at), tick);
      },
    );
    return () {
      timer.cancel();
      lifecycle.dispose();
    };
  }, [at, ticks.value]);
  return now;
}

/// How long to wait from [now] until [at]. A local time that a daylight
/// saving change skips or repeats can resolve to the past; that waits for the
/// next minute instead of firing at once, again and again.
@visibleForTesting
Duration clockDelay(DateTime now, DateTime at) {
  final delay = at.difference(now);
  return delay > Duration.zero ? delay : _untilNextMinute(now);
}

Duration _untilNextMinute(DateTime now) => Duration(
  microseconds:
      Duration.microsecondsPerMinute -
      now.microsecondsSinceEpoch % Duration.microsecondsPerMinute,
);
