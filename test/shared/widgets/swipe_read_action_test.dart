import 'dart:async';

import 'package:buzz/shared/theme/buzz_icons.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/widgets/swipe_read_action.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Widget row({
    TextDirection direction = TextDirection.ltr,
    VoidCallback? onMarkRead,
  }) => Directionality(
    textDirection: direction,
    child: SizedBox(
      width: 360,
      height: 44,
      child: SwipeReadAction(
        isRead: false,
        contentPadding: const EdgeInsets.symmetric(horizontal: Grid.gutter),
        actionKey: const ValueKey('action'),
        backgroundKey: const ValueKey('background'),
        onMarkRead: onMarkRead ?? () {},
        onMarkUnread: () {},
        child: const SizedBox.expand(
          key: ValueKey('row'),
          child: ColoredBox(color: Colors.white),
        ),
      ),
    ),
  );

  // Mail's swipe: the row slides toward its trailing side and rests open on
  // an icon-only action at its leading edge, in either text direction.
  for (final direction in TextDirection.values) {
    testWidgets('a ${direction.name} swipe rests open on a leading icon', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: row(direction: direction),
            ),
          ),
        ),
      );
      final toTrailing = direction == TextDirection.ltr ? 1.0 : -1.0;
      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(SwipeReadAction)),
      );
      for (var step = 1; step <= 8; step++) {
        await gesture.moveBy(
          Offset(10 * toTrailing, 0),
          timeStamp: Duration(milliseconds: step * 50),
        );
        await tester.pump();
      }
      await gesture.up(timeStamp: const Duration(milliseconds: 1000));
      await tester.pumpAndSettle();

      final action = tester.getRect(find.byKey(const ValueKey('action')));
      final icon = tester.getRect(
        find.descendant(
          of: find.byKey(const ValueKey('action')),
          matching: find.byType(Icon),
        ),
      );
      final rowRect = tester.getRect(find.byKey(const ValueKey('row')));
      expect(action.width, Grid.xl);
      expect(icon.width, Grid.inventoryIconSize);
      // The icon lines up with the row's content inset.
      const pillStart = Grid.gutter - (Grid.xl - Grid.inventoryIconSize) / 2;
      const rest = pillStart + Grid.xl + Grid.half;
      if (direction == TextDirection.ltr) {
        expect(icon.left, Grid.gutter);
        expect(rowRect.left, closeTo(rest, .01));
      } else {
        expect(icon.right, 360 - Grid.gutter);
        expect(rowRect.right, closeTo(360 - rest, .01));
      }
      expect(find.text('Mark as read'), findsNothing);
      expect(find.bySemanticsLabel('Mark as read'), findsOneWidget);
      expect(tester.takeException(), isNull);
      semantics.dispose();
    });
  }

  testWidgets('the pill is exactly the revealed strip while it settles', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: Scaffold(
          body: Align(alignment: Alignment.topLeft, child: row()),
        ),
      ),
    );
    Future<void> checkSettle(Offset drag) async {
      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(SwipeReadAction)),
      );
      for (var step = 1; step <= 6; step++) {
        await gesture.moveBy(
          drag,
          timeStamp: Duration(milliseconds: step * 50),
        );
        await tester.pump();
      }
      await gesture.up(timeStamp: const Duration(milliseconds: 1000));
      var midSettle = false;
      for (var frame = 0; frame < 12; frame++) {
        await tester.pump(const Duration(milliseconds: 16));
        final revealed = tester
            .getTopLeft(find.byKey(const ValueKey('row')))
            .dx;
        final pill = find.byKey(const ValueKey('background'));
        if (revealed == 0) {
          expect(pill, findsNothing);
          continue;
        }
        expect(tester.getSize(pill).width, moreOrLessEquals(revealed));
        midSettle = true;
      }
      expect(midSettle, isTrue);
      await tester.pumpAndSettle();
    }

    // Settling open from a long drag, then closed from a short one back.
    await checkSettle(const Offset(20, 0));
    expect(
      tester.getTopLeft(find.byKey(const ValueKey('row'))).dx,
      closeTo(
        Grid.gutter -
            (Grid.xl - Grid.inventoryIconSize) / 2 +
            Grid.xl +
            Grid.half,
        .01,
      ),
    );
    await checkSettle(const Offset(-8, 0));
    expect(tester.getTopLeft(find.byKey(const ValueKey('row'))).dx, 0);
  });

  group('a closing action is an inert leftover', () {
    // Rows whose read state follows their toggles, with a switch to flip it
    // from outside, as a read elsewhere would.
    late List<int> toggles;
    late List<bool> read;
    late StateSetter refresh;
    Future<void> pumpRows(WidgetTester tester, int count) async {
      toggles = List.filled(count, 0);
      read = List.filled(count, false);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                refresh = setState;
                // A vertical drag claims touches, as a scrolling list would.
                return GestureDetector(
                  onVerticalDragStart: (_) {},
                  child: Column(
                    children: [
                      for (var i = 0; i < count; i++)
                        SizedBox(
                          width: 360,
                          height: 44,
                          child: SwipeReadAction(
                            key: ValueKey('row-$i'),
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: Grid.gutter,
                            ),
                            backgroundKey: ValueKey('background-$i'),
                            isRead: read[i],
                            onMarkRead: () => setState(() {
                              toggles[i]++;
                              read[i] = true;
                            }),
                            onMarkUnread: () => setState(() {
                              toggles[i]++;
                              read[i] = false;
                            }),
                            child: const SizedBox.expand(
                              child: ColoredBox(color: Colors.white),
                            ),
                          ),
                        ),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      );
    }

    Finder pill(int i) => find.byKey(ValueKey('background-$i'));
    IconData? pillIcon(WidgetTester tester, int i) => tester
        .widget<Icon>(find.descendant(of: pill(i), matching: find.byType(Icon)))
        .icon;

    /// Pumps the close frame by frame, tapping the pill and checking its icon
    /// stays [icon] while any of it shows.
    Future<void> expectInertClose(
      WidgetTester tester,
      int i,
      IconData icon,
    ) async {
      var frames = 0;
      while (pill(i).evaluate().isNotEmpty) {
        // The icon shows until the action narrows past it.
        final icons = find.descendant(of: pill(i), matching: find.byType(Icon));
        if (icons.evaluate().isNotEmpty) expect(pillIcon(tester, i), icon);
        await tester.tapAt(tester.getCenter(pill(i)));
        await tester.pump(const Duration(milliseconds: 16));
        frames++;
      }
      expect(frames, greaterThan(1));
    }

    testWidgets('after a full-swipe commit', (tester) async {
      await pumpRows(tester, 1);
      final gesture = await tester.startGesture(
        tester.getCenter(find.byKey(const ValueKey('row-0'))),
      );
      for (var step = 1; step <= 15; step++) {
        await gesture.moveBy(
          const Offset(20, 0),
          timeStamp: Duration(milliseconds: step * 50),
        );
        await tester.pump();
      }
      expect(pillIcon(tester, 0), BuzzIcons.mailOpen);
      await gesture.up(timeStamp: const Duration(milliseconds: 1600));
      await tester.pump(const Duration(milliseconds: 16));
      expect(toggles.single, 1);
      expect(read.single, isTrue);
      await expectInertClose(tester, 0, BuzzIcons.mailOpen);
      await tester.pumpAndSettle();
      expect(toggles.single, 1);
    });

    testWidgets('after another row takes over', (tester) async {
      await pumpRows(tester, 2);
      Future<TestGesture> swipe(int i, {int pointer = 1}) async {
        final gesture = await tester.startGesture(
          tester.getCenter(find.byKey(ValueKey('row-$i'))),
          pointer: pointer,
        );
        for (var step = 1; step <= 8; step++) {
          await gesture.moveBy(
            const Offset(10, 0),
            timeStamp: Duration(milliseconds: step * 50),
          );
          await tester.pump();
        }
        return gesture;
      }

      final first = await swipe(0);
      await first.up(timeStamp: const Duration(milliseconds: 1000));
      await tester.pumpAndSettle();
      expect(pillIcon(tester, 0), BuzzIcons.mailOpen);
      final second = await swipe(1, pointer: 2);
      // A read elsewhere lands while the first row eases shut.
      refresh(() => read[0] = true);
      await expectInertClose(tester, 0, BuzzIcons.mailOpen);
      expect(toggles, [0, 0]);
      await second.up(timeStamp: const Duration(milliseconds: 1000));
      await tester.pumpAndSettle();
    });

    Future<TestGesture> swipeOpen(
      WidgetTester tester,
      int i,
      int pointer,
    ) async {
      final gesture = await tester.startGesture(
        tester.getCenter(find.byKey(ValueKey('row-$i'))),
        pointer: pointer,
      );
      for (var step = 1; step <= 8; step++) {
        await gesture.moveBy(
          const Offset(10, 0),
          timeStamp: Duration(milliseconds: step * 50),
        );
        await tester.pump();
      }
      return gesture;
    }

    testWidgets('Enter on a focused action does nothing once it closes', (
      tester,
    ) async {
      await pumpRows(tester, 2);
      final first = await swipeOpen(tester, 0, 1);
      await first.up(timeStamp: const Duration(milliseconds: 1000));
      await tester.pumpAndSettle();
      final focus = Focus.of(
        tester.element(
          find.descendant(of: pill(0), matching: find.byType(Icon)),
        ),
      )..requestFocus();
      await tester.pump();
      expect(focus.hasFocus, isTrue);
      final second = await swipeOpen(tester, 1, 2);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump(const Duration(milliseconds: 16));
      expect(pill(0), findsOneWidget);
      expect(toggles, [0, 0]);
      expect(read, [false, false]);
      await second.up(timeStamp: const Duration(milliseconds: 1000));
      await tester.pumpAndSettle();
      expect(toggles, [0, 0]);
    });

    testWidgets('a finger held on the action through a takeover', (
      tester,
    ) async {
      await pumpRows(tester, 2);
      final first = await swipeOpen(tester, 0, 1);
      await first.up(timeStamp: const Duration(milliseconds: 1000));
      await tester.pumpAndSettle();
      final held = await tester.startGesture(
        tester.getCenter(pill(0)),
        pointer: 3,
      );
      await tester.pump();
      final second = await swipeOpen(tester, 1, 2);
      expect(pill(0), findsOneWidget);
      await held.up();
      await tester.pump(const Duration(milliseconds: 16));
      expect(toggles, [0, 0]);
      expect(read, [false, false]);
      await second.up(timeStamp: const Duration(milliseconds: 1000));
      await tester.pumpAndSettle();
      expect(toggles, [0, 0]);
    });

    testWidgets('a cancelled drag closes with the current look', (
      tester,
    ) async {
      await pumpRows(tester, 1);
      final first = await swipeOpen(tester, 0, 1);
      await first.up(timeStamp: const Duration(milliseconds: 1000));
      await tester.pumpAndSettle();
      // A read elsewhere lands while the row rests open.
      refresh(() => read[0] = true);
      await tester.pump();
      expect(pillIcon(tester, 0), BuzzIcons.mail);
      // A touch on the row that a vertical drag claims cancels the swipe.
      final touch = await tester.startGesture(
        tester.getCenter(find.byKey(const ValueKey('row-0'))),
      );
      await touch.moveBy(const Offset(0, 40));
      await tester.pump();
      await expectInertClose(tester, 0, BuzzIcons.mail);
      await touch.up();
      await tester.pumpAndSettle();
      expect(toggles.single, 0);
      expect(read.single, isTrue);
    });
  });

  testWidgets('a full swipe toward the trailing edge commits', (tester) async {
    var marked = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: row(onMarkRead: () => marked++),
          ),
        ),
      ),
    );
    await tester.drag(find.byType(SwipeReadAction), const Offset(300, 0));
    await tester.pumpAndSettle();
    expect(marked, 1);
    // A swipe toward the leading edge does nothing.
    await tester.drag(find.byType(SwipeReadAction), const Offset(-300, 0));
    await tester.pumpAndSettle();
    expect(marked, 1);
    expect(find.byKey(const ValueKey('action')), findsNothing);
  });

  testWidgets('the iOS back swipe from the leading edge still pops', (
    tester,
  ) async {
    var marked = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light().copyWith(platform: TargetPlatform.iOS),
        home: const Scaffold(body: Text('Root')),
      ),
    );
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: row(onMarkRead: () => marked++),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Root'), findsNothing);

    final start = Offset(
      Grid.half,
      tester.getCenter(find.byType(SwipeReadAction)).dy,
    );
    final gesture = await tester.startGesture(start);
    for (var step = 1; step <= 60; step++) {
      await gesture.moveBy(const Offset(10, 0));
      await tester.pump();
    }
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.text('Root'), findsOneWidget);
    expect(marked, 0);
  });

  testWidgets('swiping a row closes the one already open', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: Scaffold(
          body: Column(
            children: [
              for (final id in ['first', 'second'])
                SizedBox(
                  width: 360,
                  height: 44,
                  child: SwipeReadAction(
                    key: ValueKey(id),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: Grid.gutter,
                    ),
                    actionKey: ValueKey('$id-action'),
                    isRead: false,
                    onMarkRead: () {},
                    onMarkUnread: () {},
                    child: const SizedBox.expand(
                      child: ColoredBox(color: Colors.white),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
    // A short, slow swipe rests open on the action.
    Future<void> openRow(String id) async {
      final gesture = await tester.startGesture(
        tester.getCenter(find.byKey(ValueKey(id))),
      );
      for (var step = 1; step <= 10; step++) {
        await gesture.moveBy(
          const Offset(10, 0),
          timeStamp: Duration(milliseconds: step * 50),
        );
        await tester.pump();
      }
      await gesture.up(timeStamp: const Duration(milliseconds: 1000));
      await tester.pumpAndSettle();
    }

    await openRow('first');
    expect(find.byKey(const ValueKey('first-action')), findsOneWidget);
    await openRow('second');
    expect(find.byKey(const ValueKey('second-action')), findsOneWidget);
    expect(find.byKey(const ValueKey('first-action')), findsNothing);
  });

  testWidgets('a swipe another row took over neither reopens nor commits', (
    tester,
  ) async {
    final marked = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: Scaffold(
          body: Column(
            children: [
              for (final id in ['first', 'second'])
                SizedBox(
                  width: 360,
                  height: 44,
                  child: SwipeReadAction(
                    key: ValueKey(id),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: Grid.gutter,
                    ),
                    actionKey: ValueKey('$id-action'),
                    backgroundKey: ValueKey('$id-background'),
                    isRead: false,
                    onMarkRead: () => marked.add(id),
                    onMarkUnread: () {},
                    child: SizedBox.expand(
                      key: ValueKey('$id-row'),
                      child: const ColoredBox(color: Colors.white),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
    Future<TestGesture> startSwipe(String id, int pointer) async {
      final gesture = await tester.startGesture(
        tester.getCenter(find.byKey(ValueKey(id))),
        pointer: pointer,
      );
      for (var step = 1; step <= 8; step++) {
        await gesture.moveBy(const Offset(10, 0));
        await tester.pump();
      }
      return gesture;
    }

    final first = await startSwipe('first', 1);
    double firstOffset() =>
        tester.getTopLeft(find.byKey(const ValueKey('first-row'))).dx;
    final opened = firstOffset();
    final second = await startSwipe('second', 2);
    // The taken-over row eases shut, its pill shrinking with it.
    var easing = false;
    for (var frame = 0; frame < 12; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
      final revealed = firstOffset();
      final pill = find.byKey(const ValueKey('first-background'));
      if (revealed == 0) {
        expect(pill, findsNothing);
        continue;
      }
      expect(tester.getSize(pill).width, moreOrLessEquals(revealed));
      if (revealed < opened) easing = true;
    }
    expect(easing, isTrue);
    expect(firstOffset(), 0);
    // The first finger carries on far past the commit point and lets go.
    for (var step = 1; step <= 30; step++) {
      await first.moveBy(const Offset(10, 0));
      await tester.pump();
    }
    await first.up();
    await tester.pumpAndSettle();
    expect(marked, isEmpty);
    expect(find.byKey(const ValueKey('first-action')), findsNothing);
    await second.up();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('second-action')), findsOneWidget);
    expect(marked, isEmpty);
  });

  testWidgets('scrolling the list closes the open row from any row', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: Scaffold(
          body: ListView(
            children: [
              for (final id in ['first', 'second', 'third'])
                SizedBox(
                  height: 120,
                  child: SwipeReadAction(
                    key: ValueKey(id),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: Grid.gutter,
                    ),
                    actionKey: ValueKey('$id-action'),
                    isRead: false,
                    onMarkRead: () {},
                    onMarkUnread: () {},
                    child: const SizedBox.expand(
                      child: ColoredBox(color: Colors.white),
                    ),
                  ),
                ),
              const SizedBox(height: 1200),
            ],
          ),
        ),
      ),
    );
    final open = await tester.startGesture(
      tester.getCenter(find.byKey(const ValueKey('first'))),
    );
    for (var step = 1; step <= 10; step++) {
      await open.moveBy(
        const Offset(10, 0),
        timeStamp: Duration(milliseconds: step * 50),
      );
      await tester.pump();
    }
    await open.up(timeStamp: const Duration(milliseconds: 1000));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('first-action')), findsOneWidget);

    // The scroll starts on another row.
    await tester.drag(
      find.byKey(const ValueKey('third')),
      const Offset(0, -60),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('first-action')), findsNothing);
  });

  group('a flick toward closed always closes', () {
    // Drags [travel] toward the trailing edge slowly, then flicks back
    // [flick] quickly before lifting.
    Future<void> openThenFlickBack(
      WidgetTester tester, {
      required double travel,
      required double flick,
      required List<int> marked,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: row(onMarkRead: () => marked.add(1)),
            ),
          ),
        ),
      );
      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(SwipeReadAction)),
      );
      var at = 0;
      for (var moved = 0.0; moved < travel; moved += 10) {
        at += 50;
        await gesture.moveBy(
          const Offset(10, 0),
          timeStamp: Duration(milliseconds: at),
        );
        await tester.pump();
      }
      for (var step = 0; step < 4; step++) {
        at += 8;
        await gesture.moveBy(
          Offset(-flick / 4, 0),
          timeStamp: Duration(milliseconds: at),
        );
        await tester.pump();
      }
      await gesture.up(timeStamp: Duration(milliseconds: at + 8));
      await tester.pumpAndSettle();
    }

    testWidgets('from resting open', (tester) async {
      final marked = <int>[];
      // About the resting width, so the row ends at over half of it.
      await openThenFlickBack(tester, travel: 60, flick: 20, marked: marked);
      expect(find.byKey(const ValueKey('action')), findsNothing);
      expect(marked, isEmpty);
    });

    testWidgets('from past the commit point', (tester) async {
      final marked = <int>[];
      await openThenFlickBack(tester, travel: 260, flick: 20, marked: marked);
      expect(find.byKey(const ValueKey('action')), findsNothing);
      expect(marked, isEmpty);
    });
  });

  testWidgets('an instant jump of the list closes the open row', (
    tester,
  ) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: Scaffold(
          body: ListView(
            controller: controller,
            children: [
              SizedBox(
                height: 120,
                child: SwipeReadAction(
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: Grid.gutter,
                  ),
                  actionKey: const ValueKey('action'),
                  isRead: false,
                  onMarkRead: () {},
                  onMarkUnread: () {},
                  child: const SizedBox.expand(
                    child: ColoredBox(color: Colors.white),
                  ),
                ),
              ),
              const SizedBox(height: 1200),
            ],
          ),
        ),
      ),
    );
    final open = await tester.startGesture(
      tester.getCenter(find.byType(SwipeReadAction)),
    );
    for (var step = 1; step <= 10; step++) {
      await open.moveBy(
        const Offset(10, 0),
        timeStamp: Duration(milliseconds: step * 50),
      );
      await tester.pump();
    }
    await open.up(timeStamp: const Duration(milliseconds: 1000));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('action')), findsOneWidget);

    // A layout change that leaves the list where it is keeps the row open.
    await tester.binding.setSurfaceSize(const Size(700, 600));
    await tester.pumpAndSettle();
    addTearDown(() => tester.binding.setSurfaceSize(null));
    expect(find.byKey(const ValueKey('action')), findsOneWidget);

    controller.jumpTo(0.5);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('action')), findsNothing);
  });
}
