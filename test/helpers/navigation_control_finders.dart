import 'package:buzz/shared/widgets/ios_glass_navigation_button.dart';
import 'package:buzz/shared/widgets/navigation_button_group.dart';
import 'package:flutter_test/flutter_test.dart';

/// Presses the header's native icon control named [label] as UIKit would,
/// whether it stands alone or shares a pill with its neighbour.
void pressNativeNavigationControl(WidgetTester tester, String label) {
  // A pill's platform view takes no Flutter hit test, so find it onstage.
  final grouped = find.byWidgetPredicate(
    (w) =>
        w is NavigationButtonGroup &&
        w.items.any((item) => item.semanticLabel == label),
  );
  if (grouped.evaluate().isNotEmpty) {
    tester
        .widget<NavigationButtonGroup>(grouped.first)
        .items
        .firstWhere((item) => item.semanticLabel == label)
        .onPressed!();
    return;
  }
  tester
      .widget<IosGlassNavigationButton>(
        find
            .byWidgetPredicate(
              (w) => w is IosGlassNavigationButton && w.semanticLabel == label,
            )
            .hitTestable()
            .first,
      )
      .onPressed!();
}

/// Finds the header's native icon control named [label]: its pill when it
/// shares one, or the lone glass button.
Finder nativeNavigationControl(String label) => find.byWidgetPredicate(
  (w) =>
      (w is NavigationButtonGroup &&
          w.items.any((item) => item.semanticLabel == label)) ||
      (w is IosGlassNavigationButton && w.semanticLabel == label),
);

/// The centre of the native icon control named [label], inside its pill when
/// it shares one.
Offset nativeNavigationControlCenter(WidgetTester tester, String label) {
  final control = nativeNavigationControl(label).first;
  final widget = tester.widget(control);
  if (widget is! NavigationButtonGroup) return tester.getCenter(control);
  final rect = tester.getRect(control);
  final index = widget.items.indexWhere((item) => item.semanticLabel == label);
  final cell = rect.width / widget.items.length;
  return Offset(rect.left + cell * (index + 0.5), rect.center.dy);
}
