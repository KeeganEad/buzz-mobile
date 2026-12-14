part of '../channels_page_test.dart';

void _messagesActivityJourney(
  Widget Function({
    required List<Override> overrides,
    bool messages,
    VoidCallback? onSearch,
    ConversationPaneController? pane,
    ConversationStepperSlot? conversationStepper,
    Widget? soloSliver,
  })
  buildTestable,
  SharedPreferences Function() prefs,
  List<Channel> testChannels,
) {
  testWidgets('Messages carries and routes unread conversation activity', (
    tester,
  ) async {
    final pane = ConversationPaneController();
    addTearDown(pane.dispose);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 900);
    addTearDown(tester.view.reset);
    final stepper = ConversationStepperSlot();
    final pins = _ActivityPins();
    final mutes = _FakeChannelMutesNotifier();
    final general = testChannels.first;
    final threadOnly = Channel(
      id: 'threads-channel',
      name: 'team-updates',
      channelType: 'stream',
      visibility: 'private',
      description: '',
      createdBy: 'alice',
      createdAt: DateTime(2025),
      memberCount: 2,
      isMember: true,
    );
    final dm = testChannels.last;
    final solo = Channel(
      id: 'solo',
      name: 'Personal planning',
      channelType: 'stream',
      labels: const ['buzz.solo'],
      visibility: 'private',
      description: '',
      createdBy: 'aabb',
      createdAt: DateTime(2025),
      memberCount: 1,
      isMember: true,
    );
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final read = _FakeReadStateNotifier(
      ReadStateState(
        isReady: true,
        pubkey: 'aabb',
        contexts: {
          general.id: now - 60,
          threadOnly.id: now - 60,
          solo.id: now - 60,
        },
        version: 1,
        forcedUnreadContexts: {dm.id: dm.id},
      ),
    );
    FeedItem event({
      required String id,
      required Channel channel,
      required int secondsAgo,
      String category = 'activity',
      List<List<String>> tags = const [],
    }) => FeedItem(
      id: id,
      kind: 9,
      pubkey: 'alice',
      content: 'Update $id',
      createdAt: now - secondsAgo,
      channelId: channel.id,
      channelName: channel.name,
      tags: tags,
      category: category,
    );
    final dmMessages = [
      for (final age in [12, 8])
        event(
          id: 'dm-message-$age',
          channel: dm,
          secondsAgo: age,
          category: 'mention',
          tags: const [
            ['p', 'aabb'],
          ],
        ),
    ];
    final dmReplies = [
      for (final root in [threadIdRoot, threadIdRoot1])
        event(
          id: 'dm-reply-$root',
          channel: dm,
          secondsAgo: 14,
          tags: [
            ['e', root, '', 'reply'],
          ],
        ),
    ];
    final olderMention = event(
      id: threadIdOldDashRoot,
      channel: general,
      secondsAgo: 40,
      category: 'mention',
    );
    final latestMention = event(
      id: threadIdR1,
      channel: general,
      secondsAgo: 30,
      category: 'mention',
      tags: const [
        ['e', threadIdRoot, '', 'root'],
        ['e', threadIdParent, '', 'reply'],
      ],
    );
    final generalReply = event(
      id: threadIdA,
      channel: general,
      secondsAgo: 20,
      tags: const [
        ['e', threadIdRoot, '', 'root'],
        ['e', threadIdParent, '', 'reply'],
      ],
    );
    final otherReply = event(
      id: threadIdBroadcast,
      channel: threadOnly,
      secondsAgo: 10,
      tags: const [
        ['e', threadIdRoot1, '', 'reply'],
        ['broadcast', '1'],
      ],
    );
    await prefs().setString('messages-display.v1:test', '{"mode":"all"}');
    await tester.pumpWidget(
      buildTestable(
        messages: true,
        onSearch: () {},
        pane: pane,
        soloSliver: const MePage(sliver: true),
        conversationStepper: stepper,
        overrides: [
          mobileSectionOrderKeyProvider.overrideWithValue('test'),
          channelPinsProvider.overrideWith(() => pins),
          channelMutesProvider.overrideWith(() => mutes),
          channelsProvider.overrideWith(
            () => _FakeNotifier(
              [general, threadOnly, dm, solo],
              observedEventsByChannel: {
                solo.id: [_observed(id: 'solo-post', createdAt: now - 5)],
              },
            ),
          ),
          meGroupsProvider.overrideWith((_) => Stream.value(const MeGroups())),
          readStateProvider.overrideWith(() => read),
          activityProvider.overrideWith(
            () => _MessagesActivityTestFeed(
              HomeFeedResponse(
                mentions: [olderMention, latestMention, ...dmMessages],
                needsAction: const [],
                activity: [generalReply, otherReply, ...dmReplies],
                agentActivity: const [],
              ),
            ),
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Mentions'), findsNothing);
    expect(find.text('Threads'), findsNothing);
    // No Unread section: rows needing you stay in their own sections.
    expect(find.text('Unread'), findsNothing);
    expect(find.text('2'), findsOneWidget);
    expect(find.text('Team'), findsOneWidget);
    expect(find.text('Direct messages'), findsOneWidget);
    expect(find.text('Solo'), findsOneWidget);
    expect(find.text('general'), findsOneWidget);
    expect(find.text(solo.name), findsOneWidget);
    expect(find.byKey(ValueKey(dm.id)), findsOneWidget);
    expect(
      find.byKey(ValueKey('channel-attention-dot-${dm.id}')),
      findsNothing,
    );
    expect(
      tester.widget<Text>(find.text(threadOnly.name)).style?.fontWeight,
      FontWeight.w600,
    );
    final title = tester.widget<Text>(find.text('general'));
    expect(title.style?.fontWeight, FontWeight.w600);
    expect(
      tester.widget<Text>(find.text(solo.name)).style?.fontWeight,
      FontWeight.w600,
    );
    expect(
      tester
          .widget<ConversationRowIcon>(
            find.ancestor(
              of: find.byKey(ValueKey('channel-icon-${general.id}')),
              matching: find.byType(ConversationRowIcon),
            ),
          )
          .emphasized,
      isTrue,
    );
    expect(
      tester
          .widget<ConversationRowIcon>(
            find.descendant(
              of: find.byKey(ValueKey(solo.id)),
              matching: find.byType(ConversationRowIcon),
            ),
          )
          .emphasized,
      isTrue,
    );

    void expectDestination(Channel channel, String? eventId, String? parent) {
      expect(pane.selectedId, channel.id);
      final detail =
          pane.detailBuilder!(tester.element(find.byType(ChannelsPage)))
              as ChannelDetailPage;
      expect(detail.initialMessageId, eventId);
      expect(detail.initialThreadRootId, parent);
    }

    // Quick filter chips sit below search and narrow the list in place. The
    // Unreads chip lists the rows that look unread, each in its own section.
    final chipBar = find.byWidgetPredicate((w) => w is FilterChipBar);
    Future<void> chip(String label) async {
      await tester.tap(
        find.descendant(of: chipBar, matching: find.text(label)),
      );
      await tester.pumpAndSettle();
    }

    final unreadRows = {general.id, threadOnly.id, dm.id, solo.id};
    await chip('Unreads');
    expect(find.text('Unread'), findsNothing);
    expect(find.text('Team'), findsOneWidget);
    expect(find.text('Direct messages'), findsOneWidget);
    expect(find.text('Solo'), findsOneWidget);
    for (final id in unreadRows) {
      expect(find.byKey(ValueKey(id)), findsOneWidget);
    }
    await chip('Favorites');
    expect(find.text('Unread'), findsNothing);
    expect(find.text('No favorites yet'), findsOneWidget);
    await chip('All');
    expect(find.text('Unread'), findsNothing);

    pins.show({general.id, threadOnly.id, solo.id});
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('Open pinned general'), findsOneWidget);
    // A pinned chat leaves its section for the pins only once read; Pins
    // shows no unread, so the unread Solo chat keeps its row too.
    expect(find.text(solo.name), findsNWidgets(2));
    expect(find.byType(SoloChatTile), findsOneWidget);
    // The chips are in the header, so the pins sit right below them.
    // Measure from a painted chip, not the bar's padding.
    final chips = find
        .descendant(of: chipBar, matching: find.byType(FilterChip))
        .first;
    final pin = find.byTooltip('general');
    final artwork = find
        .descendant(
          of: pin,
          matching: find.byWidgetPredicate(
            (w) => w is SizedBox && w.width == 64 && w.height == 64,
          ),
        )
        .first;
    // The pins sit below the chips as far as a first heading's capitals
    // would, which is as far as the chips sit below the title.
    expect(
      tester.getTopLeft(artwork).dy - tester.getBottomLeft(chips).dy,
      closeTo(
        tester.getTopLeft(chips).dy -
            tester.getBottomLeft(find.text('Messages').first).dy,
        1,
      ),
    );
    // The gap from the pins' captions to the next heading holds.
    expect(
      tester.getTopLeft(find.text('Solo')).dy -
          tester
              .getBottomLeft(
                find.descendant(of: pin, matching: find.text('general')),
              )
              .dy,
      closeTo(21.4, .5),
    );
    await tester.tap(find.byTooltip('general'));
    await tester.pumpAndSettle();
    expectDestination(general, null, null);
    await tester.tap(find.text('general').last);
    await tester.pumpAndSettle();
    expect(pane.selectedId, general.id);
    // Its unread reply keeps the pinned thread-only chat listed in Team too.
    expect(find.text(threadOnly.name), findsNWidgets(2));
    await tester.tap(pin);
    await tester.pumpAndSettle();
    final existingPage = pane.selectionKey;
    await tester.tap(pin);
    await tester.pumpAndSettle();
    expect(pane.selectionKey, existingPage);
    expect(find.text('No stream channels yet'), findsNothing);
    // Team keeps the unread pinned row, so it isn't left with only See all.
    expect(find.text(threadOnly.name), findsNWidgets(2));
    pins.show({});
    pane.clear();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey(dm.id)));
    expectDestination(dm, dmMessages.last.id, null);
    for (final message in dmMessages) {
      read.markContextRead(msgContextKey(message.id), now);
    }
    await tester.pumpAndSettle();
    final dmRow = find.byKey(ValueKey(dm.id));
    expect(
      find.descendant(of: dmRow, matching: find.text('2')),
      findsOneWidget,
    );
    await tester.tap(dmRow);
    final dmContext = tester.element(find.byType(ChannelsPage));
    final dmPage = pane.detailBuilder!(dmContext);
    Navigator.of(
      dmContext,
    ).push(MaterialPageRoute<void>(builder: (_) => dmPage));
    await tester.pumpAndSettle();
    expect(find.byType(ChannelUnreadsPage), findsOneWidget);
    final mounted = ProviderScope.containerOf(dmContext);
    (mounted.read(activityProvider.notifier) as _MessagesActivityTestFeed)
        .deliverMention(
          event(
            id: 'incoming-dm',
            channel: dm,
            secondsAgo: 0,
            category: 'mention',
            tags: const [
              ['p', 'aabb'],
            ],
          ),
        );
    await tester.pumpAndSettle();
    for (final reply in dmReplies) {
      expect(find.byKey(ValueKey(('unread-reply', reply.id))), findsOneWidget);
    }
    final firstReply = find.byKey(
      ValueKey(('unread-reply', dmReplies.first.id)),
    );
    await Scrollable.ensureVisible(tester.element(firstReply), alignment: .5);
    await tester.pumpAndSettle();
    final threadCard = find.ancestor(
      of: firstReply,
      matching: find.byType(Card),
    );
    await tester.drag(
      firstReply,
      Offset(-tester.getSize(threadCard).width * .85, 0),
    );
    await tester.pumpAndSettle();
    expect(
      read.markedContexts[msgContextKey(dmReplies.first.id)],
      dmReplies.first.createdAt,
    );
    expect(read.markedContexts[msgContextKey(dmReplies.last.id)], isNull);
    expect(read.markedContexts[msgContextKey('incoming-dm')], isNull);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.text(threadOnly.name));
    expectDestination(threadOnly, otherReply.id, null);
    // Its pin returns to the chat as it is, still at the reply.
    final selection = pane.selectionKey;
    pins.show({threadOnly.id});
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Open pinned ${threadOnly.name}'));
    await tester.pumpAndSettle();
    expect(pane.selectionKey, selection);
    expectDestination(threadOnly, otherReply.id, null);
    pins.show({});
    await tester.pumpAndSettle();
    await tester.tap(find.text('general'));
    expect(pane.selectedId, general.id);
    final context = tester.element(find.byType(ChannelsPage));
    final groupedPage = pane.detailBuilder!(context);
    Navigator.of(
      context,
    ).push(MaterialPageRoute<void>(builder: (_) => groupedPage));
    await tester.pumpAndSettle();
    expect(find.text('Unreads'), findsOneWidget);
    expect(find.byType(Card), findsNWidgets(2));
    final listBounds = tester.getRect(
      find.descendant(
        of: find.byType(ChannelUnreadsPage),
        matching: find.byType(ListView),
      ),
    );
    for (final card in find.byType(Card).evaluate()) {
      final bounds = tester.getRect(find.byWidget(card.widget));
      expect(bounds.left - listBounds.left, 4);
      expect(listBounds.right - bounds.right, 4);
    }
    expect(find.text('#general'), findsNothing);
    expect(find.text('Thread in #general'), findsNothing);
    final renderedCard = tester.widget<Card>(find.byType(Card).first);
    read.markContextRead(msgContextKey('unrelated-update'), now);
    await tester.pumpAndSettle();
    expect(tester.widget<Card>(find.byType(Card).first), same(renderedCard));
    expect(find.text('Thread reply'), findsOneWidget);
    expect(find.textContaining('mentioned you'), findsOneWidget);
    final titleNode = tester.getSemantics(
      find.bySemanticsLabel('Unreads, open general'),
    );
    expect(
      titleNode.getSemanticsData().hasAction(ui.SemanticsAction.tap),
      isTrue,
    );
    titleNode.owner!.performAction(titleNode.id, ui.SemanticsAction.tap);
    await tester.pumpAndSettle();
    final fromTitle = tester.widget<ChannelDetailPage>(
      find.byType(ChannelDetailPage),
    );
    expect(fromTitle.channel.id, general.id);
    expect(fromTitle.initialMessageId, isNull);
    expect(fromTitle.initialThreadRootId, isNull);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Unreads'), findsOneWidget);

    final standalone = find.text('Update ${olderMention.id}');
    await tester.ensureVisible(standalone);
    await tester.tap(standalone);
    await tester.pumpAndSettle();
    final channelPage = tester.widget<ChannelDetailPage>(
      find.byType(ChannelDetailPage).last,
    );
    expect(channelPage.initialMessageId, olderMention.id);
    expect(channelPage.initialThreadRootId, isNull);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    final mentionCard = find.text('Update ${latestMention.id}');
    final laterReply = find.byKey(ValueKey(('unread-reply', generalReply.id)));
    expect(
      tester.getTopLeft(mentionCard).dy,
      lessThan(tester.getTopLeft(laterReply).dy),
    );
    await tester.ensureVisible(mentionCard);
    await tester.tap(mentionCard);
    await tester.pumpAndSettle();
    final destination = tester.widget<ChannelDetailPage>(
      find.byType(ChannelDetailPage, skipOffstage: false).last,
    );
    expect(destination.initialMessageId, latestMention.id);
    expect(destination.initialThreadRootId, threadIdParent);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    mutes.setMute(muted: true, relayMuted: true);
    read.markContextRead(msgContextKey(latestMention.id), now);
    read.markContextRead(msgContextKey(olderMention.id), now);
    await tester.pumpAndSettle();
    await tester.tap(find.text('general'));
    expectDestination(general, generalReply.id, threadIdParent);

    await tester.longPress(find.text('general'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Mark read'));
    await tester.pumpAndSettle();
    expect(read.markedContexts[general.id], generalReply.createdAt);
    // Read, the muted channel stays listed like any other, quietly.
    expect(
      tester.widget<Text>(find.text('general')).style?.fontWeight,
      FontWeight.w400,
    );
    Navigator.of(
      context,
    ).push(MaterialPageRoute<void>(builder: (_) => groupedPage));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Go to channel'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<ChannelDetailPage>(find.byType(ChannelDetailPage))
          .channel
          .id,
      general.id,
    );
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(ChannelUnreadsPage), findsNothing);
    expect(find.byType(ChannelsPage), findsOneWidget);

    // Nothing is hidden, so Team needs no See all to reach the muted chat.
    expect(find.bySemanticsLabel('See all Team'), findsNothing);
    expect(find.text('general'), findsOneWidget);
    expect(find.text('team-updates'), findsOneWidget);
    mutes.setMute(muted: false, relayMuted: false);
    await tester.pumpAndSettle();
    expect(find.text('Team'), findsOneWidget);
    expect(find.text('general'), findsOneWidget);
    expect(find.text('Unread'), findsNothing);

    read.markContextRead(solo.id, now);
    await tester.pumpAndSettle();
    expect(find.text('Solo'), findsOneWidget);
    expect(find.text(solo.name), findsOneWidget);
    expect(
      tester.widget<Text>(find.text(solo.name)).style?.fontWeight,
      FontWeight.w400,
    );
    pins.show({solo.id});
    pane.clear();
    await tester.pumpAndSettle();
    expect(stepper.step!(forward: true, unreadOnly: false), isTrue);
    expectDestination(solo, null, null);
    expect(stepper.step!(forward: true, unreadOnly: false), isTrue);
    expect(pane.selectedId, isNot(solo.id));
    expect(stepper.step!(forward: false, unreadOnly: false), isTrue);
    expectDestination(solo, null, null);

    // Under a chip, Next Unread steps only through the rows it shows: no
    // pins, and a row with a mention or reply opens at it.
    await chip('Unreads');
    pane.clear();
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('Open pinned ${solo.name}'), findsNothing);
    expect(find.byKey(ValueKey(threadOnly.id)), findsOneWidget);
    expect(find.byKey(ValueKey(dm.id)), findsOneWidget);
    // Both ways, stepping wraps past the pinned Solo chat All would visit,
    // and the reply opens at its anchor.
    for (final (forward, unreadOnly, target) in [
      (true, false, threadOnly),
      (true, true, dm),
      (true, false, threadOnly),
      (false, true, dm),
      (false, false, threadOnly),
    ]) {
      expect(stepper.step!(forward: forward, unreadOnly: unreadOnly), isTrue);
      expect(pane.selectedId, target.id);
      if (target == threadOnly) {
        expectDestination(threadOnly, otherReply.id, null);
      }
    }
  });
}

class _MessagesActivityTestFeed extends ActivityNotifier {
  _MessagesActivityTestFeed(this.feed);

  final HomeFeedResponse feed;

  void deliverMention(FeedItem message) {
    state = AsyncData(
      HomeFeedResponse(
        mentions: [message, ...feed.mentions],
        activity: feed.activity,
        agentActivity: feed.agentActivity,
        needsAction: feed.needsAction,
      ),
    );
  }

  @override
  Future<HomeFeedResponse> build() async => feed;
}

class _ActivityPins extends _LandingStars {
  void show(Set<String> ids) => state = ChannelStarsState(
    isReady: true,
    store: ChannelStarStore(
      channels: {
        for (final id in ids)
          id: const ChannelStarEntry(starred: true, updatedAt: 1),
      },
    ),
  );
}
