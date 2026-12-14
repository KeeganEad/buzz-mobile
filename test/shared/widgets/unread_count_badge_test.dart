import 'package:buzz/shared/widgets/unread_count_badge.dart';
import 'package:buzz/shared/widgets/inventory_status_slot.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUpAll(() async {
    await (FontLoader(
      'Inter',
    )..addFont(rootBundle.load('assets/fonts/InterVariable.ttf'))).load();
  });
  testWidgets(
    'one digit is circular and larger counts widen at a fixed height',
    (tester) async {
      const counts = [1, 2, 22, 333, 1000];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                for (final count in counts)
                  InventoryStatusSlot(child: UnreadCountBadge(count: count)),
                const InventoryStatusSlot(
                  child: SizedBox.square(key: Key('dot'), dimension: 6),
                ),
              ],
            ),
          ),
        ),
      );
      final axis = tester.getCenter(find.byKey(const Key('dot'))).dx;
      double previous = 0;
      for (final count in counts) {
        final text = find.text(count == 1000 ? '1,000' : '$count');
        final badge = find.ancestor(
          of: text,
          matching: find.byType(UnreadCountBadge),
        );
        final bounds = tester.getRect(badge);
        expect(bounds.center.dx, axis);
        expect(tester.getCenter(text).dx, closeTo(axis, .01));
        expect(tester.getCenter(text).dy, closeTo(bounds.center.dy, .01));
        expect(bounds.height, 28);
        if (count < 10) {
          expect(bounds.width, 28);
        } else {
          expect(bounds.width, greaterThan(previous));
        }
        previous = bounds.width;
      }
      tester.platformDispatcher.textScaleFactorTestValue = 3;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpAndSettle();
      final label = find.text('22');
      final scaled = tester.getRect(
        find.ancestor(of: label, matching: find.byType(UnreadCountBadge)),
      );
      expect(scaled.height, greaterThan(28));
      expect(scaled.height, greaterThan(tester.getSize(label).height));
    },
  );
}
