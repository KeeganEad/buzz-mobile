part of 'catch_up_page_test.dart';

void _reviewRegressionTests() {
  testWidgets('Tied grouped cards keep their order on refresh and restore', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 1200);
    addTearDown(tester.view.reset);
    const connectivity = EventChannel(
      'dev.fluttercommunity.plus/connectivity_status',
    );
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockStreamHandler(
      connectivity,
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
    addTearDown(() => messenger.setMockStreamHandler(connectivity, null));
    String id(int digit) => '$digit'.padLeft(64, '0');
    Widget shell() => HomePage(
      settingsPageBuilder: (_) => const SizedBox(),
      onAgents: (_) {},
      openBestieConversation: (_, _, _) async {},
    );
    ProviderContainer scope() =>
        ProviderScope.containerOf(tester.element(find.byType(HomePage)));

    // A DM's top-level messages 1 and 3 share a second with thread reply 2.
    // The group's latest message changes with response order; its place
    // must not.
    HomeFeedResponse dm(List<int> order) => HomeFeedResponse(
      mentions: [],
      needsAction: [],
      activity: [
        for (final i in order)
          FeedItem(
            id: id(i),
            kind: 9,
            pubkey: author,
            content: 'Message $i',
            createdAt: 1000,
            channelId: 'DM',
            channelName: 'DM',
            tags: [
              if (i == 2) ['e', id(4), '', 'reply'],
            ],
            category: 'activity',
          ),
      ],
      agentActivity: [],
    );
    var response = dm([3, 1, 2]);
    await _openHome(
      tester,
      historyReady: null,
      useLiveRows: true,
      includeDm: true,
      viewer: root,
      activityLoad: () async => response,
      relay: _ReactionRelay(),
      page: shell(),
    );
    List<String> dmCards() => [
      for (final card in scope().read(catchUpFeedProvider))
        if (card.section == 'DMs') card.id,
    ];
    expect(dmCards(), ['source:DM', 'dm-thread:DM:${id(4)}']);
    response = dm([1, 2, 3]);
    scope().invalidate(activityProvider);
    await tester.pumpAndSettle();
    expect(dmCards(), ['source:DM', 'dm-thread:DM:${id(4)}']);

    // Mentions 1 and 3 reply in one thread, mention 2 stands alone, all in
    // one second. Live delivery 3, 2, 1 saves the thread under mention 3;
    // the next launch's history picks mention 1. The thread stays first.
    await tester.pumpWidget(const SizedBox.shrink());
    NostrEvent mention(int i) => NostrEvent(
      id: id(i),
      kind: 9,
      pubkey: author,
      createdAt: 200,
      tags: [
        ['h', 'mobile'],
        ['p', root],
        if (i != 2) ['e', nestedParentId, '', 'reply'],
      ],
      content: 'Mention $i',
      sig: '',
    );
    final events = [mention(1), mention(2), mention(3)];
    final path = Directory.systemTemp.createTempSync('tied_home_snapshot');
    addTearDown(() => path.deleteSync(recursive: true));
    final io = (await tester.runAsync(() async => Zone.current))!;
    const relayUrl = 'https://test.example.org';
    Future<void> launch(_HistoryRelay relay, _HomeSnapshotWrites saved) =>
        _openHome(
          tester,
          relay: relay,
          homeSnapshots: saved,
          restoreChannels: true,
          historyReady: null,
          useLiveRows: true,
          relayUrl: relayUrl,
          viewer: root,
          page: shell(),
        );
    List<String> mentionThreads() => [
      for (final card in scope().read(homeVisibleFeedProvider))
        card.replyRootId,
    ];
    final live = _HistoryRelay();
    final snapshots = _HomeSnapshotWrites(path, io);
    await launch(live, snapshots);
    live.feed = events;
    await scope().read(activityProvider.notifier).refresh();
    await tester.pumpAndSettle();
    for (final event in events.reversed) {
      live.deliverChannelEvent!(event);
    }
    await tester.pumpAndSettle();
    expect(mentionThreads(), [nestedParentId, id(2)]);
    await tester.pump(const Duration(milliseconds: 350));
    await tester.runAsync(() => snapshots.written);
    await tester.pumpWidget(const SizedBox.shrink());

    final disk = _HomeSnapshotWrites(path, io);
    await tester.runAsync(() => disk.load(disk.capture(root, relayUrl)));
    final history = Completer<List<NostrEvent>>();
    await launch(_HistoryRelay(hold: history.future), disk);
    expect(scope().read(homeCachedFeedProvider), isNotNull);
    expect(mentionThreads(), [nestedParentId, id(2)]);
    history.complete(events);
    await tester.pumpAndSettle();
    expect(scope().read(homeCachedFeedProvider), isNull);
    expect(mentionThreads(), [nestedParentId, id(2)]);
    await tester.pump(const Duration(milliseconds: 350));
    await tester.runAsync(() => disk.written);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'Updates folds away its headline and keeps tied mentions in order',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);
      final pending = Completer<HomeFeedResponse>();
      HomeFeedResponse feed(List<String> ids) => HomeFeedResponse(
        mentions: [
          for (final id in ids)
            FeedItem(
              id: id,
              kind: 9,
              pubkey: author,
              content: 'Mention $id',
              createdAt: id == 'new' ? 101 : 100,
              channelId: 'mobile',
              channelName: 'mobile',
              tags: const [],
              category: 'mention',
            ),
        ],
        needsAction: [],
        activity: [],
        agentActivity: [],
      );
      var response = pending.future;
      Future<void> open() => _openHome(
        tester,
        historyReady: null,
        useLiveRows: true,
        activityLoad: () => response,
        relay: _ReactionRelay(),
        page: HomePage(
          settingsPageBuilder: (_) => const SizedBox(),
          onAgents: (_) {},
          openBestieConversation: (_, _, _) async {},
        ),
        settle: false,
      );
      await open();
      await tester.pump();
      final placeholder = find.ancestor(
        of: find.byType(SkeletonShimmer).first,
        matching: find.byType(Card),
      );
      final greeting = find.byKey(const ValueKey('Collecting your updates'));
      final title = find.descendant(of: greeting, matching: find.byType(Text));
      expect(tester.widget<Text>(title).style!.fontSize, 40);
      expect(
        find.ancestor(of: greeting, matching: find.byType(Card)),
        findsNothing,
      );
      final origin = tester.getTopLeft(placeholder);
      expect(tester.getBottomLeft(greeting).dy, lessThan(origin.dy));
      pending.complete(feed(['alpha', 'beta']));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      final first = find.byKey(const ValueKey('alpha'));
      final early = tester.getTopLeft(first);
      expect(tester.getTopLeft(placeholder), early);
      await tester.pump(const Duration(milliseconds: 140));
      final late = tester.getTopLeft(first);
      expect(tester.getTopLeft(placeholder), late);
      await tester.pumpAndSettle();
      expect(greeting, findsNothing);
      final settled = tester.getTopLeft(first);
      expect(early.dy, lessThan(origin.dy));
      expect(late.dy, inExclusiveRange(settled.dy, early.dy));
      final second = find.byKey(const ValueKey('beta'));
      expect(settled.dy, lessThan(tester.getTopLeft(second).dy));
      final scope = ProviderScope.containerOf(
        tester.element(find.byType(HomePage)),
      );
      Future<void> refresh(List<String> ids) async {
        response = Future.value(feed(ids));
        scope.invalidate(activityProvider);
        await tester.pumpAndSettle();
      }

      await refresh(['beta', 'alpha']);
      expect(tester.getTopLeft(first), settled);
      await refresh(['beta', 'alpha', 'new']);
      expect(tester.getTopLeft(find.byKey(const ValueKey('new'))), settled);

      // A reduced-motion launch should skip the collapse on each platform.
      final platform = Theme.of(tester.element(first)).platform;
      await tester.pumpWidget(const SizedBox.shrink());
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          platform == TargetPlatform.iOS
          ? const FakeAccessibilityFeatures(reduceMotion: true)
          : const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      final reduced = Completer<HomeFeedResponse>();
      response = reduced.future;
      await open();
      await tester.pump();
      expect(greeting, findsOneWidget);
      reduced.complete(feed(['alpha', 'beta']));
      await tester.pump();
      await tester.pump();
      expect(greeting, findsNothing);
      expect(find.byType(SkeletonShimmer), findsNothing);
      expect(tester.getTopLeft(first), settled);
      await tester.pumpAndSettle();
    },
    variant: TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );

  testWidgets(
    'Opening a Home recap on the cover preserves the Messages selection',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(466, 678);
      tester.view.viewPadding = const FakeViewPadding(right: 76);
      tester.view.padding = const FakeViewPadding(right: 76);
      addTearDown(tester.view.reset);
      final pane = ConversationPaneController();
      addTearDown(pane.dispose);
      pane.open('previous', (_) => const Text('Previous conversation'));
      await _openHome(tester, pane: pane, inbox: const []);
      final row = find.text('Update in Walkthrough prep');
      await tester.scrollUntilVisible(
        row,
        260,
        scrollable: find.byType(Scrollable).first,
      );
      await Scrollable.ensureVisible(tester.element(row), alignment: .5);
      await tester.pumpAndSettle();
      await tester.tap(row);
      await tester.pumpAndSettle();
      expect(find.byType(ChannelDetailPage), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(CatchUpPage), findsOneWidget);
      expect(pane.selectedId, 'previous');
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  test('reaction history reads only newly mounted message IDs', () async {
    final relay = _ReactionRelay();
    final container = ProviderContainer(
      overrides: [
        myPubkeyProvider.overrideWithValue('reader'),
        relaySessionProvider.overrideWith(() => relay),
      ],
    );
    addTearDown(container.dispose);
    final targets = [
      for (var i = 0; i < 3; i++) (channelId: 'room', messageId: 'message-$i'),
    ];
    final mounted = [
      for (final t in targets.take(2))
        container.listen(catchUpReactionHistoryProvider(t), (_, _) {}),
    ];
    await Future.wait(
      targets
          .take(2)
          .map((t) => container.read(catchUpReactionHistoryProvider(t).future)),
    );
    expect(
      relay.queries.length,
      2,
    ); // Channel-scoped aux and unscoped deletions.
    expect(relay.queries.first.single.tags['#e'], ['message-0', 'message-1']);
    container.listen(catchUpReactionHistoryProvider(targets.last), (_, _) {});
    await container.read(catchUpReactionHistoryProvider(targets.last).future);
    for (final subscription in mounted) {
      subscription.close();
    }
    await container.pump();
    await container.read(catchUpReactionHistoryProvider(targets.first).future);
    relay.setStatus(SessionStatus.reconnecting);
    await container.pump();
    relay.setStatus(SessionStatus.connected);
    await container.pump();
    await container.read(catchUpReactionHistoryProvider(targets.last).future);
    expect(relay.queries.length, 4);
    expect(relay.queries.last.single.tags['#e'], ['message-2']);
  });
  test('offline parent waits for connection', () async {
    final relay = _ReactionRelay();
    final container = ProviderContainer(
      overrides: [
        myPubkeyProvider.overrideWithValue('me'),
        relaySessionProvider.overrideWith(() => relay),
      ],
    );
    addTearDown(container.dispose);
    container.read(relaySessionProvider);
    relay.setStatus(SessionStatus.disconnected);
    final provider = catchUpParentProvider((
      channelId: 'room',
      messageId: 'root',
    ));
    final sub = container.listen(provider, (_, _) {});
    relay.parentEvents.add(
      const NostrEvent(
        id: 'root',
        kind: 9,
        pubkey: 'a',
        createdAt: 1,
        tags: [
          ['h', 'room'],
        ],
        content: 'quoted',
        sig: '',
      ),
    );

    expect(await container.read(provider.future), isNull);
    expect(relay.parents, isEmpty);
    relay.setStatus(SessionStatus.connected);
    await container.read(provider.future);
    sub.close();
    await container.pump();
    relay.setStatus(SessionStatus.disconnected);
    await container.pump();
    expect((await container.read(provider.future))?.content, 'quoted');
    relay.setStatus(SessionStatus.connected);
    await container.pump();
    expect(relay.parents.single.ids, ['root']);
  });

  test('aux history retains direct message deletions', () async {
    final relay = _ReactionRelay()
      ..auxHistory.add(
        const NostrEvent(
          id: 'delete',
          pubkey: 'alice',
          createdAt: 9,
          kind: EventKind.deletion,
          tags: [
            ['h', 'room'],
            ['e', 'message'],
          ],
          sig: '',
          content: '',
        ),
      );
    final container = ProviderContainer(
      overrides: [
        myPubkeyProvider.overrideWithValue('me'),
        channelsProvider.overrideWith(() => _Channels()),
        relaySessionProvider.overrideWith(() => relay),
        homeAuxObserverProvider.overrideWithValue(relay.observe),
      ],
    );
    addTearDown(container.dispose);
    const target = (channelId: 'room', messageId: 'message');
    final deleted = container.listen(
      displayedMessageDeletedProvider(target),
      (_, _) {},
    );
    expect(deleted.read(), isFalse);
    expect(container.exists(catchUpReactionHistoryProvider(target)), isFalse);
    final history = await container.read(
      catchUpReactionHistoryProvider(target).future,
    );
    expect(history.map((e) => e.id), ['delete']);
    await container.pump();
    expect(deleted.read(), isTrue);
  });

  test(
    'a paused Home listener resumes with the current reactions after unrelated traffic',
    () async {
      final relay = _ReactionRelay();
      final container = ProviderContainer(
        overrides: [
          myPubkeyProvider.overrideWithValue('me'),
          relaySessionProvider.overrideWith(() => relay),
          homeAuxObserverProvider.overrideWithValue(relay.observe),
        ],
      );
      addTearDown(container.dispose);
      const target = (channelId: 'room', messageId: 'message');
      final provider = catchUpReactionsProvider(target);
      final subscription = container.listen(provider, (_, _) {});
      await container.read(catchUpReactionHistoryProvider(target).future);
      NostrEvent event(String id, String target, int kind) => NostrEvent(
        id: id,
        pubkey: 'alice',
        createdAt: 1,
        kind: kind,
        tags: [
          ['e', target],
        ],
        sig: '',
        content: '👍',
      );
      relay.deliver('room', event('old', 'message', EventKind.reaction));
      expect(subscription.read().single.emoji, '👍');
      subscription.pause();
      relay.deliver('room', event('delete', 'old', EventKind.deletion));
      for (var i = 0; i < 300; i++) {
        relay.deliver(
          'elsewhere',
          event('other-$i', 'other', EventKind.reaction),
        );
      }
      subscription.resume();
      await container.pump();
      expect(subscription.read(), isEmpty);
    },
  );

  testWidgets(
    'ordinary unread channels do not build previews or fetch reactions',
    (tester) async {
      final relay = _ReactionRelay();
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            savedPrefsProvider.overrideWithValue(prefs),
            relaySessionProvider.overrideWith(() => relay),
            myPubkeyProvider.overrideWithValue('reader'),
            channelsProvider.overrideWith(_BusyChannels.new),
            readStateProvider.overrideWith(_Reads.new),
            userCacheProvider.overrideWith(_Profiles.new),
            inboxItemsProvider.overrideWithValue(const []),
            observedInboxItemsProvider.overrideWithValue(const []),
            activityProvider.overrideWithBuild(
              (ref, notifier) async => HomeFeedResponse(
                mentions: [],
                needsAction: [],
                activity: [],
                agentActivity: [],
              ),
            ),
            catchUpCountProvider.overrideWithValue(0),
            catchUpCountReadyProvider.overrideWithValue(true),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: const CatchUpPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final container = ProviderScope.containerOf(
        tester.element(find.byType(CatchUpPage)),
        listen: false,
      );
      final entries = container.read(catchUpFeedProvider);
      expect(entries, isEmpty);
      final auxCalls = relay.queries
          .where((filters) => filters.any((f) => f.tags.containsKey('#e')))
          .length;
      expect(auxCalls, 0);
    },
  );

  testWidgets(
    'HomePage tab switches reuse both inventories and visible message bodies',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      tester.view.viewPadding = FakeViewPadding(
        bottom: 34 * tester.view.devicePixelRatio,
      );
      tester.view.padding = tester.view.viewPadding;
      addTearDown(tester.view.reset);
      await _openHome(
        tester,
        page: HomePage(
          settingsPageBuilder: (_) => const SizedBox(),
          onAgents: (_) {},
          openBestieConversation: (_, _, _) async {},
        ),
      );
      final feed = find
          .descendant(
            of: find.byType(CatchUpPage),
            matching: find.byType(CustomScrollView),
          )
          .first;
      final controller = tester.widget<CustomScrollView>(feed).controller!;
      // The lazy list refines its extent as variable-height cards appear.
      do {
        controller.jumpTo(controller.position.maxScrollExtent);
        await tester.pumpAndSettle();
      } while (controller.position.extentAfter > 0);
      final lastCard = find
          .descendant(of: feed, matching: find.byType(Card))
          .last;
      expect(
        tester.getTopLeft(find.byType(MessagesNavigationBar)).dy -
            tester.getBottomLeft(lastCard).dy,
        closeTo(16, 0.01),
      );
      controller.jumpTo(0);
      await tester.pumpAndSettle();
      const types = {
        '_FeedCard',
        '_ChannelRecap',
        '_CardMessage',
        '_ReactionBubble',
        'MessageContent',
        'ChannelsPage',
        '_ChannelTile',
      };
      final mounted = find
          .byWidgetPredicate(
            (widget) => types.contains(widget.runtimeType.toString()),
            skipOffstage: false,
          )
          .evaluate()
          .toList();
      expect(
        mounted.map((e) => e.widget.runtimeType.toString()).toSet(),
        types,
      );
      final rebuilt = <Element>{};
      final previous = debugOnRebuildDirtyWidget;
      debugOnRebuildDirtyWidget = (element, _) => rebuilt.add(element);
      try {
        for (final tab in [MobileTab.messages, MobileTab.home]) {
          tester
              .widget<MessagesNavigationBar>(find.byType(MessagesNavigationBar))
              .selectTab(tab);
          await tester.pumpAndSettle();
        }
      } finally {
        debugOnRebuildDirtyWidget = previous;
      }
      expect(
        mounted.where(rebuilt.contains).map((e) => e.widget.runtimeType),
        isEmpty,
      );
    },
  );
  testWidgets('an update in one channel rebuilds only its card', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(500, 4000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await _openHome(tester);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(CatchUpPage)),
      listen: false,
    );
    final page = tester.element(find.byType(CatchUpPage));
    final changed = tester.element(
      find.byKey(const ValueKey(('card', 'source:Walkthrough prep'))),
    );
    final unchanged = tester.element(
      find.byKey(const ValueKey(('card', 'mention'))),
    );
    final built = <Element>{};
    final previous = debugOnRebuildDirtyWidget;
    debugOnRebuildDirtyWidget = (element, _) => built.add(element);
    try {
      (container.read(channelsProvider.notifier) as _Channels).deliver(
        ObservedUnreadEvent(
          id: 'next',
          createdAt: 102,
          rootId: null,
          highPriority: false,
          countsTowardBadge: false,
          recapEvent: const NostrEvent(
            id: 'next',
            createdAt: 102,
            pubkey: 'another',
            kind: 9,
            tags: [
              ['h', 'Walkthrough prep'],
            ],
            content: 'Next message',
            sig: '',
          ),
        ),
      );
      await tester.pumpAndSettle();
    } finally {
      debugOnRebuildDirtyWidget = previous;
    }
    expect(built, contains(changed));
    expect(built, isNot(contains(unchanged)));
    expect(built, isNot(contains(page)));
  });
  testWidgets('a post arriving while Home is hidden waits for its return', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(500, 4000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final shown = ValueNotifier(true);
    addTearDown(shown.dispose);
    final inbox = ValueNotifier(inboxRows('Which frame?'));
    addTearDown(inbox.dispose);
    await _openHome(
      tester,
      liveInbox: inbox,
      page: ValueListenableBuilder(
        valueListenable: shown,
        builder: (_, visible, _) => IndexedStack(
          index: visible ? 0 : 1,
          children: [
            CatchUpPage(visible: visible),
            const SizedBox(),
          ],
        ),
      ),
    );
    final container = ProviderScope.containerOf(
      tester.element(find.byType(CatchUpPage)),
      listen: false,
    );
    final nextParent = catchUpParentProvider((
      channelId: 'mobile',
      messageId: nestedParentId,
    ));
    expect(find.text('Which shot should we keep?'), findsOneWidget);
    shown.value = false;
    await tester.pumpAndSettle();
    final home = find.descendant(
      of: find.byType(CatchUpPage, skipOffstage: false),
      matching: find.byWidgetPredicate((_) => true, skipOffstage: false),
    );
    final hidden = tester.elementList(home).toSet();
    final built = <Element>{};
    final previous = debugOnRebuildDirtyWidget;
    debugOnRebuildDirtyWidget = (element, _) => built.add(element);
    try {
      inbox.value = [
        ...buildInboxItems([
          const FeedItem(
            id: 'new-reply',
            kind: 9,
            pubkey: author,
            content: 'New reply',
            createdAt: 102,
            channelId: 'mobile',
            channelName: 'mobile',
            tags: [
              ['e', nestedParentId, '', 'reply'],
            ],
            category: 'activity',
          ),
        ]),
        ...inbox.value,
      ];
      (container.read(channelsProvider.notifier) as _Channels).deliver(
        ObservedUnreadEvent(
          id: 'next',
          createdAt: 102,
          rootId: null,
          highPriority: false,
          countsTowardBadge: false,
          recapEvent: const NostrEvent(
            id: 'next',
            createdAt: 102,
            pubkey: 'another',
            kind: 9,
            tags: [
              ['h', 'Walkthrough prep'],
            ],
            content: 'Next message',
            sig: '',
          ),
        ),
      );
      await tester.pumpAndSettle();
    } finally {
      debugOnRebuildDirtyWidget = previous;
    }
    expect(built.intersection(hidden), isEmpty);
    expect(find.text('Next message', skipOffstage: false), findsNothing);
    expect(container.exists(nextParent), isFalse);
    shown.value = true;
    await tester.pump();
    expect(find.text('Which shot should we keep?'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(container.exists(nextParent), isTrue);
    expect(find.text('New reply'), findsOneWidget);
    expect(find.text('Next message'), findsOneWidget);
  });
  for (final (ready, complete) in [
    (true, true),
    (true, false),
    (false, false),
  ]) {
    testWidgets(
      'channel activity shows only its mention and thread reply (history ready: $ready, complete channel: $complete)',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(500, 1200));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await _openHome(tester, historyReady: ready, completeWindow: complete);
        final container = ProviderScope.containerOf(
          tester.element(find.byType(CatchUpPage)),
          listen: false,
        );
        final after = container
            .read(catchUpFeedProvider)
            .where((e) => e.channel.id == 'mobile');
        expect(
          after.map((e) => e.section),
          unorderedEquals(['Mentions', 'Thread replies']),
        );
        expect(container.read(readStateProvider).contexts, isEmpty);
      },
    );
  }
  for (final at in [100, 101]) {
    testWidgets('a message arriving at $at during a swipe remains unread', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(500, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await _openHome(tester);
      await _scrollToCard(tester, 'Solo');
      await tester.pumpAndSettle();
      final card = find.byKey(const ValueKey('source:Walkthrough prep'));
      final container = ProviderScope.containerOf(
        tester.element(card),
        listen: false,
      );
      final drag = await tester.startGesture(tester.getCenter(card));
      await drag.moveBy(const Offset(-50, 0));
      await tester.pump();
      await drag.moveBy(const Offset(-65, 0));
      await tester.pump();
      final indicator = find.descendant(
        of: card,
        matching: find.byType(CircularProgressIndicator),
      );
      expect(
        tester.widget<CircularProgressIndicator>(indicator).value,
        greaterThan(0),
      );
      (container.read(channelsProvider.notifier) as _Channels).deliver(
        ObservedUnreadEvent(
          id: 'new',
          createdAt: at,
          rootId: null,
          highPriority: false,
          countsTowardBadge: false,
          recapEvent: NostrEvent(
            id: 'new',
            createdAt: at,
            pubkey: author,
            kind: 9,
            tags: const [
              ['h', 'Walkthrough prep'],
            ],
            content: 'Just arrived',
            sig: '',
          ),
        ),
      );
      await tester.pump();
      await drag.moveBy(Offset(-tester.getSize(card).width, 0));
      await tester.pump();
      expect(tester.widget<CircularProgressIndicator>(indicator).value, 1);
      await drag.up();
      await tester.pumpAndSettle();
      final entry = container
          .read(catchUpFeedProvider)
          .singleWhere((e) => e.id == 'source:Walkthrough prep');
      expect(entry.marks.keys, ['new']);
      final markers = container.read(readStateProvider).contexts;
      if (at > 100) expect(markers, {'activity:Walkthrough prep': 100});
    });
  }
  testWidgets('an incomplete empty load reports the gap', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          myPubkeyProvider.overrideWithValue('reader'),
          catchUpFeedProvider.overrideWithValue(const []),
          catchUpCountProvider.overrideWithValue(0),
          catchUpCountReadyProvider.overrideWithValue(false),
          catchUpIncompleteProvider.overrideWithValue(true),
        ],
        child: MaterialApp(theme: AppTheme.light(), home: const CatchUpPage()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Some updates couldn’t be loaded.'), findsOneWidget);
    expect(find.text('You’re all caught up.'), findsNothing);
    expect(find.byKey(const ValueKey('Collecting your updates')), findsNothing);
  });
}

