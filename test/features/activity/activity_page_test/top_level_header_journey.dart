part of '../activity_page_test.dart';

/// Activity as a top-level tab: the shared compact header, carrying its
/// filter chips under the title as the list scrolls.
void _activityTopLevelHeaderJourneys(
  Future<Widget> Function({HomeFeedResponse? feed, EdgeInsets mediaPadding})
  buildTab,
) {
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  // Enough rows to scroll well past the header on a phone.
  final longFeed = HomeFeedResponse(
    mentions: [
      for (var i = 0; i < 40; i++)
        FeedItem(
          id: 'row$i',
          kind: 9,
          pubkey: 'bob_pk',
          content: 'Row $i',
          createdAt: now - i * 60,
          channelId: 'ch1',
          channelName: 'general',
          tags: const [],
          category: 'mention',
        ),
    ],
    needsAction: const [],
    activity: const [],
    agentActivity: const [],
  );
  final filters = find.byKey(const ValueKey('activity-filters'));
  final list = find.byType(CustomScrollView);
  // The fade that runs from the top of the screen past the chips. It only
  // appears once rows are under the header, and only where UIKit draws no
  // scroll edge of its own (before iOS 26).
  final headerSurface = find.byWidgetPredicate(
    (w) => w is NavigationBackdrop && w.fade && w.suppressNativeView,
  );

  testWidgets('iOS Activity collapses its title and keeps its filters', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      IosNavigationMetricsHost(
        child: await buildTab(
          feed: longFeed,
          mediaPadding: const EdgeInsets.only(top: 47),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final bar = find.descendant(
      of: find.byType(FrostedAppBar),
      matching: find.byWidgetPredicate(
        (w) => w is IosNavigationBar && !w.backdropOnly,
      ),
    );
    final largeBar = tester.getSize(bar).height;
    // At rest the chips sit right under the large title.
    final gap = tester.getTopLeft(filters).dy - largeBar;
    expect(gap, inInclusiveRange(0, 16));
    expect(headerSurface, findsNothing, reason: 'no header surface at rest');

    // As the title collapses, the chips ride up with it and stay under it,
    // on one surface with the bar.
    await tester.drag(list, const Offset(0, -600));
    await tester.pumpAndSettle();
    final compactBar = tester.getSize(bar).height;
    expect(compactBar, lessThan(largeBar - 40), reason: 'title collapsed');
    expect(find.text('Row 0'), findsNothing);
    expect(filters.hitTestable(), findsOneWidget);
    expect(tester.getTopLeft(filters).dy, closeTo(compactBar + gap, 1));
    expect(
      headerSurface,
      findsOneWidget,
      reason: 'rows under the header are covered',
    );
    // From iOS 26 UIKit draws the soft scroll edge instead, even when the
    // report carries an unusable zero-height row (Duo), which keeps the
    // measured layout.
    final chipsTop = tester.getTopLeft(filters).dy;
    IosNavigationMetrics.update(tester.element(find.byType(ActivityPage)), {
      'compactHeight': 0.0,
      'systemScrollEdge': true,
    });
    await tester.pump();
    expect(
      headerSurface,
      findsNothing,
      reason: 'UIKit supplies the scrolled backdrop',
    );
    expect(tester.getTopLeft(filters).dy, chipsTop);

    // The chips still work from there, down to a status message that
    // doesn't scroll: the title is back and the chips sit under it again.
    IosMessageCreateButton sender() => tester.widget<IosMessageCreateButton>(
      find.byKey(const ValueKey('activity-sender-menu')),
    );
    sender().actions.last.onPressed!();
    await tester.pumpAndSettle();
    expect(sender().label, 'Agents');
    expect(find.text('No activity yet'), findsOneWidget);
    expect(tester.getSize(bar).height, largeBar);
    expect(tester.getTopLeft(filters).dy, closeTo(largeBar + gap, 1));
    sender().actions[1].onPressed!();
    await tester.pumpAndSettle();
    expect(find.text('Row 0'), findsOneWidget);
    expect(
      headerSurface,
      findsNothing,
      reason: 'back at rest, no header surface',
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  }, variant: TargetPlatformVariant({TargetPlatform.iOS}));

  testWidgets('Android Activity is one toolbar row that keeps its filters', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(await buildTab(feed: longFeed));
    await tester.pumpAndSettle();
    final title = find.text('Activity');
    expectOneToolbarRow(
      tester,
      title: title,
      leading: find.byKey(const ValueKey('tab-leading')),
      action: find.byKey(const ValueKey('tab-action')),
    );
    final toolbarBottom = tester.getRect(title).bottom;
    expect(tester.getTopLeft(filters).dy, greaterThan(toolbarBottom));
    final restingFilters = tester.getTopLeft(filters);

    await tester.drag(list, const Offset(0, -600));
    await tester.pumpAndSettle();
    expect(find.text('Row 0'), findsNothing);
    expect(tester.getRect(title).bottom, toolbarBottom, reason: 'title stays');
    expect(filters.hitTestable(), findsOneWidget, reason: 'chips stay');
    expect(tester.getTopLeft(filters), restingFilters);

    // From there the chips narrow the list, and stay put and usable over
    // each status message in turn.
    await _chooseActivityType(tester, 'Reminders');
    expect(find.text('No reminders'), findsOneWidget);
    expect(tester.getTopLeft(filters), restingFilters);
    await _chooseActivityType(tester, 'Drafts');
    expect(find.text('No drafts'), findsOneWidget);
    await _chooseActivityType(tester, 'All');
    expect(find.text('Row 0'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
