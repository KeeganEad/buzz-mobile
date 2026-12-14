import 'package:buzz/shared/widgets/use_clock.dart';
import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime.utc(2026, 11, 1, 8, 30, 10);

  test('a boundary ahead is waited for', () {
    expect(
      clockDelay(now, DateTime.utc(2026, 11, 1, 9)),
      const Duration(minutes: 29, seconds: 50),
    );
  });

  test('a boundary already past waits for the next minute', () {
    // The second 1:30 on a fall-back night: the next local minute resolves
    // to the first 1:31, an hour back.
    expect(
      clockDelay(now, DateTime.utc(2026, 11, 1, 7, 31)),
      const Duration(seconds: 50),
    );
    expect(clockDelay(now, now), const Duration(seconds: 50));
  });

  testWidgets('a resume rebuilds only when the clock moved past its boundary', (
    tester,
  ) async {
    final sleep = _FakeSleep(tester, DateTime(2026, 6, 1, 23, 58, 10));
    await withClock(Clock(sleep.wall), () async {
      var minuteBuilds = 0;
      var dayBuilds = 0;
      late DateTime minute;
      late DateTime today;
      await tester.pumpWidget(
        Column(
          children: [
            HookBuilder(
              builder: (context) {
                minuteBuilds++;
                minute = useMinuteClock();
                return const SizedBox();
              },
            ),
            HookBuilder(
              builder: (context) {
                dayBuilds++;
                today = useToday();
                return const SizedBox();
              },
            ),
          ],
        ),
      );
      expect((minuteBuilds, dayBuilds), (1, 1));

      // Same minute, same day: nothing to change.
      await sleep.sleepFor(const Duration(seconds: 20));
      expect((minuteBuilds, dayBuilds), (1, 1));

      // Into the next minute, still the same day.
      await sleep.sleepFor(const Duration(minutes: 1));
      expect((minuteBuilds, dayBuilds), (2, 1));
      expect(minute.minute, 59);

      // Past midnight.
      await sleep.sleepFor(const Duration(minutes: 2));
      expect((minuteBuilds, dayBuilds), (3, 2));
      expect(today, DateTime(2026, 6, 2));
    });
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a wake before the boundary still turns at the boundary', (
    tester,
  ) async {
    final sleep = _FakeSleep(tester, DateTime(2026, 6, 1, 23, 58, 10));
    await withClock(Clock(sleep.wall), () async {
      var dayBuilds = 0;
      late DateTime today;
      await tester.pumpWidget(
        HookBuilder(
          builder: (context) {
            dayBuilds++;
            today = useToday();
            return const SizedBox();
          },
        ),
      );

      // Wakes at 23:59:50, with the midnight timer still 1:50 away.
      await sleep.sleepFor(const Duration(minutes: 1, seconds: 40));
      expect(dayBuilds, 1);
      await tester.pump(const Duration(seconds: 11));
      expect(dayBuilds, 2);
      expect(today, DateTime(2026, 6, 2));
    });
    await tester.pumpWidget(const SizedBox());
  });
}

/// A wall clock from [base] that a sleep moves while timers stand still.
class _FakeSleep {
  _FakeSleep(this.tester, this.base) : start = tester.binding.clock.now();

  final WidgetTester tester;
  final DateTime base;
  final DateTime start;
  var _asleep = Duration.zero;

  DateTime wall() =>
      base.add(tester.binding.clock.now().difference(start) + _asleep);

  Future<void> sleepFor(Duration duration) async {
    const away = [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ];
    for (final state in away) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pump();
    _asleep += duration;
    for (final state in [...away.reversed.skip(1), AppLifecycleState.resumed]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pump();
  }
}
