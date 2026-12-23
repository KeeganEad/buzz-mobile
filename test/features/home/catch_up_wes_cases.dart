part of 'catch_up_page_test.dart';

void _wesRegressionTests() {
  FeedItem feedMessage(
    String id,
    String text, {
    bool mention = true,
    int at = 100,
  }) => FeedItem(
    id: id,
    kind: 9,
    pubkey: author,
    content: text,
    createdAt: at,
    channelId: 'mobile',
    channelName: 'mobile',
    tags: [
      ['h', 'mobile'],
      if (!mention) ...[
        ['e', root, '', 'reply'],
        ['broadcast', '1'],
      ],
    ],
    category: mention ? 'mention' : 'activity',
  );

  testWidgets(
    'Home folds historical and live edits with the conversation edit authority',
    (tester) async {
      final relay = _ReactionRelay();
      final id = 'c' * 64;
      NostrEvent edit(String signer, int at, String content) => NostrEvent(
        id: 'edit-$at',
        kind: EventKind.streamMessageEdit,
        pubkey: signer,
        createdAt: at,
        tags: [
          ['h', 'mobile'],
          ['e', id],
        ],
        content: content,
        sig: '',
      );
      await _openHome(
        tester,
        inbox: buildInboxItems([feedMessage(id, 'original')]),
        relay: relay,
        history: [edit(author, 101, 'history edit')],
      );
      expect(find.text('history edit'), findsOneWidget);
      expect(find.text('original'), findsNothing);
      relay.deliver('mobile', edit('other', 103, 'unauthorized'));
      await tester.pumpAndSettle();
      expect(find.text('history edit'), findsOneWidget);
      relay.deliver('mobile', edit(author, 102, 'live edit'));
      await tester.pumpAndSettle();
      expect(find.text('live edit'), findsOneWidget);
      expect(find.text('unauthorized'), findsNothing);
      // The edit's tags drop the original recipients, so a name it shows
      // isn't marked as not notified.
      final link = '[@Honey](nostr:${fullNpub(author)!})';
      relay.deliver('mobile', edit(author, 104, 'Updated $link'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<MessageMentionPill>(find.byType(MessageMentionPill))
            .quiet,
        isFalse,
      );
      // The pill's profile lookup opens a live subscription; let its
      // ready window close before the tree is disposed.
      await tester.pump(const Duration(milliseconds: 500));
    },
  );
  // The newest edit can reach either source first: Home's own history for
  // the message, or the channel cache. Edit seeds from the newest of both.
  for (final newestInChannel in [false, true]) {
    testWidgets('Edit opens the newest revision when it is in the '
        '${newestInChannel ? 'channel cache' : 'Home history'}', (
      tester,
    ) async {
      final id = 'c' * 64;
      final tags = [
        ['h', 'mobile'],
      ];
      final original = NostrEvent(
        id: id,
        kind: 9,
        pubkey: author,
        createdAt: 100,
        tags: tags,
        content: 'original',
        sig: '',
      );
      final edit = NostrEvent(
        id: 'edit',
        kind: EventKind.streamMessageEdit,
        pubkey: author,
        createdAt: 101,
        tags: [
          ...tags,
          ['e', id],
        ],
        content: 'latest revision',
        sig: '',
      );
      await _openHome(
        tester,
        viewer: author,
        inbox: buildInboxItems([feedMessage(id, 'original')]),
        timeline: [original, if (newestInChannel) edit],
        history: [if (!newestInChannel) edit],
      );
      final shown = newestInChannel ? 'original' : 'latest revision';
      await Scrollable.ensureVisible(
        tester.element(find.text(shown)),
        alignment: .5,
      );
      await tester.pumpAndSettle();
      await tester.longPress(find.text(shown));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Edit message'));
      await tester.tap(find.text('Edit message'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<EditableText>(find.byType(EditableText).last)
            .controller
            .text,
        'latest revision',
      );
    });
  }
  testWidgets('Solo card follows twelve variable-height mentions', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await _openHome(
      tester,
      inbox: buildInboxItems([
        for (var i = 0; i < 13; i++)
          feedMessage(
            'mention-$i',
            List.filled(i % 4 * 5 + 1, 'mention $i').join('\n'),
            at: 120 - i,
          ),
      ]),
    );
    // Swiping the first card promotes the next one out of the list.
    final second = find.byKey(const ValueKey('mention-1'));
    Finder control(String label) =>
        find.descendant(of: second, matching: find.text(label));
    await Scrollable.ensureVisible(
      tester.element(control('See more')),
      alignment: .8,
    );
    await tester.pumpAndSettle();
    await tester.tap(control('See more'));
    await tester.pumpAndSettle();
    expect(control('Show less'), findsOneWidget);
    await tester.drag(find.text('mention 0'), const Offset(-340, 0));
    await tester.pumpAndSettle();
    expect(find.text('mention 0'), findsNothing);
    expect(control('Show less'), findsOneWidget);
    await _scrollToCard(tester, 'Solo');
    await tester.pumpAndSettle();
    expect(
      find.text('Update in Walkthrough prep').hitTestable(),
      findsOneWidget,
    );
  });
  Future<void> checkGroupDm(
    WidgetTester tester,
    int count,
    double scale,
  ) async {
    await tester.runAsync(
      () => (FontLoader(
        'Inter',
      )..addFont(rootBundle.load('assets/fonts/InterVariable.ttf'))).load(),
    );
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 960);
    addTearDown(tester.view.reset);
    tester.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final reactions = _Reactions();
    await _openHome(
      tester,
      includeDm: true,
      dmPeers: count,
      completeWindow: false,
      reactions: reactions,
      viewer: root,
      inbox: buildInboxItems([
        if (scale > 1 || count == 3)
          FeedItem(
            id: 'long-mention',
            kind: 9,
            pubkey: 'alexandra',
            content: 'Review?',
            createdAt: 120,
            channelId: 'mobile',
            channelName: 'mobile',
            tags: const [],
            category: 'mention',
          ),
        for (var i = 0; i < 3; i++)
          FeedItem(
            id: 'older-$i',
            kind: 9,
            pubkey: 'peer-$i',
            content: 'Earlier note $i',
            createdAt: 80 + i,
            channelId: 'DM',
            channelName: 'DM',
            tags: const [
              ['p', root],
            ],
            category: 'mention',
          ),
      ]),
    );
    if (count == 3) {
      final mention = find.byKey(const ValueKey('long-mention'));
      await tester.scrollUntilVisible(
        mention,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      final cue = find.descendant(
        of: mention,
        matching: find.text(' mentioned you in'),
      );
      expect(cue, findsOneWidget);
      expect(
        tester.renderObject<RenderParagraph>(cue).didExceedMaxLines,
        isFalse,
      );
      expect(
        find.bySemanticsLabel(RegExp('Alexandra Rivera mentioned you in')),
        findsWidgets,
      );
    }
    if (scale > 1) {
      final cue = find.text('Alexandra Rivera mentioned you in');
      await tester.scrollUntilVisible(
        cue,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(
        tester.renderObject<RenderParagraph>(cue).didExceedMaxLines,
        isFalse,
      );
    }
    final card = find.byKey(const ValueKey('source:DM'));
    await tester.scrollUntilVisible(
      card,
      250,
      scrollable: find.byType(Scrollable).first,
    );
    expect(
      find.descendant(
        of: card,
        matching: find.byKey(const ValueKey('inbox-dm-avatars')),
      ),
      findsOneWidget,
    );
    final container = ProviderScope.containerOf(
      tester.element(card),
      listen: false,
    );
    final profiles = container.read(userCacheProvider.notifier) as _Profiles;
    void namePeers() {
      profiles.rename('other', 'Juniper');
      for (var i = 2; i < count; i++) {
        profiles.rename('guest-$i', 'Visitor $i');
      }
    }

    if (count == 8 && scale > 1) {
      namePeers();
      await tester.pumpAndSettle();
      final label = find.descendant(
        of: card,
        matching: find.textContaining(' +'),
      );
      expect(label, findsOneWidget);
      final parts = tester.widget<Text>(label).data!.split(' +');
      final shown = parts.first.split(', ').length;
      expect(shown, inInclusiveRange(1, 5));
      expect(parts.last, '${count - shown} more');
      expect(
        find.bySemanticsLabel(RegExp('DM with Honey, .*Visitor 7')),
        findsWidgets,
      );
    } else if (scale > 1) {
      final title = find.descendant(of: card, matching: find.text('Willow'));
      expect(
        tester.renderObject<RenderParagraph>(title).didExceedMaxLines,
        isFalse,
      );
    }
    if (count >= 5 && scale == 1) {
      final overflow = find.descendant(
        of: card,
        matching: find.textContaining(RegExp(r'\+\d+ more')),
      );
      expect(overflow, findsOneWidget);
      final names = find.descendant(
        of: find.ancestor(of: overflow, matching: find.byType(Row)).first,
        matching: find.textContaining('Honey'),
      );
      final shown = tester.widget<Text>(names).data!.split(', ').length;
      expect(tester.widget<Text>(overflow).data, ' +${count - shown} more');
      expect(tester.getCenter(names).dy, tester.getCenter(overflow).dy);
      expect(
        tester.renderObject<RenderParagraph>(overflow).didExceedMaxLines,
        isFalse,
      );
    }
    List<CatchUpEntry>? saved;
    if (count == 5) {
      final before = container.read(catchUpFeedProvider);
      final labels = inboxDmLabelsProvider(
        before.firstWhere((entry) => entry.id == 'source:DM').channel,
      );
      final originalLabels = container.read(labels);
      profiles.rename('unrelated', 'Una');
      await tester.pumpAndSettle();
      expect(container.read(labels), same(originalLabels));
      expect(container.read(catchUpFeedProvider), same(before));
      profiles.rename(author, 'Hazel, Alexandria Montgomery');
      namePeers();
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: card, matching: find.textContaining('Hazel')),
        findsWidgets,
      );
      saved = [
        container
            .read(catchUpFeedProvider)
            .firstWhere((entry) => entry.id == 'source:DM'),
      ];
    }
    final cluster = find.byKey(const ValueKey('inbox-dm-avatars'));
    final peers = find.descendant(
      of: cluster,
      matching: find.byType(AvatarImage),
    );
    final portraitCount = count.clamp(1, 5);
    expect(peers, findsNWidgets(portraitCount));
    for (var i = 0; i < portraitCount; i++) {
      final face = tester.getRect(peers.at(i));
      final next = tester.getRect(peers.at((i + 1) % portraitCount));
      expect(
        face.width - (face.center - next.center).distance,
        closeTo(2, 0.01),
      );
    }
    expect(
      tester.getBottomLeft(find.text('See all messages')).dy,
      lessThan(tester.getTopLeft(find.text('Earlier note 2')).dy),
    );
    expect(find.text('2 other replies'), findsNothing);
    expect(find.text('Earlier note 0'), findsNothing);
    final messageRow = find
        .ancestor(of: find.text('Earlier note 2'), matching: find.byType(Row))
        .first;
    final sender = find.descendant(
      of: messageRow,
      matching: find.byType(AvatarImage),
    );
    expect(tester.getSize(cluster), tester.getSize(sender));
    expect(tester.getTopLeft(cluster).dx, tester.getTopLeft(sender).dx);
    expect(
      find.descendant(of: messageRow, matching: find.byType(MessageAuthorMeta)),
      findsOneWidget,
    );
    expect(find.text('Previous'), findsNothing);
    expect(find.byTooltip('React with emoji'), findsNothing);
    final target = find.text('Earlier note 2');
    await Scrollable.ensureVisible(tester.element(target), alignment: .5);
    await tester.pumpAndSettle();
    await tester.longPress(target);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('quick-reaction-more')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    tester
        .widget<EmojiPickerSheet>(find.byType(EmojiPickerSheet))
        .onSelect('👍');
    await tester.pump();
    await tester.pumpAndSettle();
    expect(reactions.target, 'older-2');
    expect(reactions.channel, 'DM');
    final state = ProviderScope.containerOf(tester.element(card));
    final visible = find.text('Earlier note 2');
    await Scrollable.ensureVisible(tester.element(visible), alignment: .5);
    await tester.pumpAndSettle();
    await tester.drag(visible, Offset(-tester.getSize(card).width * .85, 0));
    await tester.pumpAndSettle();
    expect(state.read(readStateProvider).contexts['msg:older-0'], 80);
    expect(card, findsNothing);
    // Reopen the saved card before the same profile names are available.
    if (saved != null) {
      await tester.pumpWidget(const SizedBox.shrink());
      await _openHome(
        tester,
        includeDm: true,
        dmPeers: count,
        viewer: root,
        liveFeed: ValueNotifier(saved),
        liveCount: ValueNotifier(1),
      );
      expect(saved.single.source, endsWith(', +2 more'));
      expect(find.bySemanticsLabel(saved.single.source), findsOneWidget);
      final suffix = find.descendant(
        of: card,
        matching: find.text(', +2 more'),
      );
      expect(suffix, findsOneWidget);
      expect(
        tester.renderObject<RenderParagraph>(suffix).didExceedMaxLines,
        isFalse,
      );
    }
  }

  for (final (count, scale) in [
    (2, 3.0),
    (3, 1.0),
    (4, 2.0),
    (5, 1.0),
    (8, 1.0),
    (8, 2.0),
  ]) {
    testWidgets(
      'group DM with $count participants shows portraits and each sender byline at ${scale}x',
      (tester) => checkGroupDm(tester, count, scale),
    );
  }
  testWidgets(
    'a large thread previews the newest three replies and opens the full thread',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1000, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final pane = ConversationPaneController();
      addTearDown(pane.dispose);
      final relay = _ReactionRelay();
      await _openHome(
        tester,
        pane: pane,
        relayParents: true,
        relay: relay,
        inbox: buildInboxItems([
          feedMessage(root, 'Mention at the start'),
          FeedItem(
            id: 'hidden-mention',
            kind: 9,
            pubkey: author,
            content: 'A mention in a nested branch',
            createdAt: 101,
            channelId: 'mobile',
            channelName: 'mobile',
            tags: const [
              ['e', root, '', 'root'],
              ['e', nestedParentId, '', 'reply'],
            ],
            category: 'mention',
          ),
          for (var i = 0; i < 15; i++)
            feedMessage(
              'reply-${i.toString().padLeft(2, '0')}',
              'Unread reply $i',
              mention: false,
              at: 102,
            ),
        ]),
      );
      final card = find.ancestor(
        of: find.text('Mention at the start'),
        matching: find.byType(Card),
      );
      expect(card, findsOneWidget);
      expect(find.text('Unread reply 11'), findsNothing);
      for (final i in [12, 13, 14]) {
        expect(find.text('Unread reply $i'), findsOneWidget);
      }
      final opener = find.text('Mention at the start');
      await Scrollable.ensureVisible(tester.element(opener), alignment: .5);
      await tester.pumpAndSettle();
      await tester.tap(opener);
      await tester.pumpAndSettle();
      final opened =
          pane.detailBuilder!(tester.element(find.byType(CatchUpPage)))
              as ChannelDetailPage;
      expect(opened.initialMessageId, root);
      expect(opened.initialThreadRootId, root);
      final targets = {
        for (final batch in relay.queries)
          for (final filter in batch) ...?filter.tags['#e'],
      };
      expect(targets, contains('reply-14'));
      expect(targets, isNot(contains('reply-11')));
      expect(
        find.descendant(of: card, matching: find.text('See all messages')),
        findsNothing,
      );
      final full = find.descendant(
        of: card,
        matching: find.text('See all replies'),
      );
      await Scrollable.ensureVisible(tester.element(full), alignment: .5);
      await tester.pumpAndSettle();
      await tester.tap(full);
      await tester.pumpAndSettle();
      final context = tester.element(find.byType(CatchUpPage));
      expect(
        (pane.detailBuilder!(context) as ChannelDetailPage).initialThreadRootId,
        root,
      );
      final state = ProviderScope.containerOf(context);
      final visible = find.text('Unread reply 14');
      await tester.ensureVisible(visible);
      await tester.drag(visible, Offset(-tester.getSize(card).width * .85, 0));
      await tester.pumpAndSettle();
      expect(state.read(readStateProvider).contexts['msg:reply-14'], 102);
      expect(state.read(readStateProvider).contexts['msg:reply-00'], 102);
      expect(
        state.read(readStateProvider).contexts['msg:hidden-mention'],
        isNull,
      );
      expect(state.read(readStateProvider).contexts['msg:$root'], 100);
    },
  );

  testWidgets('a new reply holds the confirmed loop count during refresh', (
    tester,
  ) async {
    List<InboxItem> replies(int count) => buildInboxItems([
      for (var i = 0; i < count; i++)
        FeedItem(
          id: 'reply-$i',
          kind: 9,
          pubkey: author,
          content: 'Reply $i',
          createdAt: 100 + i,
          channelId: 'mobile',
          channelName: 'mobile',
          tags: const [
            ['e', root, '', 'reply'],
          ],
          category: 'activity',
        ),
    ]);
    final inbox = ValueNotifier(replies(2));
    addTearDown(inbox.dispose);
    final relay = _ReactionRelay(serveThreadWindow: true);
    await _openHome(tester, liveInbox: inbox, relay: relay);
    await _scrollToCard(tester, 'Thread replies');
    await tester.pumpAndSettle();
    expect(find.text('3 more replies'), findsOneWidget);
    final refresh = Completer<int>();
    relay.nextDescendantCount = refresh.future;
    inbox.value = replies(3);
    await tester.pumpAndSettle();
    expect(find.text('Reply 2'), findsOneWidget);
    expect(find.text('3 more replies'), findsOneWidget);
    expect(find.text('See all replies'), findsNothing);
    refresh.complete(7);
    await tester.pumpAndSettle();
    expect(find.text('4 more replies'), findsOneWidget);
  });
  testWidgets('Unreads keeps replies usable when a mounted opener is deleted', (
    tester,
  ) async {
    final relay = _ReactionRelay();
    await _openHome(
      tester,
      relay: relay,
      page: ChannelUnreadsPage(
        channelId: 'mobile',
        conversation: ConversationTarget(
          channel: Channel(
            id: 'mobile',
            name: 'mobile',
            channelType: 'stream',
            visibility: 'private',
            description: '',
            createdBy: author,
            createdAt: DateTime(2026),
            memberCount: 2,
            isMember: true,
          ),
        ),
      ),
      inbox: buildInboxItems([
        feedMessage(root, 'Original mention'),
        for (var i = 0; i < 4; i++)
          feedMessage('reply-$i', 'Reply $i', mention: false),
      ]),
    );
    final opener = find.text('Original mention');
    expect(opener, findsOneWidget);
    expect(find.text('See all replies'), findsOneWidget);
    relay.deliver(
      'mobile',
      const NostrEvent(
        id: 'delete-opener',
        kind: EventKind.deletion,
        pubkey: author,
        createdAt: 110,
        tags: [
          ['e', root],
          ['h', 'mobile'],
        ],
        content: '',
        sig: '',
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    await tester.pumpAndSettle();
    expect(opener, findsNothing);
    expect(find.text('Original message was deleted.'), findsOneWidget);
    expect(find.text('See all replies'), findsOneWidget);
    final reply = find.text('Reply 3');
    await tester.ensureVisible(reply);
    await tester.tap(reply);
    await tester.pumpAndSettle();
    final destination = tester.widget<ChannelDetailPage>(
      find.byType(ChannelDetailPage).last,
    );
    expect(destination.initialMessageId, 'reply-3');
    expect(destination.initialThreadRootId, root);
  });
  testWidgets('Reply on a nested DM opens the immediate parent', (
    tester,
  ) async {
    final pane = ConversationPaneController();
    addTearDown(pane.dispose);
    await _openHome(
      tester,
      pane: pane,
      includeDm: true,
      viewer: root,
      inbox: buildInboxItems([
        FeedItem(
          id: 'older-branch',
          kind: 9,
          pubkey: author,
          content: 'Earlier DM branch',
          createdAt: 119,
          channelId: 'DM',
          channelName: 'DM',
          tags: const [
            ['e', root, '', 'root'],
            ['e', root, '', 'reply'],
          ],
          category: 'activity',
        ),
        FeedItem(
          id: 'nested',
          kind: 9,
          pubkey: author,
          content: 'Nested DM note',
          createdAt: 120,
          channelId: 'DM',
          channelName: 'DM',
          tags: const [
            ['e', root, '', 'root'],
            ['e', nestedParentId, '', 'reply'],
          ],
          category: 'activity',
        ),
      ]),
    );
    final card = find.ancestor(
      of: find.text('Nested DM note'),
      matching: find.byType(Card),
    );
    final reply = find.descendant(of: card, matching: find.text('Reply'));
    await tester.scrollUntilVisible(
      reply,
      240,
      scrollable: find.byType(Scrollable).first,
    );
    await Scrollable.ensureVisible(tester.element(reply), alignment: .5);
    await tester.pumpAndSettle();
    await tester.tap(reply);
    await tester.pumpAndSettle();
    final dest =
        pane.detailBuilder!(tester.element(find.byType(CatchUpPage)))
            as ChannelDetailPage;
    expect(dest.initialThreadRootId, nestedParentId);
    expect(dest.initialMessageId, 'nested');
    final older = find.text('Earlier DM branch');
    await Scrollable.ensureVisible(tester.element(older), alignment: .5);
    await tester.pumpAndSettle();
    await tester.longPress(older);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Reply').hitTestable().last);
    await tester.pumpAndSettle();
    final branch =
        pane.detailBuilder!(tester.element(find.byType(CatchUpPage)))
            as ChannelDetailPage;
    expect(branch.initialThreadRootId, root);
    expect(branch.initialMessageId, 'older-branch');
    final top = find.text('Update in DM');
    await tester.scrollUntilVisible(
      top,
      -250,
      scrollable: find.byType(Scrollable).first,
    );
    await Scrollable.ensureVisible(tester.element(top), alignment: .5);
    await tester.pumpAndSettle();
    await tester.longPress(top);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Reply').hitTestable().last);
    await tester.pumpAndSettle();
    final dm =
        pane.detailBuilder!(tester.element(find.byType(CatchUpPage)))
            as ChannelDetailPage;
    expect(dm.initialThreadRootId, isNull);
    expect(dm.initialMessageId, 'DM');
  });

  testWidgets('swiping a thread card reads its channel-broadcast reply', (
    tester,
  ) async {
    await _openHome(
      tester,
      inbox: buildInboxItems([
        feedMessage('broadcast', 'broadcast reply', mention: false),
      ]),
    );
    final entry = ProviderScope.containerOf(
      tester.element(find.byType(CatchUpPage)),
      listen: false,
    );
    final thread = entry
        .read(catchUpFeedProvider)
        .singleWhere((e) => e.kind == 'Threads');
    final card = find.byKey(ValueKey(thread.id));
    await tester.scrollUntilVisible(
      card,
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.drag(card, Offset(-tester.getSize(card).width * .8, 0));
    await tester.pumpAndSettle();
    expect(entry.read(readStateProvider).contexts['msg:broadcast'], 100);
    expect(
      entry.read(catchUpFeedProvider).where((e) => e.id == thread.id),
      isEmpty,
    );
  });

  testWidgets(
    'a message exposes its own accessible actions and Reply opens the existing thread',
    (tester) async {
      final pane = ConversationPaneController();
      await _openHome(tester, pane: pane);
      await _scrollToCard(tester, 'Thread replies');
      await tester.pumpAndSettle();
      final id = CustomSemanticsAction.getIdentifier(
        const CustomSemanticsAction(label: 'Message actions'),
      );
      final nodes = <SemanticsNode>[];
      void visit(SemanticsNode node) {
        final data = node.getSemanticsData();
        if (data.customSemanticsActionIds?.contains(id) == true) {
          nodes.add(node);
        }
        node.visitChildren((child) {
          visit(child);
          return true;
        });
      }

      visit(
        tester
            .binding
            .renderViews
            .single
            .owner!
            .semanticsOwner!
            .rootSemanticsNode!,
      );
      final message = nodes.singleWhere(
        (n) => n.label.contains('Keep the wide shot.'),
      );
      expect(message.getSemanticsData().flagsCollection.isHeader, isFalse);
      message.owner!.performAction(
        message.id,
        SemanticsAction.customAction,
        id,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Reply').hitTestable().last);
      await tester.pumpAndSettle();
      final page =
          pane.detailBuilder!(tester.element(find.byType(CatchUpPage)))
              as ChannelDetailPage;
      expect(page.initialThreadRootId, root);
      expect(page.initialMessageId, 'reply');
      expect(page.focusComposer, isTrue);
    },
  );
}
