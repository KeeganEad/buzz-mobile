import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

void main() {
  group('ScrollablePositionedList vendored behavior', () {
    testWidgets(
      'an offset jump and a normal jump report the displayed row position',
      (tester) async {
        final controller = ItemScrollController();
        final positions = ItemPositionsListener.create();
        await tester.pumpWidget(
          MaterialApp(
            home: ScrollablePositionedList.builder(
              itemCount: 100,
              itemScrollController: controller,
              itemPositionsListener: positions,
              itemBuilder: (_, index) =>
                  SizedBox(height: 60, child: Text('row $index')),
            ),
          ),
        );
        await tester.pumpAndSettle();
        for (final offset in [40.0, 40.0, 0.0]) {
          if (offset == 0) {
            controller.jumpTo(index: 50, alignment: 0.5);
          } else {
            controller.jumpTo(index: 50, alignment: 0.5, pixelOffset: offset);
          }
          await tester.pumpAndSettle();
          final expected = 300 - offset;
          expect(
            tester.getTopLeft(find.text('row 50')).dy,
            closeTo(expected, 0.5),
          );
          final row = positions.itemPositions.value.singleWhere(
            (p) => p.index == 50,
          );
          expect(row.itemLeadingEdge * 600, closeTo(expected, 0.5));
        }
      },
    );

    testWidgets(
      'stable item keys preserve elements and update reported indices when '
      'prepending items to a reversed list',
      (tester) async {
        tester.view.physicalSize = const Size(390, 600);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        final ids = ValueNotifier<List<String>>([
          for (var i = 0; i < 40; i++) 'msg-$i',
        ]);
        addTearDown(ids.dispose);
        final positions = ItemPositionsListener.create();

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ValueListenableBuilder<List<String>>(
                valueListenable: ids,
                builder: (context, items, _) {
                  final indexById = <String, int>{
                    for (var i = 0; i < items.length; i++) items[i]: i,
                  };
                  return ScrollablePositionedList.builder(
                    reverse: true,
                    itemPositionsListener: positions,
                    itemCount: items.length,
                    itemKeyBuilder: (index) => ValueKey('slot-${items[index]}'),
                    findItemIndex: (key) {
                      if (key is! ValueKey<String>) return null;
                      if (!key.value.startsWith('slot-')) return null;
                      return indexById[key.value.substring(5)];
                    },
                    // The new row is taller, so a reused row reporting its
                    // old index would sit at a different offset.
                    itemBuilder: (context, index) => SizedBox(
                      key: ValueKey('row-${items[index]}'),
                      height: items[index] == 'msg-new' ? 120 : 60,
                      child: Text(items[index]),
                    ),
                  );
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        Map<String, Element> mountedRows() {
          final result = <String, Element>{};
          for (final id in ids.value) {
            final elements = find
                .byKey(ValueKey('row-$id'), skipOffstage: false)
                .evaluate()
                .toList();
            if (elements.isNotEmpty) {
              result[id] = elements.single;
            }
          }
          return result;
        }

        final before = mountedRows();
        expect(before.length, greaterThanOrEqualTo(20));

        // Prepend a new message at index 0 (bottom of reversed list).
        ids.value = ['msg-new', ...ids.value];
        await tester.pumpAndSettle();

        final after = mountedRows();
        var reused = 0;
        var remounted = 0;
        for (final entry in before.entries) {
          final now = after[entry.key];
          if (now == null) continue;
          if (identical(now, entry.value)) {
            reused++;
          } else {
            remounted++;
          }
        }

        expect(
          remounted,
          lessThanOrEqualTo(1),
          reason: 'only the row leaving the center sliver may remount',
        );
        // The taller new row pushes one more cached row out of the cache.
        expect(reused, greaterThanOrEqualTo(before.length - 3));

        // Reported ItemPosition indices must follow the shift: msg-0, reused
        // below the 120 px msg-new, now reports index 1.
        final reported = {
          for (final pos in positions.itemPositions.value) pos.index: pos,
        };
        expect(reported.length, positions.itemPositions.value.length);
        expect(reported[0]!.itemLeadingEdge, closeTo(0.0, 0.02));
        expect(reported[0]!.itemTrailingEdge, closeTo(0.2, 0.02));
        expect(reported[1]!.itemLeadingEdge, closeTo(0.2, 0.02));
        expect(reported[2]!.itemLeadingEdge, closeTo(0.3, 0.02));
      },
    );

    testWidgets(
      'repeated jump to oldest edge and jump to unread from oldest edge both '
      'complete with stable keys on iOS physics',
      (tester) async {
        tester.view.physicalSize = const Size(390, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        final controller = ItemScrollController();
        final positions = ItemPositionsListener.create();
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: TargetPlatform.iOS),
            home: Scaffold(
              body: ScrollablePositionedList.builder(
                reverse: true,
                physics: const BouncingScrollPhysics(),
                itemScrollController: controller,
                itemPositionsListener: positions,
                itemCount: 80,
                itemKeyBuilder: (i) => ValueKey('item-$i'),
                findItemIndex: (key) => key is ValueKey<String>
                    ? int.tryParse(key.value.substring(5))
                    : null,
                itemBuilder: (context, index) =>
                    SizedBox(height: 76, child: Text('Row $index')),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Jump to oldest edge (sets primary.target = 79).
        final firstJump = controller.scrollTo(
          index: 79,
          alignment: 0.0,
          duration: const Duration(milliseconds: 280),
          curve: Curves.easeOutCubic,
        );
        await tester.pumpAndSettle();
        await firstJump;
        expect(
          positions.itemPositions.value.any((p) => p.index == 79),
          isTrue,
          reason: 'first jump to oldest edge must land on index 79',
        );

        // Scroll manually back down to the newest edge (index 0) while
        // primary.target stays at 79.
        for (var i = 0; i < 12; i++) {
          if (positions.itemPositions.value.any((p) => p.index == 0)) break;
          await tester.fling(
            find.byType(ScrollablePositionedList),
            const Offset(0, -700),
            5000,
          );
          await tester.pumpAndSettle();
        }
        expect(
          positions.itemPositions.value.any((p) => p.index == 0),
          isTrue,
          reason: 'manual scroll must return to index 0',
        );
        expect(
          positions.itemPositions.value.any((p) => p.index == 79),
          isFalse,
        );

        // Second jump near the oldest edge (index 77) after manually scrolling
        // back to index 0 must still swap and land on 77 rather than dropping
        // as a zero-travel fade no-op.
        final secondJump = controller.scrollTo(
          index: 77,
          alignment: 0.0,
          duration: const Duration(milliseconds: 280),
          curve: Curves.easeOutCubic,
        );
        await tester.pumpAndSettle();
        await secondJump;
        expect(
          positions.itemPositions.value.any((p) => p.index == 77),
          isTrue,
          reason:
              'jump near oldest edge (index 77) after scrolling back to newest '
              'must land on 77, not drop as a no-op',
        );

        // Jump to unread near the latest edge from the oldest edge.
        final unreadJump = controller.scrollTo(
          index: 5,
          alignment: 0.35,
          duration: const Duration(milliseconds: 280),
          curve: Curves.easeOutCubic,
        );
        await tester.pumpAndSettle();
        await unreadJump;
        expect(
          positions.itemPositions.value.any((p) => p.index == 5),
          isTrue,
          reason: 'jump to unread from oldest edge must land on target',
        );
      },
    );
  });
}
