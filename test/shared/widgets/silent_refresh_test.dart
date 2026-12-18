import 'package:buzz/shared/widgets/flapping_bee.dart';
import 'package:buzz/shared/widgets/silent_refresh.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('only a deliberate pull refreshes, without a bee or spinner', (
    tester,
  ) async {
    final controller = ScrollController(initialScrollOffset: 180);
    addTearDown(controller.dispose);
    var refreshes = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SilentRefresh(
            onRefresh: () async {
              refreshes++;
            },
            child: ListView(
              controller: controller,
              children: const [SizedBox(height: 2000)],
            ),
          ),
        ),
      ),
    );
    await tester.fling(find.byType(ListView), const Offset(0, 120), 2500);
    await tester.pumpAndSettle();
    expect(controller.offset, 0);
    expect(refreshes, 0);
    final drag = await tester.startGesture(
      tester.getTopLeft(find.byType(ListView)) + const Offset(100, 50),
    );
    await drag.moveBy(const Offset(0, 40));
    await drag.moveBy(const Offset(0, 340));
    await tester.pump();
    expect(find.byType(FlappingBee), findsNothing);
    expect(find.byType(RefreshProgressIndicator), findsNothing);
    await drag.up();
    await tester.pumpAndSettle();
    expect(refreshes, 1);
    expect(controller.offset, 0);
  });
}
