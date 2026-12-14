import 'package:flutter_test/flutter_test.dart';

/// Asserts the Android top-level header is one compact toolbar row: [title]
/// is small, left-aligned and level with the [action] on its right, with no
/// large title above it.
void expectOneToolbarRow(
  WidgetTester tester, {
  required Finder title,
  required Finder action,
  Finder? leading,
}) {
  expect(title, findsOneWidget);
  final titleRect = tester.getRect(title);
  final width = tester.view.physicalSize.width / tester.view.devicePixelRatio;
  expect(titleRect.height, lessThan(28), reason: 'a compact title');
  expect(titleRect.left, lessThan(width / 3), reason: 'left-aligned');
  expect(
    (titleRect.center.dy - tester.getRect(action.first).center.dy).abs(),
    lessThan(2),
    reason: 'level with the actions',
  );
  if (leading != null) {
    final leadingRect = tester.getRect(leading.first);
    expect((titleRect.center.dy - leadingRect.center.dy).abs(), lessThan(2));
    expect(titleRect.left, greaterThanOrEqualTo(leadingRect.right));
  }
}
