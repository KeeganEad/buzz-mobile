import 'package:buzz/features/channels/composer_dock_size_reporter.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'reports the dock, following each resize',
    (tester) async {
      final heights = <double>[];
      // Like the real dock, the content pads its bottom by the safe area,
      // which a rising keyboard consumes.
      Widget dock({required double content, required double safeBottom}) =>
          MediaQuery(
            data: MediaQueryData(
              viewPadding: EdgeInsets.only(bottom: safeBottom),
            ),
            child: Align(
              alignment: Alignment.bottomCenter,
              child: ComposerDockSizeReporter(
                onHeightChanged: heights.add,
                child: Builder(
                  builder: (context) => Padding(
                    padding: EdgeInsets.only(
                      bottom: MediaQuery.viewPaddingOf(context).bottom,
                    ),
                    child: AnimatedSize(
                      duration: const Duration(milliseconds: 160),
                      child: SizedBox(width: 100, height: content),
                    ),
                  ),
                ),
              ),
            ),
          );

      final iOS = defaultTargetPlatform == TargetPlatform.iOS;
      await tester.pumpWidget(dock(content: 44, safeBottom: 48));
      await tester.pump();
      // iOS reports the whole dock, which its timeline uses alone.
      expect(heights, [iOS ? 92 : 44]);

      for (final safeBottom in [30.0, 10.0, 0.0]) {
        await tester.pumpWidget(dock(content: 44, safeBottom: safeBottom));
        await tester.pump();
      }
      if (iOS) {
        // The keyboard covering the safe area shrinks the iOS dock, which
        // publishes each height once it holds for a frame.
        await tester.pump();
        expect(heights.last, 44);
      } else {
        // Elsewhere the timeline follows the safe area itself, so the
        // keyboard covering it is not a dock resize.
        expect(heights, [44]);
      }
      final beforeGrowth = heights.length;

      await tester.pumpWidget(dock(content: 144, safeBottom: 0));
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      if (iOS) {
        // An animating iOS dock publishes once it settles, so its page
        // doesn't rebuild on every frame.
        expect(heights, hasLength(beforeGrowth));
      } else {
        // Growth is published as it happens, so the timeline follows it.
        expect(heights.length, greaterThan(2));
        expect(heights.last, inExclusiveRange(44, 144));
      }
      await tester.pumpAndSettle();
      expect(heights.last, 144);
      if (iOS) expect(heights, hasLength(beforeGrowth + 1));
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.iOS,
      TargetPlatform.android,
    }),
  );
}
