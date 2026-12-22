part of '../channel_detail_page_test.dart';

/// An author's typing row directly under their own latest message is the
/// last row of that message's group while they are typing where that message
/// is. Everywhere else it stays a separate block with its own name and
/// avatar.
void joinedTypingTests() {
  testWidgets(
    'Solo fade keeps its height below messages and the Latest button',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(412, 924);
      tester.view.viewPadding = const FakeViewPadding(bottom: 36);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        _buildTestable(
          personalChat: true,
          signingPubkey: 'self',
          messages: [
            for (var i = 0; i < 30; i++)
              _textMsg(
                id: 'solo-$i',
                pubkey: i.isEven ? 'self' : 'scout',
                content: 'Message number $i',
                createdAt: 1000 + i,
              ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final list = find.byKey(const ValueKey('channel-message-list'));
      final latest = find.byKey(
        const ValueKey('channel-message-group-solo-29'),
      );
      final gradient = find.byKey(const ValueKey('composer-footer-gradient'));
      final dock = find.byKey(const ValueKey('channel-composer-dock'));
      final button = find.byKey(const ValueKey('channel-jump-to-latest'));
      final bubble = find.descendant(
        of: latest,
        matching: find.byKey(const ValueKey('message-text-bubble-0')),
      );
      void expectClear(Finder content) {
        final fade = tester.getRect(gradient);
        expect(fade.top, closeTo(tester.getRect(dock).top - Grid.xs, 0.1));
        expect(fade.bottom, closeTo(tester.getRect(dock).bottom, 0.1));
        expect(
          tester.getRect(content).bottom,
          lessThanOrEqualTo(fade.top + 0.1),
        );
      }

      expectClear(bubble);
      final height = tester.getSize(gradient).height;
      await tester.drag(list, const Offset(0, 1200));
      await tester.pumpAndSettle();
      expectClear(button);
      expect(tester.getSize(gradient).height, height);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expectClear(bubble);
      expect(tester.getSize(gradient).height, height);
      await tester.tap(find.text('Message'));
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      await tester.pumpAndSettle();
      expectClear(bubble);
    },
  );

  for (final (surface, kind) in const [
    ('timeline', 'channel'),
    ('timeline', 'dm'),
    ('timeline', 'solo'),
    ('thread', 'channel'),
    ('thread', 'dm'),
  ]) {
    testWidgets("typing joins its author's group: $surface in a $kind", (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      // Tall enough to show the whole conversation.
      tester.view.physicalSize = const Size(800, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final inThread = surface == 'thread';
      // Two confirmed people: messages hide the name and the avatar.
      final pair = kind != 'channel';
      // Ahead of the clock, so no typing entry expires on a slow run, and
      // clear of local midnight, so only the steps that mean to change day.
      var start = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 30;
      final end = DateTime.fromMillisecondsSinceEpoch((start + 600) * 1000);
      if (end.day != DateTime.fromMillisecondsSinceEpoch(start * 1000).day) {
        start =
            DateTime(end.year, end.month, end.day).millisecondsSinceEpoch ~/
            1000;
      }
      const request = threadIdRoot;
      final participants = ['self', 'scout'];
      final channel = !pair
          ? _testChannel
          : Channel(
              id: _channelId,
              name: 'Conversation',
              channelType: kind == 'solo' ? 'stream' : 'dm',
              labels: kind == 'solo' ? const ['buzz.solo'] : const [],
              visibility: 'private',
              description: '',
              createdBy: 'self',
              createdAt: DateTime(2025),
              memberCount: 2,
              participantPubkeys: participants,
              isMember: true,
            );
      NostrEvent message(String id, String pubkey, int at) => _textMsg(
        id: id,
        pubkey: pubkey,
        content: 'Message $id',
        createdAt: start + at,
        extraTags: [
          if (inThread && id != request) ['e', request, '', 'reply'],
        ],
      );
      TypingEntry typingBy(String pubkey, int at, {String? thread}) =>
          TypingEntry(
            pubkey: pubkey,
            threadHeadId: thread ?? (inThread ? request : null),
            expiresAtMs: (start + at) * 1000 + 8000,
          );
      final history = [message(request, 'self', 0)];
      final messages = _FakeMessagesNotifier(history);
      final typing = _FakeTypingNotifier(const []);
      await tester.pumpWidget(
        _buildTestable(
          channel: channel,
          channelsNotifier: _FakeChannelsNotifier([channel]),
          personalChat: kind == 'solo',
          messages: history,
          messagesNotifier: messages,
          typingNotifier: typing,
          disableAnimations: true,
          signingPubkey: 'self',
          huddleCurrentPubkey: 'self',
          // In the channel Scout is the viewer's agent and nothing else
          // marks it as one, so its messages draw a round avatar.
          knownAgentPubkeys: pair ? const {'scout'} : const {},
          inventoryAgents: const {'scout'},
          members: [
            if (pair)
              for (final pubkey in participants)
                ChannelMember(
                  pubkey: pubkey,
                  role: 'member',
                  joinedAt: DateTime(2025),
                ),
          ],
          users: const {
            'scout': UserProfile(pubkey: 'scout', displayName: 'Scout'),
            'alice': UserProfile(pubkey: 'alice', displayName: 'Alice'),
          },
        ),
      );
      await tester.pumpAndSettle();
      if (inThread) {
        final head = formatTimeline(history).single;
        unawaited(
          Navigator.of(tester.element(find.byType(ChannelDetailPage))).push(
            MaterialPageRoute<void>(
              builder: (_) => ThreadDetailPage(
                threadHead: head,
                allMessages: [head],
                channelId: _channelId,
                currentPubkey: 'self',
                isMember: true,
                isArchived: false,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      final page = find.byType(inThread ? ThreadDetailPage : ChannelDetailPage);
      Finder onPage(Finder finder) =>
          find.descendant(of: page, matching: finder);
      final prefix = inThread ? 'thread-message' : 'message';
      Finder row(String id) => onPage(find.byKey(ValueKey('$prefix-row-$id')));
      Finder avatarOf(String id) =>
          find.descendant(of: row(id), matching: find.byType(AvatarImage));
      // The line over a group's first row: the time, after any name.
      Finder nameLine(String id) =>
          onPage(find.byKey(ValueKey('$prefix-timestamp-$id')));
      Rect bubble(String id) => tester.getRect(
        find
            .descendant(
              of: row(id),
              matching: find.byKey(const ValueKey('message-text-bubble-0')),
            )
            .first,
      );
      final typingRow = onPage(find.byType(InlineAgentTyping));
      final typingAvatar = onPage(
        find.byKey(const ValueKey('inline-agent-typing-scout')),
      );
      final dots = onPage(find.byKey(const ValueKey('agent-typing-bubble')));
      Finder typingName(String name) =>
          find.descendant(of: typingRow, matching: find.text(name));
      Finder spoken(String label) => find.bySemanticsLabel(
        RegExp('^${RegExp.escape(label)}\$', multiLine: true),
      );
      final pill = find.byKey(const ValueKey('thread-working-dots'));
      // What the avatar on one of Scout's messages is, read where one shows.
      bool? messageAvatarIsAgent;
      Size? messageProfileButtonSize;

      /// The profile button on [avatar], the one in the row [within].
      Finder profileButton(Finder within, Finder avatar) {
        final button = find.descendant(
          of: within,
          matching: spoken('Open Scout profile'),
        );
        expect(
          tester.getSemantics(button),
          matchesSemantics(
            label: 'Open Scout profile',
            isButton: true,
            hasTapAction: true,
          ),
        );
        expect(tester.getRect(button), tester.getRect(avatar));
        return button;
      }

      /// One frame after [change]: the avatar moves within it, not later.
      Future<void> frame(void Function() change) async {
        change();
        await tester.pump();
      }

      /// The typing row is a separate block under [above]: its own name and
      /// avatar, and [above] keeps whatever avatar it shows without typing.
      void expectSeparate(
        String above,
        String name, {
        required bool avatar,
        bool underDivider = false,
      }) {
        expect(typingName(name), findsOneWidget);
        expect(typingAvatar, findsOneWidget);
        expect(
          avatarOf(above),
          avatar && !pair ? findsOneWidget : findsNothing,
        );
        final gap = tester.getRect(dots).top - bubble(above).bottom;
        expect(gap, underDivider ? greaterThan(43) : closeTo(43, 0.01));
      }

      /// The typing row is the last row of [above]'s group.
      void expectJoined(String above) {
        expect(typingRow, findsOneWidget);
        expect(typingName('Scout'), findsNothing);
        expect(spoken('Scout is typing'), findsOneWidget);
        expect(avatarOf(above), findsNothing);
        expect(typingAvatar, pair ? findsNothing : findsOneWidget);
        final dotsRect = tester.getRect(dots);
        expect(dotsRect.top - bubble(above).bottom, closeTo(1, 0.01));
        expect(dotsRect.left, bubble(above).left);
        if (!pair) {
          final avatar = tester.getRect(typingAvatar);
          expect(avatar.size, const Size(messageAvatarSize, messageAvatarSize));
          expect(avatar.bottom, dotsRect.bottom);
          expect(
            avatar.right + messageAvatarContentGap,
            closeTo(dotsRect.left, 0.01),
          );
          // The group's avatar as the message had it: the same shape and
          // the same profile button.
          expect(
            tester.widget<AvatarImage>(typingAvatar).isAgent,
            messageAvatarIsAgent,
          );
          final button = profileButton(typingRow, typingAvatar);
          expect(tester.getSize(button), messageProfileButtonSize);
        }
      }

      /// No typing row, and [id] ends its group with the avatar.
      void expectAvatarBack(String id) {
        expect(typingRow, findsNothing);
        expect(avatarOf(id), pair ? findsNothing : findsOneWidget);
      }

      // Under a request, the row is a separate block, in a pair too. A
      // thread's head has the replies divider between it and the row.
      await frame(() => typing.setEntries([typingBy('scout', 1)]));
      expectSeparate(request, 'Scout', avatar: false, underDivider: inThread);
      final gradient = onPage(
        find.byKey(const ValueKey('composer-footer-gradient')),
      );
      expect(
        tester.getRect(dots).bottom,
        lessThanOrEqualTo(tester.getRect(gradient).top),
      );
      expect(
        tester.getRect(typingAvatar).bottom,
        lessThanOrEqualTo(tester.getRect(gradient).top),
      );
      expect(spoken('Scout is typing'), findsOneWidget);

      // The reply ends the typing, as the provider's quiet period does.
      history.add(message('reply1', 'scout', 2));
      await frame(() {
        typing.setEntries(const []);
        messages.setMessages([...history]);
      });
      await tester.pumpAndSettle();
      expectAvatarBack('reply1');
      expect(nameLine('reply1'), findsOneWidget);
      final avatarLeft = pair ? null : tester.getRect(avatarOf('reply1')).left;
      TextStyle? initialStyle(Finder avatar) => tester
          .widget<Text>(find.descendant(of: avatar, matching: find.text('S')))
          .style;
      final messageInitial = pair ? null : initialStyle(avatarOf('reply1'));
      if (!pair) {
        messageProfileButtonSize = tester.getSize(
          profileButton(row('reply1'), avatarOf('reply1')),
        );
        messageAvatarIsAgent = tester
            .widget<AvatarImage>(avatarOf('reply1'))
            .isAgent;
        expect(messageAvatarIsAgent, isFalse);
      }

      // Typing again under its author's own reply joins that reply's group.
      await frame(() => typing.setEntries([typingBy('scout', 3)]));
      expectJoined('reply1');
      if (!pair) {
        // The same avatar, in the same place, one row down.
        expect(tester.getRect(typingAvatar).left, avatarLeft);
        expect(initialStyle(typingAvatar), messageInitial);
      }
      await tester.pumpAndSettle();
      expectJoined('reply1');
      if (!pair) {
        // It opens Scout's profile on a tap and for a screen reader.
        for (final viaScreenReader in [false, true]) {
          if (viaScreenReader) {
            tester.binding.renderViews.single.owner!.semanticsOwner!
                .performAction(
                  tester
                      .getSemantics(profileButton(typingRow, typingAvatar))
                      .id,
                  SemanticsAction.tap,
                );
          } else {
            await tester.tap(typingAvatar);
          }
          await tester.pumpAndSettle();
          final sheet = find.byType(UserProfileSheet);
          expect(tester.widget<UserProfileSheet>(sheet).pubkey, 'scout');
          Navigator.of(tester.element(sheet)).pop();
          await tester.pumpAndSettle();
          expectJoined('reply1');
        }
      }

      // A row for several typers is a separate block, as before.
      await frame(
        () => typing.setEntries([typingBy('scout', 3), typingBy('alice', 3)]),
      );
      expectSeparate('reply1', 'Scout and 1 other', avatar: true);
      expect(spoken('Scout and 1 other are typing'), findsOneWidget);

      // The work ends: the reply shows its avatar again in the same frame.
      await frame(() => typing.setEntries([typingBy('scout', 3)]));
      expectJoined('reply1');
      await frame(() => typing.setEntries(const []));
      expectAvatarBack('reply1');

      // A second reply arriving under the joined row joins the group at once
      // and stays joined, with no name line of its own.
      await frame(() => typing.setEntries([typingBy('scout', 4)]));
      expectJoined('reply1');
      history.add(message('reply2', 'scout', 5));
      await frame(() => messages.setMessages([...history]));
      if (!inThread) {
        // The timeline still grows the reply out of the typing bubble.
        expect(
          tester
              .widget<AgentReplyHandoff>(
                find.byKey(const ValueKey('reply-handoff-reply2')),
              )
              .animate,
          isTrue,
        );
      }
      for (final settled in [false, true]) {
        if (settled) {
          await frame(() => typing.setEntries(const []));
          await tester.pumpAndSettle();
        }
        expect(nameLine('reply1'), findsOneWidget);
        expect(nameLine('reply2'), findsNothing);
        expect(avatarOf('reply1'), findsNothing);
        // One avatar for the group. Until the typing ends, a thread keeps it
        // on the joined row; the timeline hands the row over to the reply.
        final onTyping = !pair && typingRow.evaluate().isNotEmpty;
        expect(onTyping, inThread && !settled && !pair);
        expect(typingAvatar, onTyping ? findsOneWidget : findsNothing);
        expect(
          avatarOf('reply2'),
          pair || onTyping ? findsNothing : findsOneWidget,
        );
        expect(
          bubble('reply2').top - bubble('reply1').bottom,
          closeTo(1, 0.01),
        );
      }
      // The other order: the typing ends and the reply lands a frame later.
      // The avatar goes back to the last reply, then on to the new one.
      await frame(() => typing.setEntries([typingBy('scout', 6)]));
      expectJoined('reply2');
      await frame(() => typing.setEntries(const []));
      expectAvatarBack('reply2');
      history.add(message('reply3', 'scout', 7));
      await frame(() => messages.setMessages([...history]));
      expectAvatarBack('reply3');
      expect(avatarOf('reply2'), findsNothing);
      expect(nameLine('reply3'), findsNothing);
      expect(bubble('reply3').top - bubble('reply2').bottom, closeTo(1, 0.01));

      if (!inThread) {
        // Work in the request's thread will not land under Scout's reply
        // here, so its row is a separate block. It keeps its pill: alone in
        // a DM, with the end row in a channel, never in a flat Solo chat.
        final inRequest = typingBy('scout', 8, thread: request);
        await frame(() => typing.setEntries([inRequest]));
        await tester.pumpAndSettle();
        expect(pill, kind == 'solo' ? findsNothing : findsOneWidget);
        if (kind == 'dm') {
          expectAvatarBack('reply3');
        } else {
          expectSeparate('reply3', 'Scout', avatar: true);
          // The viewer's working agent keeps the agent shape there.
          expect(tester.widget<AvatarImage>(typingAvatar).isAgent, isTrue);
        }
        // Typing here as well is a message on its way here: it joins.
        await frame(() => typing.setEntries([inRequest, typingBy('scout', 8)]));
        expect(pill, kind == 'solo' ? findsNothing : findsOneWidget);
        expectJoined('reply3');
      }

      // Someone else posts: the row stays at the end, under their message,
      // as a separate block, and the reply above has its avatar back.
      await frame(() => typing.setEntries([typingBy('scout', 9)]));
      expectJoined('reply3');
      final other = pair ? 'self' : 'alice';
      history.add(message('other', other, 10));
      await frame(() => messages.setMessages([...history]));
      expectSeparate('other', 'Scout', avatar: true);
      expect(avatarOf('reply3'), pair ? findsNothing : findsOneWidget);
      history.add(message('reply4', 'scout', 11));
      await frame(() {
        typing.setEntries(const []);
        messages.setMessages([...history]);
      });
      expectAvatarBack('reply4');

      // Long work stays joined. Typing that goes on past 300 seconds is
      // still the group's last row, and is again once someone else who
      // typed as well has stopped.
      await frame(() => typing.setEntries([typingBy('scout', 12)]));
      expectJoined('reply4');
      await frame(() => typing.setEntries([typingBy('scout', 11 + 301)]));
      expectJoined('reply4');
      await frame(
        () => typing.setEntries([
          typingBy('scout', 11 + 302),
          typingBy('alice', 11 + 302),
        ]),
      );
      expectSeparate('reply4', 'Scout and 1 other', avatar: true);
      await frame(() => typing.setEntries([typingBy('scout', 11 + 303)]));
      expectJoined('reply4');

      // The message that work ends in groups as any message does: this late,
      // it starts a group of its own and the reply has its avatar back.
      const late = 11 + 304;
      history.add(message('late', 'scout', late));
      await frame(() => messages.setMessages([...history]));
      expect(nameLine('late'), findsOneWidget);
      expect(avatarOf('reply4'), pair ? findsNothing : findsOneWidget);
      await frame(() => typing.setEntries(const []));
      expectAvatarBack('late');

      // Joined typing also goes on into another day. Once it has stopped,
      // typing that starts this late is a separate block.
      const days = 2 * 24 * 60 * 60;
      await frame(() => typing.setEntries([typingBy('scout', late + 1)]));
      expectJoined('late');
      await frame(() => typing.setEntries([typingBy('scout', late + days)]));
      expectJoined('late');
      await frame(() => typing.setEntries(const []));
      expectAvatarBack('late');
      await frame(
        () => typing.setEntries([typingBy('scout', late + days + 1)]),
      );
      expectSeparate('late', 'Scout', avatar: true);
      expect(tester.takeException(), isNull);
      semantics.dispose();
    });
  }
}
