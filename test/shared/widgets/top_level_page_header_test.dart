import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/widgets/top_level_page_header.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('Android header and body clear a landscape cutout', (
    tester,
  ) async {
    const cutout = 48.0;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            padding: const EdgeInsets.only(left: cutout),
            viewPadding: const EdgeInsets.only(left: cutout),
          ),
          child: child!,
        ),
        home: TopLevelPageScaffold(
          title: 'Activity',
          leading: const SizedBox.square(key: Key('lead'), dimension: 40),
          body: Builder(
            builder: (context) => SizedBox.expand(
              key: const Key('body'),
              child: Text('${MediaQuery.paddingOf(context).left}'),
            ),
          ),
        ),
      ),
    );
    expect(
      tester.getTopLeft(find.byKey(const Key('lead'))).dx,
      cutout + Grid.gutter,
    );
    expect(tester.getTopLeft(find.byKey(const Key('body'))).dx, cutout);
    // The body gets the inset once, so its own safe area doesn't repeat it.
    expect(find.text('0.0'), findsOneWidget);
  });

  testWidgets('filters stay under the header as the page scrolls', (
    tester,
  ) async {
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: Builder(
          builder: (context) => TopLevelPageScaffold(
            title: 'Activity',
            filters: TextButton(
              key: const Key('chips'),
              onPressed: () => taps++,
              child: const Text('Chips'),
            ),
            body: CustomScrollView(
              slivers: [
                SliverToBoxAdapter(
                  child: SizedBox(
                    height: topLevelPageContentTop(context, filters: true),
                  ),
                ),
                SliverList.builder(
                  itemCount: 60,
                  itemBuilder: (_, i) =>
                      SizedBox(height: 56, child: Text('Row $i')),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    final chips = find.byKey(const Key('chips'));
    final restingTop = tester.getTopLeft(chips).dy;
    expect(
      tester.getTopLeft(find.text('Row 0')).dy,
      greaterThan(tester.getBottomLeft(chips).dy),
      reason: 'the list starts below the chips',
    );

    await tester.drag(find.byType(CustomScrollView), const Offset(0, -800));
    await tester.pumpAndSettle();
    expect(find.text('Row 0'), findsNothing);
    expect(tester.getTopLeft(chips).dy, restingTop);
    await tester.tap(chips.hitTestable());
    expect(taps, 1);
  });
}