class _BusyChannels extends _Channels {
  @override
  List<String> get names => List.generate(20, (i) => 'room-$i');

  @override
  Map<String, Map<String, ObservedUnreadEvent>>
  get observedUnreadEventsByChannel => {
    for (final name in names)
      name: {
        for (var i = 0; i < 50; i++)
          '$name-$i': ObservedUnreadEvent(
            id: '$name-$i',
            createdAt: 100 + i,
            rootId: null,
            highPriority: false,
            countsTowardBadge: false,
            recapEvent: NostrEvent(
              id: '$name-$i',
              pubkey: author,
              createdAt: 100 + i,
              kind: 9,
              tags: [
                ['h', name],
              ],
              content: 'Message $i',
              sig: '',
            ),
          ),
      },
  };
}

/// Serves the activity history query from [feed], or holds it on [hold].
class _HistoryRelay extends _SnapshotDeletionRelay {
  _HistoryRelay({this.hold});

  final Future<List<NostrEvent>>? hold;
  List<NostrEvent> feed = const [];

  @override
  Future<List<NostrEvent>> queryRelay(
    List<NostrFilter> filters, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    if (filters.any((filter) => filter.kinds.contains(46010))) {
      return hold ?? feed;
    }
    return super.queryRelay(filters, timeout: timeout);
  }
}
