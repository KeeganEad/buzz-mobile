part of '../channel_detail_page_test.dart';

void threadAgentPrefillTests() {
  // Only the open level counts: its head and the head's direct replies.
  testWidgets('a thread level only the viewer\'s agent wrote prefills it', (
    tester,
  ) async {
    final head = _textMsg(id: threadIdA, pubkey: 'scout', content: 'Head');
    final branch = _textMsg(
      id: threadIdMid,
      pubkey: 'scout',
      content: 'Branch',
      createdAt: 1001,
      extraTags: const [
        ['e', threadIdA, '', 'reply'],
      ],
    );
    final nested = _textMsg(
      id: threadIdOwner,
      pubkey: 'alice',
      content: 'Nested',
      createdAt: 1002,
      extraTags: const [
        ['e', threadIdA, '', 'root'],
        ['e', threadIdMid, '', 'reply'],
      ],
    );
    final all = formatTimeline([head, branch, nested]);
    Future<bool> prefilled(TimelineMessage open) async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(
        _buildTestable(
          messages: [head],
          threadReplies: {
            threadIdA: [branch, nested],
          },
          ownedAgents: const [OwnedAgentDirectoryEntry(pubkey: 'scout')],
          users: const {
            'scout': UserProfile(
              pubkey: 'scout',
              displayName: 'Scout',
              ownerPubkey: 'self',
            ),
          },
          members: [
            ChannelMember(
              pubkey: 'self',
              role: 'owner',
              joinedAt: DateTime(2025),
            ),
            ChannelMember(
              pubkey: 'scout',
              role: 'bot',
              joinedAt: DateTime(2025),
            ),
            ChannelMember(
              pubkey: 'alice',
              role: 'member',
              joinedAt: DateTime(2025),
            ),
          ],
          home: ThreadDetailPage(
            threadHead: open,
            allMessages: all,
            channelId: _channelId,
            currentPubkey: 'self',
            isMember: true,
            isArchived: false,
          ),
        ),
      );
      await tester.pumpAndSettle();
      return find
          .descendant(
            of: find.byType(ComposeBar),
            matching: find.text('Scout', findRichText: true),
          )
          .evaluate()
          .isNotEmpty;
    }

    // Alice's reply under the branch is a level down, so it doesn't count.
    expect(await prefilled(all.firstWhere((m) => m.id == threadIdA)), isTrue);
    // Opened on the branch, her reply is in the level.
    expect(
      await prefilled(all.firstWhere((m) => m.id == threadIdMid)),
      isFalse,
    );
  });

  testWidgets('a saved preview never prefills the agent; the relay scan does', (
    tester,
  ) async {
    final head = _textMsg(id: threadIdA, pubkey: 'scout', content: 'Head');
    final branch = _textMsg(
      id: threadIdMid,
      pubkey: 'scout',
      content: 'Branch',
      createdAt: 1001,
      extraTags: const [
        ['e', threadIdA, '', 'reply'],
      ],
    );
    final relay = Completer<List<NostrEvent>>();
    final all = formatTimeline([head]);
    await tester.pumpWidget(
      _buildTestable(
        messages: [head],
        pendingThreadReplies: {threadIdA: relay.future},
        savedThreadPreview: Future.value([branch]),
        ownedAgents: const [OwnedAgentDirectoryEntry(pubkey: 'scout')],
        users: const {
          'scout': UserProfile(
            pubkey: 'scout',
            displayName: 'Scout',
            ownerPubkey: 'self',
          ),
        },
        members: [
          ChannelMember(
            pubkey: 'self',
            role: 'owner',
            joinedAt: DateTime(2025),
          ),
          ChannelMember(pubkey: 'scout', role: 'bot', joinedAt: DateTime(2025)),
        ],
        home: ThreadDetailPage(
          threadHead: all.single,
          allMessages: all,
          channelId: _channelId,
          currentPubkey: 'self',
          isMember: true,
          isArchived: false,
        ),
      ),
    );
    await tester.pumpAndSettle();
    bool prefilled() => find
        .descendant(
          of: find.byType(ComposeBar),
          matching: find.text('Scout', findRichText: true),
        )
        .evaluate()
        .isNotEmpty;

    expect(find.text('Branch'), findsOneWidget);
    expect(prefilled(), isFalse);
    relay.complete([branch]);
    await tester.pumpAndSettle();
    expect(prefilled(), isTrue);
  });
}
