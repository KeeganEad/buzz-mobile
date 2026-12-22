import 'package:buzz/shared/widgets/magnetic_stack.dart';
import 'package:buzz/shared/widgets/expressive_list.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/widgets/inbox_read_swipe.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'a feed refresh during a swipe releases the stack for the next drag',
    (tester) async {
      final rows = ValueNotifier(['first', 'moving', 'last']);
      addTearDown(rows.dispose);
      final actions = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(
            body: HookBuilder(
              builder: (context) {
                final group = useMagneticStack();
                final items = useValueListenable(rows);
                return Column(
                  children: [
                    for (final (index, id) in items.indexed)
                      KeyedSubtree(
                        key: ValueKey(index),
                        child: InboxReadSwipe(
                          key: ValueKey(id),
                          id: id,
                          stack: group,
                          position: index,
                          section: 'Unread',
                          segmentRadius: segmentCorners(
                            index == 0,
                            index == items.length - 1,
                          ),
                          segmentColor: Colors.white,
                          onAction: () => actions.add(id),
                          child: SizedBox(
                            key: ValueKey('content-$id'),
                            height: 80,
                          ),
                        ),
                      ),
                  ],
                );
              },
            ),
          ),
        ),
      );
      final moving = find.byKey(const ValueKey('content-moving'));
      final origin = tester.getTopLeft(moving).dx;
      final drag = await tester.startGesture(tester.getCenter(moving));
      await drag.moveBy(const Offset(-50, 0));
      await tester.pump();
      expect(tester.getTopLeft(moving).dx, origin - 25);
      rows.value = ['moving', 'last'];
      await tester.pumpAndSettle();
      await drag.up();
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(moving).dx, origin);
      expect(actions, isEmpty);
      final next = await tester.startGesture(tester.getCenter(moving));
      await next.moveBy(const Offset(-50, 0));
      await tester.pump();
      expect(tester.getTopLeft(moving).dx, origin - 25);
      // A pointer cancellation after detaching still ends the drag in Flutter.
      await next.moveBy(const Offset(-50, 0));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(moving).dx, closeTo(origin - 100, .1));
      await next.cancel();
      await tester.pumpAndSettle();
      expect(actions, isEmpty);

      // Scrolling an accepted swipe out of the sliver cannot undo the mark.
      final accepted = await tester.startGesture(tester.getCenter(moving));
      await accepted.moveBy(const Offset(-100, 0));
      await tester.pump();
      await accepted.up();
      rows.value = ['last'];
      await tester.pump();
      expect(actions, ['moving']);
      // The manual unread row has disappeared, but its exit is still running.
      final last = find.byKey(const ValueKey('content-last'));
      final followUp = await tester.startGesture(tester.getCenter(last));
      await followUp.moveBy(const Offset(-100, 0));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(last).dx, closeTo(origin - 100, .1));
      await followUp.up();
      await tester.pumpAndSettle();
      expect(actions, ['moving', 'last']);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets('a short card fills a narrow row and stays mounted when read', (
    tester,
  ) async {
    Future<void> showCard(bool read) => tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 320,
              child: InboxReadSwipe(
                id: 'short',
                fadeOnRead: true,
                isRead: read,
                onAction: () {},
                child: const Card(
                  key: ValueKey('card'),
                  margin: EdgeInsets.zero,
                  child: Text('ok'),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    await showCard(false);
    final card = tester.element(find.byType(Card));
    await showCard(true);
    expect(tester.element(find.byType(Card)), same(card));
    expect(tester.getSize(find.byKey(const ValueKey('card'))).width, 320);
  });

  testWidgets(
    'Android row rounds, rebounds and signals only at the threshold',
    (tester) async {
      final haptics = <Object?>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'HapticFeedback.vibrate') {
          haptics.add(call.arguments);
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      var actions = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(
            body: HookBuilder(
              builder: (context) {
                final stack = useMagneticStack();
                return Column(
                  children: [
                    for (var i = 0; i < 8; i++)
                      InboxReadSwipe(
                        id: 'activity-$i',
                        stack: stack,
                        position: i,
                        section: i < 7 ? 'Unread' : 'Today',
                        segmentRadius: segmentCorners(i == 0 || i == 7, i >= 6),
                        segmentColor: Colors.white,
                        onAction: () => actions++,
                        child: SizedBox(key: ValueKey(i), height: 70),
                      ),
                  ],
                );
              },
            ),
          ),
        ),
      );
      Finder row(int i) => find.byKey(ValueKey(i));
      double left(int i) => tester.getTopLeft(row(i)).dx;
      BorderRadius shape(int i) =>
          tester
                  .widget<Material>(
                    find
                        .ancestor(of: row(i), matching: find.byType(Material))
                        .first,
                  )
                  .borderRadius!
              as BorderRadius;
      const outer = Radius.circular(Radii.control);
      const inner = Radius.circular(Radii.xs);
      expect(shape(0), const BorderRadius.vertical(top: outer, bottom: inner));
      expect(shape(1), const BorderRadius.all(inner));
      expect(shape(6), const BorderRadius.vertical(top: inner, bottom: outer));
      expect(shape(7), const BorderRadius.all(outer));

      final origin = left(3);
      Future<TestGesture> start() =>
          tester.startGesture(tester.getCenter(row(3)));
      final short = await start();
      await short.moveBy(const Offset(-50, 0));
      await tester.pump();
      expect(left(3), closeTo(origin - 25, .1));
      for (final i in [1, 5]) {
        expect(left(i), closeTo(origin - 2, .1));
      }
      for (final i in [0, 6]) {
        expect(left(i), origin);
      }
      for (final i in [2, 4]) {
        expect(left(i), closeTo(origin - 6, .1));
        expect(
          (i == 2 ? shape(i).bottomLeft : shape(i).topLeft).x,
          greaterThan(Radii.xs),
        );
      }
      await short.up();
      await tester.pumpAndSettle();
      expect(left(3), origin);
      expect(actions, 0);
      expect(haptics, isEmpty);
      // Swipe the second of five. The fifth must stay anchored.
      final second = await tester.startGesture(tester.getCenter(row(1)));
      await second.moveBy(const Offset(-50, 0));
      await tester.pump();
      expect(
        [for (int i = 0; i < 5; i++) origin - left(i)],
        [6.0, 25.0, 6.0, 2.0, 0.0],
      );
      await second.moveBy(const Offset(-32, 0));
      await tester.pump();
      expect(left(4), origin);
      expect(shape(4).topLeft.x, closeTo(6.52, .01));
      expect(shape(4).bottomLeft, inner);
      expect(shape(5), const BorderRadius.all(inner));
      expect(shape(0).topLeft, outer);
      expect(shape(2).topLeft.x, greaterThan(shape(3).topLeft.x));
      expect(shape(3).topLeft.x, greaterThan(shape(4).topLeft.x));
      await second.cancel();
      await tester.pumpAndSettle();
      final unaffected = [
        for (final i in [0, 1, 2, 7])
          tester.element(
            find.ancestor(of: row(i), matching: find.byType(Material)).first,
          ),
      ];
      var rebuilds = 0;
      final previous = debugOnRebuildDirtyWidget;
      addTearDown(() => debugOnRebuildDirtyWidget = previous);
      debugOnRebuildDirtyWidget = (element, _) {
        if (unaffected.contains(element)) rebuilds++;
      };
      final boundary = await tester.startGesture(tester.getCenter(row(6)));
      await boundary.moveBy(const Offset(-50, 0));
      await tester.pump();
      expect(shape(7), const BorderRadius.all(outer));
      expect(left(7), origin, reason: 'Today stays still beside Unread');
      expect(left(2), origin);
      expect(left(1), origin, reason: 'Five rows away stays still');
      expect(left(0), origin);
      await boundary.cancel();
      await tester.pumpAndSettle();
      debugOnRebuildDirtyWidget = previous;
      expect(rebuilds, 0, reason: 'Only neighbors in the same section move');
      final reverse = await start();
      await reverse.moveBy(const Offset(-72, 0));
      await tester.pumpAndSettle();
      expect(left(3), closeTo(origin - 35.73, .01));
      await reverse.moveBy(const Offset(-15, 0));
      await tester.pump();
      expect(left(3), closeTo(origin - 41.30, .01));
      expect(haptics, isEmpty);
      await reverse.moveBy(const Offset(-1, 0));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 65));
      expect(shape(3).topLeft.x, inExclusiveRange(14, Radii.extraLarge));
      await tester.pumpAndSettle();
      expect(shape(3), BorderRadius.circular(Radii.extraLarge));
      expect(shape(2).bottomRight.x, Radii.extraLarge);
      expect(shape(2).topRight, inner);
      expect(shape(4).topRight.x, Radii.extraLarge);
      expect(shape(4).bottomRight, inner);
      expect(shape(5), const BorderRadius.all(inner));
      expect(haptics, ['HapticFeedbackType.lightImpact']);
      expect(left(3), closeTo(origin - 88, .1));
      for (final i in [0, 1, 2, 4, 5, 6]) {
        expect(left(i), origin);
      }
      await reverse.moveBy(const Offset(23, 0));
      await tester.pumpAndSettle();
      expect(left(3), closeTo(origin - 65, .1));
      await reverse.moveBy(const Offset(1, 0));
      await tester.pumpAndSettle();
      expect(left(3), closeTo(origin - 32, .1));
      expect(left(2), closeTo(origin - 64 * .12, .1));
      expect(left(4), closeTo(origin - 64 * .12, .1));
      await reverse.up();
      await tester.pumpAndSettle();
      expect(actions, 0);
      expect(haptics, List.filled(2, 'HapticFeedbackType.lightImpact'));
      final interrupted = await start();
      await interrupted.moveBy(const Offset(-92, 0));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      final mid = shape(2).bottomLeft.x;
      expect(mid, inExclusiveRange(12, Radii.extraLarge));
      await interrupted.moveBy(const Offset(32, 0));
      await tester.pump();
      expect(shape(2).bottomLeft.x, closeTo(mid, .001));
      await interrupted.cancel();
      await tester.pumpAndSettle();
      expect(shape(2), const BorderRadius.all(inner));
      expect(actions, 0);
      haptics.clear();
      final slow = await start();
      await slow.moveBy(const Offset(-90, 0));
      await tester.pumpAndSettle();
      await slow.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(left(3), lessThan(0));
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pump(const Duration(milliseconds: 80));
      expect(tester.getTopLeft(row(4)).dy, lessThan(288));
      await tester.pumpAndSettle();
      expect(actions, 1);
      expect(haptics.length, 1);
      final flick = await start();
      for (var i = 1; i <= 5; i++) {
        await flick.moveBy(
          const Offset(-13, 0),
          timeStamp: Duration(milliseconds: i * 10),
        );
      }
      await flick.up(timeStamp: const Duration(milliseconds: 51));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      expect(shape(2).bottomLeft.x, greaterThan(25));
      expect(shape(2).topLeft, inner);
      expect(shape(3).topLeft.x, greaterThan(25));
      await tester.pumpAndSettle();
      expect(actions, 2);
      expect(haptics.length, 1);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
}
