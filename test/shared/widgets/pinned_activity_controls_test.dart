import 'package:buzz/shared/widgets/pinned_activity_controls.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final tabs in [true, false]) {
    testWidgets('Inbox keeps the toolbar pinned with Show Summary $tabs', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      try {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        const toolbar = Positioned(top: 70, left: 20, child: Text('Options'));
        final controller = ScrollController();
        addTearDown(controller.dispose);
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => ActivityScrollScaffold(
                toolbar: toolbar,
                backgroundColor: Colors.white,
                body: CustomScrollView(
                  controller: controller,
                  slivers: [
                    ...activityHeaderSlivers(
                      context,
                      top: 44,
                      toolbarHeight: 100,
                      scrollingToolbar: toolbar,
                      segments: tabs
                          ? const SizedBox(height: 48, child: Text('Updates'))
                          : const SizedBox.shrink(),
                    ),
                    const SliverToBoxAdapter(child: SizedBox(height: 3000)),
                  ],
                ),
              ),
            ),
          ),
        );
        final options = find.text('Options');
        expect(
          find.ancestor(of: options, matching: find.byType(CustomScrollView)),
          findsNothing,
        );
        final start = tester.getTopLeft(options);
        controller.jumpTo(900);
        await tester.pumpAndSettle();
        expect(options.hitTestable(), findsOneWidget);
        await tester.dragFrom(const Offset(150, 350), const Offset(0, 210));
        await tester.pumpAndSettle();
        expect(controller.offset, greaterThan(400));
        expect(tester.getTopLeft(options), start);
        expect(options.hitTestable(), findsOneWidget);
        expect(find.text('Updates').hitTestable(), findsNothing);
        controller.jumpTo(0);
        await tester.pumpAndSettle();
        expect(
          find.text('Updates').hitTestable(),
          tabs ? findsOneWidget : findsNothing,
        );
        await tester.dragFrom(const Offset(150, 550), const Offset(0, -210));
        await tester.pumpAndSettle();
        expect(options.hitTestable(), findsOneWidget);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }
}
