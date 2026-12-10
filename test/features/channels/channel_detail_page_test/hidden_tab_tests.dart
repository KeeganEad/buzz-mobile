part of '../channel_detail_page_test.dart';

void hiddenTabTests() {
  // A chat kept open in a pane, which a tab switch hides.
  Future<(ValueNotifier<bool>, ProviderContainer)> openHideableChat(
    WidgetTester tester,
  ) async {
    final pane = ConversationPaneController();
    addTearDown(pane.dispose);
    final tabShown = ValueNotifier(true);
    addTearDown(tabShown.dispose);
    await tester.pumpWidget(
      _buildTestable(
        messages: const [],
        home: ValueListenableBuilder(
          valueListenable: tabShown,
          builder: (_, shown, _) => DuoToolbarScope(
            strip: null,
            active: shown,
            child: AdaptiveConversationDestination(
              controller: pane,
              child: const SizedBox.shrink(),
            ),
          ),
        ),
      ),
    );
    pane.open(_channelId, (_) => ChannelDetailPage(channel: _testChannel));
    await tester.pumpAndSettle();
    return (
      tabShown,
      ProviderScope.containerOf(tester.element(find.byType(ChannelDetailPage))),
    );
  }

  testWidgets('a chat hidden behind another tab keeps its huddle watch', (
    tester,
  ) async {
    final (tabShown, container) = await openHideableChat(tester);
    expect(container.exists(huddleLifecycleProvider(_channelId)), isTrue);
    tabShown.value = false;
    await tester.pumpAndSettle();
    expect(find.byType(ChannelDetailPage, skipOffstage: false), findsOneWidget);
    // As Messages did on main, so returning re-reads no huddle history.
    expect(container.exists(huddleLifecycleProvider(_channelId)), isTrue);
  });

  testWidgets('a hidden chat composer ignores a keyboard in another tab', (
    tester,
  ) async {
    addTearDown(tester.view.reset);
    final (tabShown, _) = await openHideableChat(tester);
    tabShown.value = false;
    await tester.pumpAndSettle();
    final composer = tester.element(
      find.byType(ComposeBar, skipOffstage: false),
    );
    var composerBuilds = 0;
    debugOnRebuildDirtyWidget = (element, _) {
      var inside = element == composer;
      element.visitAncestorElements((ancestor) {
        inside = inside || ancestor == composer;
        return !inside;
      });
      if (inside) composerBuilds++;
    };
    addTearDown(() => debugOnRebuildDirtyWidget = null);
    // The keyboard opens and closes for another tab's field.
    for (final inset in [60.0, 180.0, 300.0, 180.0, 60.0, 0.0, 300.0]) {
      tester.view.viewInsets = FakeViewPadding(bottom: inset);
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.pumpAndSettle();
    debugOnRebuildDirtyWidget = null;
    expect(composerBuilds, 0);
    // Shown again with the keyboard still up, it catches up cleanly.
    tabShown.value = true;
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
