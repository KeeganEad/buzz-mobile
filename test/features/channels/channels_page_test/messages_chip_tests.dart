part of '../channels_page_test.dart';

void _messagesChipTests(
  Widget Function({
    required List<Override> overrides,
    bool messages,
    SharedPreferences? prefs,
  })
  buildTestable,
  SharedPreferences Function() prefs,
) {
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  Channel stream(String id, String name) => Channel(
    id: id,
    name: name,
    channelType: 'stream',
    visibility: 'open',
    description: '',
    createdBy: 'alice',
    createdAt: DateTime(2025),
    memberCount: 2,
    isMember: true,
  );

  // Messages shows its default Active view: the last 7 days. Every channel
  // here last had activity a month ago, so the view hides all of them.
  List<Override> oldOnly(
    List<Channel> channels, {
    Set<String> starred = const {},
    ChannelSortState? sort,
  }) => [
    mobileSectionOrderKeyProvider.overrideWithValue('chips'),
    channelsProvider.overrideWith(() => _FakeNotifier(channels)),
    channelStarsProvider.overrideWith(() => _ChipStars(starred)),
    if (sort != null) channelSortProvider.overrideWith(() => _FixedSort(sort)),
    for (final channel in channels)
      cachedChannelFilterActivityProvider(
        channel.id,
      ).overrideWithValue(AsyncData(now - 30 * 86400)),
  ];

  Future<void> pumpMessages(
    WidgetTester tester,
    List<Override> overrides,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(402, 874);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      buildTestable(messages: true, prefs: prefs(), overrides: overrides),
    );
    await tester.pumpAndSettle();
  }

  Future<void> chip(WidgetTester tester, String label) async {
    final target = find.descendant(
      of: find.byWidgetPredicate((w) => w is FilterChipBar),
      matching: find.text(label),
    );
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  testWidgets('a list update leaves the chip bar alone', (tester) async {
    final first = stream('chip-first', 'chip-first');
    final second = stream('chip-second', 'chip-second');
    final channels = _FakeNotifier([first]);
    await pumpMessages(tester, [
      mobileSectionOrderKeyProvider.overrideWithValue('chips'),
      channelsProvider.overrideWith(() => channels),
    ]);
    var chipBuilds = 0;
    final previous = debugOnRebuildDirtyWidget;
    debugOnRebuildDirtyWidget = (element, _) {
      if (element.widget is FilterChipBar) chipBuilds++;
    };
    addTearDown(() => debugOnRebuildDirtyWidget = previous);
    channels.replaceChannels([first, second]);
    channels.addUnread(
      first.id,
      _observed(id: 'chip-unread', createdAt: now - 5),
    );
    await tester.pumpAndSettle();
    expect(find.text(second.name), findsOneWidget);
    expect(chipBuilds, 0);
    // A chip choice still rebuilds it.
    await chip(tester, 'Unreads');
    expect(chipBuilds, greaterThan(0));
  });

  testWidgets('Favorites lists its old rows with no See all', (tester) async {
    final semantics = tester.ensureSemantics();
    final old = stream('old-favorite', 'old-favorite');
    final communities = _FakeCommunityListNotifier([
      for (final id in ['alpha', 'bravo'])
        Community(
          id: id,
          name: id,
          relayUrl: 'wss://$id.example.com',
          addedAt: DateTime(2025),
        ),
    ]);
    await pumpMessages(tester, [
      ...oldOnly([old], starred: {old.id}),
      communityListProvider.overrideWith(() => communities),
      activeCommunityProvider.overrideWith((ref) async {
        final list = await ref.watch(communityListProvider.future);
        return list.firstWhere((c) => c.id == communities.activeId);
      }),
    ]);
    await chip(tester, 'Favorites');
    expect(find.text('No favorites yet'), findsNothing);
    expect(find.text('Favorites'), findsWidgets);
    expect(find.text(old.name), findsOneWidget);
    expect(find.text('See all'), findsNothing);
    // Another community's favorites aren't these, so it opens on All.
    await communities.switchCommunity('bravo');
    await tester.pumpAndSettle();
    SemanticsNode chipNode(String label) => tester.getSemantics(
      find.descendant(
        of: find.byWidgetPredicate((w) => w is FilterChipBar),
        matching: find.text(label),
      ),
    );
    expect(chipNode('All'), isSemantics(isSelected: true));
    expect(chipNode('Favorites'), isNot(isSemantics(isSelected: true)));
    semantics.dispose();
  });

  testWidgets('a Project lists its old rows, muted ones included', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final old = stream('old-project-row', 'old-project-row');
    final muted = stream('muted-project-row', 'muted-project-row');
    await pumpMessages(tester, [
      ...oldOnly([old, muted]),
      channelMutesProvider.overrideWith(() => _RowMutes({muted.id})),
      channelSectionsProvider.overrideWith(
        () => _FakeChannelSectionsNotifier(
          ChannelSectionStore(
            sections: const [ChannelSection(id: 'a', name: 'Alpha', order: 0)],
            assignments: {old.id: 'a', muted.id: 'a'},
          ),
        ),
      ),
    ]);
    // All hides both: they are past the recent window.
    expect(find.text(old.name), findsNothing);
    expect(find.text(muted.name), findsNothing);
    await chip(tester, 'Workspace');
    await tester.tap(find.text('Alpha').last);
    await tester.pumpAndSettle();
    expect(find.text(old.name), findsOneWidget);
    // A muted chat is listed like any other; it only stays quiet.
    expect(find.text(muted.name), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('the Project menu follows the saved section order', (
    tester,
  ) async {
    await prefs().setStringList('chips', ['group:b', 'group:a']);
    final channel = stream('general', 'general');
    await pumpMessages(tester, [
      ...oldOnly([channel]),
      channelSectionsProvider.overrideWith(
        () => _FakeChannelSectionsNotifier(
          const ChannelSectionStore(
            sections: [
              ChannelSection(id: 'a', name: 'Alpha', order: 0),
              ChannelSection(id: 'b', name: 'Beta', order: 1),
            ],
          ),
        ),
      ),
    ]);
    expect(find.text('Favorites'), findsNothing);
    await chip(tester, 'Workspace');
    expect(find.widgetWithText(AppMenuRow, 'Alpha'), findsOneWidget);
    expect(find.widgetWithText(AppMenuRow, 'Beta'), findsOneWidget);
    expect(
      tester.getTopLeft(find.widgetWithText(AppMenuRow, 'Beta')).dy,
      lessThan(tester.getTopLeft(find.widgetWithText(AppMenuRow, 'Alpha')).dy),
    );
  });

  testWidgets('See all options stays when desktop owns the sort', (
    tester,
  ) async {
    final team = stream('team', 'team-chat');
    await pumpMessages(
      tester,
      oldOnly([
        team,
      ], sort: const ChannelSortState(isReady: true, editable: false)),
    );
    final seeAll = find.text('See all');
    await tester.ensureVisible(seeAll.first);
    await tester.tap(seeAll.first);
    await tester.pumpAndSettle();
    expect(find.byTooltip('Team options'), findsOneWidget);
  });
}

class _ChipStars extends _LandingStars {
  _ChipStars(this.ids);

  final Set<String> ids;

  @override
  ChannelStarsState build() => ChannelStarsState(
    isReady: true,
    store: ChannelStarStore(
      channels: {
        for (final id in ids)
          id: const ChannelStarEntry(starred: true, updatedAt: 1),
      },
    ),
  );
}

class _FixedSort extends ChannelSortNotifier {
  _FixedSort(this.fixed);

  final ChannelSortState fixed;

  @override
  ChannelSortState build() => fixed;
}
