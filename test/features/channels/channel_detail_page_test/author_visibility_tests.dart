part of '../channel_detail_page_test.dart';

void messageAuthorVisibilityTests() {
  for (final reduced in [false, true]) {
    testWidgets(
      'details opener keeps its reply adjacent, reduce motion=$reduced',
      (tester) async {
        if (reduced) {
          tester.platformDispatcher.accessibilityFeaturesTestValue =
              const FakeAccessibilityFeatures(reduceMotion: true);
          addTearDown(
            tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
          );
        }
        final events = [
          _textMsg(
            id: threadIdRoot,
            pubkey: 'agent',
            content:
                'Opening\n\nSecond paragraph\n\nThird paragraph\n\nLast paragraph',
            createdAt: 900,
            extraTags: const [
              ['audience', 'details'],
            ],
          ),
          _textMsg(
            id: threadIdA,
            pubkey: 'self',
            content: 'Reply',
            createdAt: 901,
            extraTags: const [
              ['e', threadIdRoot, '', 'reply'],
            ],
          ),
        ];
        final replies = Completer<List<NostrEvent>>();
        final messages = formatTimeline(events.take(1).toList());
        await tester.pumpWidget(
          _buildTestable(
            messages: [events.first],
            pendingThreadReplies: {threadIdRoot: replies.future},
            users: const {
              'agent': UserProfile(
                pubkey: 'agent',
                displayName: 'Agent',
                ownerPubkey: 'self',
              ),
            },
            signingPubkey: 'self',
            home: ThreadDetailPage(
              threadHead: messages.firstWhere((m) => m.id == threadIdRoot),
              allMessages: messages,
              channelId: _channelId,
              currentPubkey: 'self',
              isMember: true,
              isArchived: false,
            ),
          ),
        );
        await tester.pumpAndSettle();
        // An empty loading snapshot cannot establish that the opener is
        // the latest reply. Keep a deliberate expansion across hydration.
        expect(find.text('Show more'), findsOneWidget);
        await tester.tap(find.text('Show more'));
        await tester.pumpAndSettle();
        final opening = find.text('Opening', findRichText: true).first;
        final original = tester.element(opening);
        replies.complete([events.last]);
        await tester.pumpAndSettle();
        expect(tester.element(opening), same(original));
        expect(find.text('Show less'), findsOneWidget);
        await tester.tap(find.text('Show less'));
        await tester.pumpAndSettle();
        final head = find.byKey(
          const ValueKey('thread-message-group-$threadIdRoot'),
        );
        final reply = find.byKey(
          const ValueKey('thread-message-group-$threadIdA'),
        );
        double gap() =>
            tester.getTopLeft(reply).dy - tester.getBottomLeft(head).dy;
        final initial = gap();
        final previous = debugOnRebuildDirtyWidget;
        addTearDown(() => debugOnRebuildDirtyWidget = previous);
        final builds = <String>[];
        debugOnRebuildDirtyWidget = (element, builtOnce) {
          final name = element.widget.runtimeType.toString();
          if (name == '_ThreadDetailView' || name == '_ThreadMessageList') {
            builds.add(name);
          }
          previous?.call(element, builtOnce);
        };
        for (final label in ['Show more', 'Show less']) {
          final start = tester.getSize(head).height;
          await tester.tap(find.text(label));
          await tester.pump();
          final first = tester.getSize(head).height;
          expect(gap(), closeTo(initial, .01));
          await tester.pump(const Duration(milliseconds: 72));
          final mid = tester.getSize(head).height;
          expect(gap(), closeTo(initial, .01));
          await tester.pumpAndSettle(const Duration(milliseconds: 16));
          final end = tester.getSize(head).height;
          expect(end, isNot(start));
          expect(
            reduced ? first : mid,
            reduced
                ? closeTo(end, .01)
                : inExclusiveRange(
                    start < end ? start : end,
                    start < end ? end : start,
                  ),
          );
          expect(builds, isEmpty);
        }
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );
  }
  for (final thread in [false, true]) {
    for (final reduced in [false, true]) {
      testWidgets(
        'opening long details preserves reading position, thread=$thread reduced=$reduced',
        (tester) async {
          if (reduced) {
            tester.platformDispatcher.accessibilityFeaturesTestValue =
                const FakeAccessibilityFeatures(reduceMotion: true);
            addTearDown(
              tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
            );
          }
          final events = [
            _textMsg(
              id: threadIdRoot,
              pubkey: 'self',
              content: 'Question',
              createdAt: 900,
            ),
            for (var i = 0; i < 12; i++)
              _textMsg(
                id: i.toRadixString(16).padLeft(64, '0'),
                pubkey: 'agent',
                content: i < 11
                    ? 'Earlier reply'
                    : "Brief $i\n\n${List.filled(100, 'Supporting material').join('  \n')}",
                createdAt: 1000 + i,
                extraTags: [
                  if (thread) ['e', threadIdRoot, '', 'reply'],
                  ['audience', 'details'],
                ],
              ),
          ];
          final messages = formatTimeline(events);
          await tester.pumpWidget(
            _buildTestable(
              messages: events,
              threadReplies: {threadIdRoot: events.skip(1).toList()},
              signingPubkey: 'self',
              personalChat: !thread,
              users: const {
                'agent': UserProfile(
                  pubkey: 'agent',
                  displayName: 'Agent',
                  ownerPubkey: 'other',
                ),
              },
              home: thread
                  ? ThreadDetailPage(
                      threadHead: messages.firstWhere(
                        (m) => m.id == threadIdRoot,
                      ),
                      allMessages: messages,
                      channelId: _channelId,
                      currentPubkey: 'self',
                      isMember: true,
                      isArchived: false,
                    )
                  : null,
            ),
          );
          await tester.pumpAndSettle();

          final brief = find.text('Brief 11', findRichText: true).first;
          final top = tester.getTopLeft(brief).dy;
          await tester.tap(find.text('Show more'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 80));
          expect(tester.getTopLeft(brief).dy, closeTo(top, 1));
          await tester.pumpAndSettle();
          expect(tester.getTopLeft(brief).dy, closeTo(top, 1));
          await tester.drag(brief, const Offset(0, -140));
          await tester.pumpAndSettle();
          expect(tester.getTopLeft(brief).dy, lessThan(top - 50));
        },
      );
    }
    testWidgets(
      'only the latest own agent details start open, thread=$thread',
      (tester) async {
        final events = [
          _textMsg(
            id: threadIdRoot,
            pubkey: 'self',
            content: 'Question',
            createdAt: 900,
          ),
          for (var i = 0; i < 2; i++)
            _textMsg(
              id: 'response-$i',
              pubkey: 'agent',
              content: 'Brief $i\n\nSupporting material $i',
              createdAt: 1000 + i,
              extraTags: [
                if (thread) ['e', threadIdRoot, '', 'reply'],
                ['audience', 'details'],
              ],
            ),
        ];
        final messages = formatTimeline(events);
        await tester.pumpWidget(
          _buildTestable(
            messages: events,
            signingPubkey: 'self',
            personalChat: !thread,
            users: const {
              'agent': UserProfile(
                pubkey: 'agent',
                displayName: 'Agent',
                ownerPubkey: 'self',
              ),
            },
            home: thread
                ? ThreadDetailPage(
                    threadHead: messages.firstWhere(
                      (m) => m.id == threadIdRoot,
                    ),
                    allMessages: messages,
                    channelId: _channelId,
                    currentPubkey: 'self',
                    isMember: true,
                    isArchived: false,
                  )
                : null,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Show more'), findsOneWidget);
        expect(find.text('Show less'), findsOneWidget);
        await tester.tap(find.text('Show less'));
        await tester.pumpAndSettle();
        expect(find.text('Show more'), findsNWidgets(2));
        await tester.tap(find.text('Show more').last);
        await tester.pumpAndSettle();
        expect(find.text('Show less'), findsOneWidget);
      },
    );
  }

  for (final dark in [false, true]) {
    for (final kind in [
      'dm',
      'solo',
      'group',
      'channel',
      'pair-channel',
      'unknown',
      'outsider',
      'stale-dm',
    ]) {
      testWidgets('message identity: $kind dark=$dark', (tester) async {
        final participants = kind == 'unknown'
            ? <String>[]
            : [
                'self',
                'alice',
                if (kind == 'group' || kind == 'channel' || kind == 'stale-dm')
                  'bob',
              ];
        final channel = Channel(
          id: _channelId,
          name: 'Conversation',
          channelType:
              kind == 'channel' || kind == 'pair-channel' || kind == 'solo'
              ? 'stream'
              : 'dm',
          labels: kind == 'solo' ? const ['buzz.solo'] : const [],
          visibility: 'private',
          description: '',
          createdBy: 'self',
          createdAt: DateTime(2025),
          memberCount: participants.length,
          participantPubkeys: participants,
          isMember: true,
        );
        final channels = _FakeChannelsNotifier([channel]);
        await tester.pumpWidget(
          _buildTestable(
            channel: channel,
            channelsNotifier: channels,
            personalChat: kind == 'solo',
            darkTheme: dark,
            signingPubkey: 'self',
            members: [
              for (final pubkey in participants.where(
                (key) => kind != 'stale-dm' || key != 'bob',
              ))
                ChannelMember(
                  pubkey: pubkey,
                  role: 'member',
                  joinedAt: DateTime(2025),
                ),
            ],
            users: const {
              'self': UserProfile(pubkey: 'self', displayName: 'Me'),
              'alice': UserProfile(pubkey: 'alice', displayName: 'Alice'),
              'bob': UserProfile(pubkey: 'bob', displayName: 'Bob'),
            },
            messages: [
              _textMsg(
                id: 'incoming',
                pubkey: kind == 'outsider' ? 'bob' : 'alice',
                content: List.filled(
                  6,
                  'A message that fills the available width.',
                ).join(' '),
              ),
              _textMsg(
                id: 'outgoing',
                pubkey: 'self',
                content: List.filled(
                  6,
                  'An outgoing message filling its width.',
                ).join(' '),
                createdAt: 1100,
              ),
            ],
          ),
        );
        await tester.pumpAndSettle();
        // Live activity replaces the Channel object; rows must not be told
        // to recompute identity unless the confirmed pair itself changes.
        final container = ProviderScope.containerOf(
          tester.element(find.byType(ChannelDetailPage)),
        );
        var pairNotifications = 0;
        final pairSubscription = container.listen(
          confirmedConversationPairProvider(_channelId),
          (_, _) => pairNotifications++,
        );
        channels.setChannels([channel.copyWith(lastMessageAt: DateTime(2026))]);
        await tester.pump();
        expect(pairNotifications, 0);
        pairSubscription.close();
        final name = find.byKey(const ValueKey('message-author-incoming'));
        final hidesName =
            kind == 'dm' || kind == 'solo' || kind == 'pair-channel';
        expect(name, hidesName ? findsNothing : findsOneWidget);
        final incomingRow = find.byKey(const ValueKey('message-row-incoming'));
        final outgoingRow = find.byKey(const ValueKey('message-row-outgoing'));
        final incomingAvatars = find.descendant(
          of: incomingRow,
          matching: find.byType(AvatarImage),
        );
        expect(incomingAvatars, hidesName ? findsNothing : findsOneWidget);
        double bubbleWidth(Finder row) => tester
            .getSize(
              find
                  .descendant(
                    of: row,
                    matching: find.byKey(
                      const ValueKey('message-text-bubble-0'),
                    ),
                  )
                  .first,
            )
            .width;
        final productionCap =
            MediaQuery.sizeOf(tester.element(incomingRow)).width * 3 / 4;
        expect(
          bubbleWidth(incomingRow),
          closeTo(productionCap + (hidesName ? 48 : 0), 0.1),
        );
        expect(bubbleWidth(outgoingRow), closeTo(productionCap, 0.1));

        expect(
          find.descendant(of: outgoingRow, matching: find.byType(AvatarImage)),
          findsNothing,
        );

        expect(
          find.byKey(const ValueKey('message-timestamp-incoming')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('message-timestamp-outgoing')),
          findsOneWidget,
        );
        final ownName = find.byKey(const ValueKey('message-author-outgoing'));
        final hidesOwnName = hidesName || kind == 'outsider';
        expect(ownName, hidesOwnName ? findsNothing : findsOneWidget);
        if (!hidesOwnName) {
          expect(tester.widget<Text>(ownName).data, 'You');
        }
        if (!hidesName) {
          final context = tester.element(name);
          expect(
            tester.widget<Text>(name).style?.color,
            context.tertiaryTextColor,
          );
        }
        final root = _textMsg(
          id: 'incoming',
          pubkey: kind == 'outsider' ? 'bob' : 'alice',
          content: List.filled(
            6,
            'A message that fills the available width.',
          ).join(' '),
        );
        unawaited(
          Navigator.of(tester.element(incomingRow)).push(
            MaterialPageRoute<void>(
              builder: (_) => ThreadDetailPage(
                threadHead: formatTimeline([root]).single,
                allMessages: formatTimeline([root]),
                channelId: _channelId,
                currentPubkey: 'self',
                isMember: true,
                isArchived: false,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final threadRow = find.byKey(
          const ValueKey('thread-message-row-incoming'),
        );
        expect(threadRow, findsOneWidget);
        expect(
          bubbleWidth(threadRow),
          closeTo(productionCap + (hidesName ? 48 : 0), 0.1),
        );
        expect(
          find.descendant(of: threadRow, matching: find.byType(AvatarImage)),
          hidesName ? findsNothing : findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      });
    }
  }
}
