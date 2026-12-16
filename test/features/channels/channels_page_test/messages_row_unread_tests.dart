part of '../channels_page_test.dart';

/// Messages has no Unread section: a row that needs you stays in its own
/// section and carries the signal itself, so the bold label, the dot, the
/// tap target and the Unreads chip all read one per-row state.
void _messagesRowUnreadTests(
  Widget Function({
    required List<Override> overrides,
    bool messages,
    VoidCallback? onSearch,
    ConversationPaneController? pane,
    ConversationStepperSlot? conversationStepper,
    Widget? soloSliver,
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
  final mention = stream('row-mention', 'mentioned');
  final reply = stream('row-reply', 'replied');
  final badge = stream('row-badge', 'two-mentions');
  final mutedMention = stream('row-muted-mention', 'muted-mention');
  final mutedBacklog = stream('row-muted-backlog', 'muted-backlog');
  final backlog = stream('row-backlog', 'backlog');
  final quiet = stream('row-quiet', 'quiet');
  final dm = Channel(
    id: 'row-dm',
    name: 'DM',
    channelType: 'dm',
    visibility: 'open',
    description: '',
    createdBy: 'alice',
    createdAt: DateTime(2025),
    memberCount: 2,
    participants: const ['Alice', 'Test'],
    participantPubkeys: const ['alice', 'aabb'],
    isMember: true,
  );
  final solo = Channel(
    id: 'row-solo',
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
  Channel soloChat(String id, String name) => Channel(
    id: id,
    name: name,
    channelType: 'stream',
    labels: const ['buzz.solo'],
    visibility: 'private',
    description: '',
    createdBy: 'aabb',
    createdAt: DateTime(2025),
    memberCount: 1,
    isMember: true,
  );
  // Read chats that fill every section's preview ahead of the rows below.
  final teamFillers = [
    for (var i = 1; i <= 6; i++) stream('row-a-team-$i', 'a-team-$i'),
  ];
  final soloFillers = [
    for (var i = 1; i <= 6; i++) soloChat('row-a-solo-$i', 'a-solo-$i'),
  ];
  // A Solo chat with something new in it, and no mention.
  final soloPlain = soloChat('row-solo-plain', 'Plain solo');
  final channels = [
    mention,
    reply,
    badge,
    mutedMention,
    mutedBacklog,
    backlog,
    quiet,
    dm,
    solo,
  ];
  // Every row an unread-looking row can be, and the ones that must not be.
  final lookUnread = {
    mention.id,
    reply.id,
    badge.id,
    mutedMention.id,
    backlog.id,
    dm.id,
    solo.id,
  };
  FeedItem event(
    String id,
    Channel channel,
    int secondsAgo, {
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
  final mentionEvent = event('mention-event', mention, 30, category: 'mention');
  // A thread reply to the reader, with nothing unread in the channel itself.
  final replyEvent = event(
    'reply-event',
    reply,
    20,
    tags: const [
      ['e', threadIdRoot, '', 'root'],
      ['e', threadIdParent, '', 'reply'],
    ],
  );
  final badgeEvents = [
    event('badge-event-1', badge, 40, category: 'mention'),
    event('badge-event-2', badge, 35, category: 'mention'),
  ];
  final mutedMentionEvent = event(
    'muted-event',
    mutedMention,
    25,
    category: 'mention',
  );
  final soloEvent = event('solo-event', solo, 15, category: 'mention');

  late _FakeReadStateNotifier readNotifier;
  late _ActivityPins pinsNotifier;

  // [active] keeps Messages' own default view (the last 7 days, five rows
  // per section) instead of listing everything; [old] chats were last active
  // a month ago.
  Future<ConversationPaneController> pumpMessages(
    WidgetTester tester, {
    bool active = false,
    Set<String> old = const {},
    List<Channel> more = const [],
    Set<String> soloUnread = const {},
    Set<String> pinned = const {},
    Set<String> muted = const {},
    Set<String> unconfirmed = const {},
    Map<String, List<ObservedUnreadEvent>> observed = const {},
    ConversationStepperSlot? stepper,
    List<FeedItem> activity = const [],
  }) async {
    final pins = _ActivityPins();
    pinsNotifier = pins;
    final every = [...channels, ...more];
    final pane = ConversationPaneController();
    addTearDown(pane.dispose);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 1400);
    addTearDown(tester.view.reset);
    if (!active) {
      await prefs().setString(
        'messages-display.v1:rows',
        '{"mode":"all","count":0}',
      );
    }
    final read = _FakeReadStateNotifier(
      ReadStateState(
        isReady: true,
        pubkey: 'aabb',
        contexts: {for (final c in every) c.id: now - 60},
        version: 1,
        forcedUnreadContexts: {dm.id: dm.id},
      ),
    );
    readNotifier = read;
    await tester.pumpWidget(
      buildTestable(
        messages: true,
        onSearch: () {},
        pane: pane,
        conversationStepper: stepper,
        soloSliver: const MePage(sliver: true),
        prefs: prefs(),
        overrides: [
          mobileSectionOrderKeyProvider.overrideWithValue('rows'),
          if (active)
            for (final c in every)
              cachedChannelFilterActivityProvider(c.id).overrideWithValue(
                AsyncData(old.contains(c.id) ? now - 30 * 86400 : now - 60),
              ),
          meUnreadChannelIdsProvider.overrideWith(
            () => _RowSoloUnread(soloUnread),
          ),
          channelMutesProvider.overrideWith(
            () => _RowMutes({
              mutedMention.id,
              mutedBacklog.id,
              ...muted,
            }, unconfirmed: unconfirmed),
          ),
          channelPinsProvider.overrideWith(() => pins),
          channelsProvider.overrideWith(
            () => _FakeNotifier(
              every,
              observedEventsByChannel: {
                backlog.id: [_observed(id: 'backlog-post', createdAt: now - 5)],
                mutedBacklog.id: [
                  _observed(id: 'muted-backlog-post', createdAt: now - 5),
                ],
                ...observed,
              },
            ),
          ),
          meGroupsProvider.overrideWith((_) => Stream.value(const MeGroups())),
          readStateProvider.overrideWith(() => read),
          activityProvider.overrideWith(
            () => _MessagesActivityTestFeed(
              HomeFeedResponse(
                mentions: [
                  mentionEvent,
                  ...badgeEvents,
                  mutedMentionEvent,
                  soloEvent,
                ],
                needsAction: const [],
                activity: [replyEvent, ...activity],
                agentActivity: const [],
              ),
            ),
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    if (pinned.isNotEmpty) {
      pins.show(pinned);
      await tester.pumpAndSettle();
    }
    return pane;
  }

  // The row, not a pin of the same chat, which shares its key.
  Finder rowOf(Channel channel) => find.byWidgetPredicate(
    (w) => w.key == ValueKey(channel.id) && w is! AnimatedPositionedDirectional,
  );
  Finder labelOf(Channel channel) => find.descendant(
    of: rowOf(channel),
    matching: find.byWidgetPredicate(
      (w) =>
          w is Text && w.maxLines == 1 && w.overflow == TextOverflow.ellipsis,
    ),
  );
  bool isBold(WidgetTester tester, Channel channel) =>
      tester.widget<Text>(labelOf(channel).first).style?.fontWeight ==
      FontWeight.w600;
  bool hasDot(Channel channel) => find
      .byKey(ValueKey('channel-attention-dot-${channel.id}'))
      .evaluate()
      .isNotEmpty;
  bool hasBadge(Channel channel) => find
      .descendant(of: rowOf(channel), matching: find.byType(UnreadCountBadge))
      .evaluate()
      .isNotEmpty;
  // What a person sees on the row: a bold label, a dot or a count.
  bool looksUnread(WidgetTester tester, Channel channel) =>
      isBold(tester, channel) || hasDot(channel) || hasBadge(channel);
  Set<String> shownRows([List<Channel> among = const []]) => {
    for (final channel in [...channels, ...among])
      if (rowOf(channel).evaluate().isNotEmpty) channel.id,
  };
  double headingY(WidgetTester tester, String label) =>
      tester.getTopLeft(find.text(label)).dy;
  double rowY(WidgetTester tester, Channel channel) =>
      tester.getTopLeft(rowOf(channel)).dy;

  void expectDestination(
    WidgetTester tester,
    ConversationPaneController pane,
    Channel channel,
    String? messageId,
    String? threadRootId, {
    bool opener = false,
  }) {
    expect(pane.selectedId, channel.id);
    final detail =
        pane.detailBuilder!(tester.element(find.byType(ChannelsPage)))
            as ChannelDetailPage;
    expect(detail.initialMessageId, messageId);
    expect(detail.initialThreadRootId, threadRootId);
    expect(detail.highlightThreadOpener, opener);
  }

  testWidgets('All has no Unread section; rows stay in their own sections', (
    tester,
  ) async {
    await pumpMessages(tester);
    expect(find.text('Unread'), findsNothing);
    expect(find.byKey(const ValueKey('activity-Unread')), findsNothing);
    final team = headingY(tester, 'Team');
    final dms = headingY(tester, 'Direct messages');
    final soloHeading = headingY(tester, 'Solo');
    for (final channel in [mention, reply, badge, mutedMention, backlog]) {
      expect(rowY(tester, channel), greaterThan(team), reason: channel.name);
    }
    expect(rowY(tester, dm), greaterThan(dms));
    expect(rowY(tester, solo), greaterThan(soloHeading));
  });

  testWidgets('a plain message in a muted DM stays quiet', (tester) async {
    final dmPlain = Channel(
      id: 'row-dm-muted-plain',
      name: 'Muted plain DM',
      channelType: 'dm',
      visibility: 'open',
      description: '',
      createdBy: 'alice',
      createdAt: DateTime(2025),
      memberCount: 2,
      participants: const ['Alice', 'Test'],
      participantPubkeys: const ['alice', 'aabb'],
      isMember: true,
    );
    await pumpMessages(
      tester,
      more: [dmPlain],
      muted: {dmPlain.id},
      activity: [event('dm-muted-plain-event', dmPlain, 10)],
    );
    expect(isBold(tester, dmPlain), isFalse);
    expect(tester.getSemantics(rowOf(dmPlain)).value, isEmpty);
  });

  testWidgets('a DM row opens its plain message over a newer thread reply', (
    tester,
  ) async {
    final dmMixed = Channel(
      id: 'row-dm-mixed',
      name: 'Mixed DM',
      channelType: 'dm',
      visibility: 'open',
      description: '',
      createdBy: 'alice',
      createdAt: DateTime(2025),
      memberCount: 2,
      participants: const ['Alice', 'Test'],
      participantPubkeys: const ['alice', 'aabb'],
      isMember: true,
    );
    final plain = event('dm-mixed-plain', dmMixed, 12);
    final pane = await pumpMessages(
      tester,
      more: [dmMixed],
      activity: [
        plain,
        event(
          'dm-mixed-reply',
          dmMixed,
          6,
          tags: const [
            ['e', threadIdRoot, '', 'root'],
            ['e', threadIdParent, '', 'reply'],
          ],
        ),
      ],
    );
    await tester.tap(rowOf(dmMixed));
    await tester.pumpAndSettle();
    expectDestination(tester, pane, dmMixed, plain.id, null);
  });

  testWidgets('a mention or reply to you is bold with a dot in its section', (
    tester,
  ) async {
    // A plain DM message with no p tag, as desktop sends it and now mobile
    // too, is addressed to the reader like a mention.
    final dmPlain = Channel(
      id: 'row-dm-plain',
      name: 'Plain DM',
      channelType: 'dm',
      visibility: 'open',
      description: '',
      createdBy: 'alice',
      createdAt: DateTime(2025),
      memberCount: 2,
      participants: const ['Alice', 'Test'],
      participantPubkeys: const ['alice', 'aabb'],
      isMember: true,
    );
    await pumpMessages(
      tester,
      more: [dmPlain],
      activity: [event('dm-plain-event', dmPlain, 10)],
    );
    final team = headingY(tester, 'Team');
    for (final channel in [mention, reply]) {
      expect(rowY(tester, channel), greaterThan(team), reason: channel.name);
      expect(isBold(tester, channel), isTrue, reason: channel.name);
      expect(hasDot(channel), isTrue, reason: channel.name);
    }
    // Direct messages show no dot; the row is bold and needs you.
    expect(isBold(tester, dmPlain), isTrue);
    expect(tester.getSemantics(rowOf(dmPlain)).value, 'Needs your attention');
    // Other rows keep the look they had: backlog is bold without a dot, a
    // row with a count shows the count, a caught-up row stays plain.
    expect(isBold(tester, backlog), isTrue);
    expect(hasDot(backlog), isFalse);
    expect(hasBadge(badge), isTrue);
    expect(
      find.descendant(of: rowOf(badge), matching: find.text('2')),
      findsOneWidget,
    );
    expect(isBold(tester, quiet), isFalse);
    expect(hasDot(quiet), isFalse);
    expect(looksUnread(tester, quiet), isFalse);
  });

  testWidgets('a mention row opens its message, a reply row its opener', (
    tester,
  ) async {
    final threadMention = stream('row-thread-mention', 'mentioned in thread');
    final dmReply = Channel(
      id: 'row-dm-reply',
      name: 'Reply DM',
      channelType: 'dm',
      visibility: 'open',
      description: '',
      createdBy: 'alice',
      createdAt: DateTime(2025),
      memberCount: 2,
      participants: const ['Alice', 'Test'],
      participantPubkeys: const ['alice', 'aabb'],
      isMember: true,
    );
    const inThread = [
      ['e', threadIdRoot, '', 'root'],
      ['e', threadIdParent, '', 'reply'],
    ];
    final soloReply = event(
      'solo-reply-only',
      soloPlain,
      15,
      tags: const [
        ['e', threadIdRoot, '', 'reply'],
      ],
    );
    final pane = await pumpMessages(
      tester,
      more: [threadMention, dmReply, soloPlain],
      activity: [
        event(
          'thread-mention-event',
          threadMention,
          28,
          category: 'mention',
          tags: inThread,
        ),
        event('dm-reply-only', dmReply, 6, tags: inThread),
        soloReply,
      ],
    );
    final team = headingY(tester, 'Team');
    expect(rowY(tester, mention), greaterThan(team));
    expect(rowY(tester, reply), greaterThan(team));

    await tester.tap(rowOf(mention));
    await tester.pumpAndSettle();
    expectDestination(tester, pane, mention, mentionEvent.id, null);

    pane.clear();
    await tester.pumpAndSettle();
    await tester.tap(rowOf(reply));
    await tester.pumpAndSettle();
    // A reply lands on its thread's opener in the channel, not in the thread.
    expectDestination(tester, pane, reply, threadIdRoot, null, opener: true);

    // So does a reply that mentions the reader, and one in a DM.
    for (final channel in [threadMention, dmReply]) {
      pane.clear();
      await tester.pumpAndSettle();
      await tester.tap(rowOf(channel));
      await tester.pumpAndSettle();
      expectDestination(
        tester,
        pane,
        channel,
        threadIdRoot,
        null,
        opener: true,
      );
    }

    // Solo shows replies inline, so it opens at the reply itself.
    pane.clear();
    await tester.pumpAndSettle();
    await tester.tap(rowOf(soloPlain));
    await tester.pumpAndSettle();
    expectDestination(
      tester,
      pane,
      soloPlain,
      soloReply.id,
      soloReply.threadHeadId,
    );

    // A Solo chat opens its mention the same way.
    pane.clear();
    await tester.pumpAndSettle();
    expect(rowY(tester, solo), greaterThan(headingY(tester, 'Solo')));
    await tester.tap(rowOf(solo));
    await tester.pumpAndSettle();
    expectDestination(tester, pane, solo, soloEvent.id, null);
  });

  Future<void> openChip(WidgetTester tester, String label) async {
    final chipBar = find.byWidgetPredicate((w) => w is FilterChipBar);
    await tester.tap(find.descendant(of: chipBar, matching: find.text(label)));
    await tester.pumpAndSettle();
  }

  Future<void> openUnreads(WidgetTester tester) => openChip(tester, 'Unreads');
  Future<void> openAll(WidgetTester tester) => openChip(tester, 'All');

  testWidgets('a muted chat stays listed and quiet unless it names you', (
    tester,
  ) async {
    // Muted: a reply to you, the DM you marked unread and a Solo chat with
    // something new, besides the muted channels every pump has.
    final stepper = ConversationStepperSlot();
    final pane = await pumpMessages(
      tester,
      more: [soloPlain],
      soloUnread: {soloPlain.id},
      muted: {reply.id, dm.id, soloPlain.id},
      stepper: stepper,
    );
    final team = headingY(tester, 'Team');
    // A mention, or a thread reply to you, still lights a muted channel.
    for (final channel in [mutedMention, reply]) {
      expect(rowY(tester, channel), greaterThan(team), reason: channel.name);
      expect(isBold(tester, channel), isTrue, reason: channel.name);
      expect(hasDot(channel), isTrue, reason: channel.name);
    }
    // Ordinary new messages list the chat in its section, but quietly.
    expect(rowY(tester, mutedBacklog), greaterThan(team));
    expect(looksUnread(tester, mutedBacklog), isFalse);
    // A screen reader hears what the row shows.
    expect(tester.getSemantics(rowOf(mutedBacklog)).value, isEmpty);
    expect(
      tester.getSemantics(rowOf(mutedMention)).value,
      'Needs your attention',
    );
    expect(rowY(tester, soloPlain), greaterThan(headingY(tester, 'Solo')));
    expect(looksUnread(tester, soloPlain), isFalse);
    // Your own Mark unread still shows.
    expect(isBold(tester, dm), isTrue);

    // Next Unread steps past what stays quiet.
    final visits = <String>{};
    for (var i = 0; i < 20; i++) {
      expect(stepper.step!(forward: true, unreadOnly: true), isTrue);
      if (!visits.add(pane.selectedId!)) break;
    }
    expect(visits, containsAll([mutedMention.id, reply.id, dm.id]));
    expect(visits, isNot(contains(mutedBacklog.id)));
    expect(visits, isNot(contains(soloPlain.id)));
    pane.clear();
    await tester.pumpAndSettle();

    // Unreads leaves out what stays quiet.
    await openUnreads(tester);
    expect(rowOf(mutedBacklog), findsNothing);
    expect(rowOf(soloPlain), findsNothing);
    for (final channel in [mutedMention, reply, dm]) {
      expect(rowOf(channel), findsOneWidget, reason: channel.name);
    }

    // A pinned muted chat is a pin like any other.
    await openAll(tester);
    final pins = find.byWidgetPredicate(
      (w) =>
          w.key == ValueKey(mutedBacklog.id) &&
          w is AnimatedPositionedDirectional,
    );
    expect(pins, findsNothing);
    pinsNotifier.show({mutedBacklog.id});
    await tester.pumpAndSettle();
    expect(pins, findsOneWidget);
    expect(rowOf(mutedBacklog), findsNothing);
  });

  testWidgets('a muted DM with attention but no target says nothing', (
    tester,
  ) async {
    final mutedDm = Channel(
      id: 'row-muted-dm',
      name: 'Muted DM',
      channelType: 'dm',
      visibility: 'open',
      description: '',
      createdBy: 'carol',
      createdAt: DateTime(2025),
      memberCount: 2,
      participants: const ['Carol', 'Test'],
      participantPubkeys: const ['carol', 'aabb'],
      isMember: true,
    );
    await pumpMessages(
      tester,
      more: [mutedDm],
      muted: {mutedDm.id},
      observed: {
        mutedDm.id: [
          _observed(
            id: 'muted-dm-post',
            createdAt: now - 5,
            highPriority: true,
          ),
        ],
      },
    );
    expect(looksUnread(tester, mutedDm), isFalse);
    expect(tester.getSemantics(rowOf(mutedDm)).value, isEmpty);
  });

  testWidgets('a muted row still showing its dot says it needs you', (
    tester,
  ) async {
    // Until the relay confirms a mute, live attention still dots the row, so
    // a screen reader hears it as on main.
    final pending = stream('row-muted-pending', 'muted-pending');
    await pumpMessages(
      tester,
      more: [pending],
      muted: {pending.id},
      unconfirmed: {pending.id},
      observed: {
        pending.id: [
          _observed(
            id: 'muted-pending-post',
            createdAt: now - 5,
            highPriority: true,
          ),
        ],
      },
    );
    expect(hasDot(pending), isTrue);
    expect(isBold(tester, pending), isFalse);
    expect(tester.getSemantics(rowOf(pending)).value, 'Needs your attention');
  });

  testWidgets('Unreads lists exactly the rows that look unread', (
    tester,
  ) async {
    await pumpMessages(tester);
    final onAll = {
      for (final channel in channels)
        if (rowOf(channel).evaluate().isNotEmpty &&
            looksUnread(tester, channel))
          channel.id,
    };
    expect(onAll, lookUnread);

    final chipBar = find.byWidgetPredicate((w) => w is FilterChipBar);
    await tester.tap(
      find.descendant(of: chipBar, matching: find.text('Unreads')),
    );
    await tester.pumpAndSettle();
    expect(find.text('Unread'), findsNothing);
    final listed = shownRows();
    expect(listed, onAll);
    for (final id in listed) {
      final channel = channels.firstWhere((c) => c.id == id);
      expect(looksUnread(tester, channel), isTrue, reason: channel.name);
    }
    // A read row and a muted chat that doesn't name you stay out.
    expect(rowOf(quiet), findsNothing);
    expect(rowOf(mutedBacklog), findsNothing);
  });

  testWidgets('an old unread chat stays under All with the 7-day view', (
    tester,
  ) async {
    // Unread DM, backlog, a Solo chat with news and a Solo mention all last
    // had activity a month ago. The default view hides old read chats only.
    final olderRead = {quiet.id};
    await pumpMessages(
      tester,
      active: true,
      more: [soloPlain],
      soloUnread: {soloPlain.id},
      old: {dm.id, backlog.id, solo.id, soloPlain.id, ...olderRead},
    );
    for (final channel in [dm, backlog, solo, soloPlain]) {
      expect(rowOf(channel), findsOneWidget, reason: channel.name);
      expect(looksUnread(tester, channel), isTrue, reason: channel.name);
    }
    expect(rowOf(quiet), findsNothing);
  });

  testWidgets('unread chats are never left behind See all', (tester) async {
    // Six read chats lead each section's five-row preview.
    await pumpMessages(
      tester,
      active: true,
      more: [...teamFillers, ...soloFillers],
    );
    expect(find.text('See all'), findsWidgets);
    expect(rowOf(teamFillers.last), findsNothing);
    for (final channel in [
      mention,
      reply,
      badge,
      mutedMention,
      backlog,
      solo,
    ]) {
      expect(rowOf(channel), findsOneWidget, reason: channel.name);
      expect(looksUnread(tester, channel), isTrue, reason: channel.name);
    }
    expect(rowOf(quiet), findsNothing);
  });

  testWidgets('Unreads leaves out read rows without adding See all', (
    tester,
  ) async {
    await pumpMessages(
      tester,
      active: true,
      old: {quiet.id},
      more: [...teamFillers, ...soloFillers],
    );
    await openUnreads(tester);
    expect(find.text('See all'), findsNothing);
    final listed = shownRows([...teamFillers, ...soloFillers]);
    expect(listed, lookUnread);
  });

  testWidgets('Next Unread steps through the Solo rows the list shows', (
    tester,
  ) async {
    final stepper = ConversationStepperSlot();
    final pane = await pumpMessages(
      tester,
      active: true,
      more: [...soloFillers, soloPlain],
      soloUnread: {soloPlain.id},
      stepper: stepper,
    );
    final soloRows = [...soloFillers, soloPlain, solo];
    final listed = {
      for (final c in soloRows)
        if (rowOf(c).evaluate().isNotEmpty) c.id,
    };
    // The unread chats ride past the five-row preview of read ones.
    expect(listed, containsAll([solo.id, soloPlain.id]));
    expect(listed.length, lessThan(soloRows.length));
    final stepped = <String>{};
    for (var i = 0; i < 40; i++) {
      expect(stepper.step!(forward: true, unreadOnly: false), isTrue);
      if (!stepped.add(pane.selectedId!)) break;
    }
    expect(
      stepped.where(soloRows.map((c) => c.id).contains),
      unorderedEquals(listed),
    );
  });

  testWidgets('an open row past the fifth stays listed once it is read', (
    tester,
  ) async {
    final stepper = ConversationStepperSlot();
    final pane = await pumpMessages(
      tester,
      active: true,
      more: teamFillers.take(5).toList(),
      stepper: stepper,
    );
    // Backlog is the sixth Team row and the first one that looks unread.
    expect(rowOf(teamFillers[4]), findsOneWidget);
    expect(rowOf(backlog), findsOneWidget);
    await tester.tap(rowOf(backlog));
    await tester.pumpAndSettle();
    expect(pane.selectedId, backlog.id);

    // Read, it no longer looks unread, yet it stays beside its open chat.
    readNotifier.markContextRead('row-backlog', now);
    await tester.pumpAndSettle();
    expect(rowOf(backlog), findsOneWidget);
    expect(looksUnread(tester, backlog), isFalse);

    // Option+Down continues from it to the next row, not from the top.
    expect(stepper.step!(forward: true, unreadOnly: false), isTrue);
    expect(pane.selectedId, mention.id);
  });

  testWidgets('Next Unread advances from an open Solo chat past the preview', (
    tester,
  ) async {
    final stepper = ConversationStepperSlot();
    final oldSolo = soloChat('row-solo-old', 'Old solo');
    final pane = await pumpMessages(
      tester,
      active: true,
      // Six read chats fill Solo's five-row preview; the old one sorts after.
      more: [...soloFillers, oldSolo],
      old: {oldSolo.id},
      stepper: stepper,
    );
    expect(rowOf(soloFillers[4]), findsOneWidget);
    expect(rowOf(oldSolo), findsNothing);
    pane.open(oldSolo.id, (_) => const SizedBox());
    await tester.pumpAndSettle();
    // Open, it stays listed though read, old and past the preview.
    expect(rowOf(oldSolo), findsOneWidget);

    // Next Unread continues from it to the next unread chat, not the top.
    expect(stepper.step!(forward: true, unreadOnly: true), isTrue);
    expect(pane.selectedId, solo.id);
  });

  testWidgets('an unread pinned chat keeps its row, cue and target in All', (
    tester,
  ) async {
    final stepper = ConversationStepperSlot();
    final pane = await pumpMessages(
      tester,
      pinned: {mention.id, quiet.id},
      stepper: stepper,
    );
    expect(find.bySemanticsLabel('Open pinned ${mention.name}'), findsOne);
    // Pins shows no unread, so the mention stays a bold row with its dot.
    expect(rowY(tester, mention), greaterThan(headingY(tester, 'Team')));
    expect(isBold(tester, mention), isTrue);
    expect(hasDot(mention), isTrue);
    // A read pinned chat leaves its section for the pins.
    expect(rowOf(quiet), findsNothing);
    await tester.tap(rowOf(mention));
    await tester.pumpAndSettle();
    expectDestination(tester, pane, mention, mentionEvent.id, null);

    // Next Unread visits the mention once, at its row, not again as a pin.
    pane.clear();
    await tester.pumpAndSettle();
    final visits = <String>[];
    for (var i = 0; i < 20; i++) {
      expect(stepper.step!(forward: true, unreadOnly: true), isTrue);
      if (visits.contains(pane.selectedId)) break;
      visits.add(pane.selectedId!);
    }
    expect(visits.where((id) => id == mention.id), hasLength(1));
  });

  testWidgets('a pinned, muted Solo chat with a mention stays in Solo', (
    tester,
  ) async {
    await pumpMessages(tester, pinned: {solo.id}, muted: {solo.id});
    // Pins shows no unread, so Solo keeps the row while its mention needs you.
    expect(find.bySemanticsLabel('Open pinned ${solo.name}'), findsOneWidget);
    expect(rowOf(solo), findsOneWidget);
    expect(rowY(tester, solo), greaterThan(headingY(tester, 'Solo')));
    expect(isBold(tester, solo), isTrue);
  });

  testWidgets('Next Unread skips the chats a closed Solo hides', (
    tester,
  ) async {
    final stepper = ConversationStepperSlot();
    final pane = await pumpMessages(
      tester,
      more: [soloPlain],
      soloUnread: {soloPlain.id},
      stepper: stepper,
    );
    await tester.tap(find.text('Solo'));
    await tester.pumpAndSettle();
    expect(rowOf(solo), findsNothing);
    final visits = <String>{};
    for (var i = 0; i < 20; i++) {
      expect(stepper.step!(forward: true, unreadOnly: true), isTrue);
      if (!visits.add(pane.selectedId!)) break;
    }
    expect(visits, isNot(contains(solo.id)));
    expect(visits, isNot(contains(soloPlain.id)));
    expect(visits, contains(mention.id));

    // Open again, its unread chats are stepped through as before.
    await tester.tap(find.text('Solo'));
    await tester.pumpAndSettle();
    pane.clear();
    await tester.pumpAndSettle();
    visits.clear();
    for (var i = 0; i < 20; i++) {
      expect(stepper.step!(forward: true, unreadOnly: true), isTrue);
      if (!visits.add(pane.selectedId!)) break;
    }
    expect(visits, containsAll([solo.id, soloPlain.id]));
  });
}

class _RowMutes extends ChannelMutesNotifier {
  _RowMutes(this.ids, {this.unconfirmed = const {}});

  final Set<String> ids;

  /// Muted here but not yet confirmed by the relay, as after an offline toggle.
  final Set<String> unconfirmed;

  @override
  ChannelMutesState build() => ChannelMutesState(
    isReady: true,
    store: ChannelMuteStore(
      channels: {
        for (final id in ids) id: ChannelMuteEntry(muted: true, updatedAt: 40),
      },
    ),
    confirmedMutedChannelIds: ids.difference(unconfirmed),
  );
}

class _RowSoloUnread extends MeUnreadChannelIds {
  _RowSoloUnread(this.ids);

  final Set<String> ids;

  @override
  Set<String> build() => ids;
}
