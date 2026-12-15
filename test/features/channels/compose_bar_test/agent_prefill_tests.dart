part of '../compose_bar_test.dart';

void agentPrefillTests() {
  test('the latest own message follows the display order, not ids', () {
    final viewer = 'f' * 64;
    TimelineMessage message(String id, String agent) => TimelineMessage(
      id: id,
      pubkey: viewer,
      createdAt: 10,
      content: '',
      tags: [
        ['p', agent],
      ],
    );
    // A channel shows same-second messages in descending id order.
    final events = [message('b', 'a' * 64), message('a', 'c' * 64)];
    final latest = latestOwnMessageMentions(events, viewer: viewer);
    expect(latest?.messageId, 'a');
    expect(latest?.pubkeys, ['c' * 64]);
  });

  testWidgets('prefills the agents the viewer last tagged, never as a draft', (
    tester,
  ) async {
    final viewer = 'f' * 64;
    final agent = 'a' * 64;
    final person = 'b' * 64;
    var agentInChannel = true;
    var agentName = 'Scout';
    var scope = <TimelineMessage>[];
    List<String>? sent;
    TimelineMessage message(
      String id,
      String author,
      int at,
      List<String> tags,
    ) => TimelineMessage(
      id: id,
      pubkey: author,
      createdAt: at,
      content: '',
      tags: [
        const ['h', 'channel-1'],
        for (final key in tags) ['p', key],
      ],
    );
    Widget build() => _buildComposeBar(
      uploadService: _testUploadService(nostr.Keys.generate().nsec),
      currentPubkey: viewer,
      channels: [_makeCurrentChannel()],
      loadMembers: () async => [
        if (agentInChannel)
          ChannelMember(
            pubkey: agent,
            displayName: agentName,
            role: 'bot',
            joinedAt: DateTime(2025),
          ),
        ChannelMember(
          pubkey: person,
          displayName: 'Pat',
          role: 'member',
          joinedAt: DateTime(2025),
        ),
      ],
      prefillScopeMessages: scope,
      onSend: (_, mentions, {mediaTags = const []}) async => sent = mentions,
    );
    // The collapsed composer previews its full text, or the hint.
    String text() => find.byType(TextField).evaluate().isNotEmpty
        ? tester.widget<TextField>(find.byType(TextField)).controller!.text
        : find.text(agentName).evaluate().isNotEmpty
        ? '@$agentName '
        : find.text('Message').evaluate().isNotEmpty
        ? ''
        : 'unexpected';
    ComposeDraft? savedDraft() =>
        ProviderScope.containerOf(tester.element(find.byType(ComposeBar)))
            .read(composeDraftsProvider.notifier)
            .draftFor(composeDraftKey('channel-1'));

    // The viewer's latest message tagged an agent and a person; someone
    // else's newer message does not count. Only the agent carries forward.
    scope = [
      message('1', viewer, 10, [person]),
      message('2', viewer, 20, [agent, person]),
      message('3', person, 30, [viewer]),
    ];
    await tester.pumpWidget(build());
    await tester.pumpAndSettle();
    expect(text(), '@Scout ');
    expect(savedDraft(), isNull);

    // Typing makes it the viewer's draft, and its agent sends.
    await tester.tap(_collapsedInput);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '@Scout hi');
    await tester.pumpAndSettle();
    expect(savedDraft()?.text, '@Scout hi');
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await tester.pumpAndSettle();
    expect(sent, [agent]);
    expect(text(), isEmpty);

    // The sent message becomes the latest and prefills again.
    scope = [
      ...scope,
      message('4', viewer, 40, [agent]),
    ];
    await tester.pumpWidget(build());
    await tester.pumpAndSettle();
    expect(text(), '@Scout ');

    // A removed prefill stays removed while the composer stays shown, even
    // when the agent's name changes...
    await tester.enterText(find.byType(TextField), '');
    await tester.pumpAndSettle();
    agentName = 'Ranger';
    ProviderScope.containerOf(
      tester.element(find.byType(ComposeBar)),
    ).invalidate(channelMembersProvider('channel-1'));
    await tester.pumpAndSettle();
    expect(text(), isEmpty);

    // ...and returns when it is shown again.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(build());
    await tester.pumpAndSettle();
    expect(text(), '@Ranger ');

    // An agent no longer in the channel is not prefilled.
    await tester.pumpWidget(const SizedBox.shrink());
    agentInChannel = false;
    await tester.pumpWidget(build());
    await tester.pumpAndSettle();
    expect(text(), isEmpty);
  });

  testWidgets('prefills the viewer\'s agent in a thread level only it wrote', (
    tester,
  ) async {
    final viewer = 'f' * 64;
    final agent = 'a' * 64;
    final person = 'b' * 64;
    TimelineMessage message(String id, String author, int at) =>
        TimelineMessage(
          id: id,
          pubkey: author,
          createdAt: at,
          content: '',
          tags: const [
            ['h', 'channel-1'],
          ],
        );
    final head = message('head', agent, 10);
    var scope = [head, message('r1', agent, 20)];
    var whole = true;
    var owned = [OwnedAgentDirectoryEntry(pubkey: agent)];
    var reconnecting = false;
    Widget build() => _buildComposeBar(
      uploadService: _testUploadService(nostr.Keys.generate().nsec),
      currentPubkey: viewer,
      channels: [_makeCurrentChannel()],
      threadHeadId: head.id,
      overrides: [
        // A reconnect reloads the directory, which stays pending meanwhile.
        ownedAgentDirectoryProvider.overrideWith((ref) {
          ref.watch(_sessionProvider);
          return reconnecting
              ? Completer<List<OwnedAgentDirectoryEntry>>().future
              : Future.value(owned);
        }),
      ],
      members: [
        ChannelMember(
          pubkey: agent,
          displayName: 'Scout',
          role: 'bot',
          joinedAt: DateTime(2025),
        ),
      ],
      prefillScopeMessages: scope,
      prefillWholeLevel: whole,
      onSend: (_, _, {mediaTags = const []}) async {},
    );
    Future<String> shown() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(build());
      await tester.pumpAndSettle();
      return find.text('Scout').evaluate().isNotEmpty ? '@Scout ' : '';
    }

    expect(await shown(), '@Scout ');

    // A reconnect reloading the viewer's agents keeps the untouched prefill.
    reconnecting = true;
    ProviderScope.containerOf(
      tester.element(find.byType(ComposeBar)),
    ).read(_sessionProvider.notifier).reconnect();
    await tester.pumpAndSettle();
    expect(find.text('Scout'), findsOneWidget);
    reconnecting = false;

    // The agent's next reply keeps the key: a removed tag stays removed.
    await tester.tap(_collapsedInput);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '');
    await tester.pumpAndSettle();
    scope = [...scope, message('r2', agent, 30)];
    await tester.pumpWidget(build());
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      isEmpty,
    );

    // Any other author, someone else's agent, or a thread not yet fully
    // read, prefills nothing.
    for (final (otherScope, otherOwned, otherWhole) in [
      ([head, message('r1', person, 20)], owned, true),
      ([head, message('r1', agent, 20)], <OwnedAgentDirectoryEntry>[], true),
      ([head, message('r1', agent, 20)], owned, false),
    ]) {
      scope = otherScope;
      owned = otherOwned;
      whole = otherWhole;
      expect(await shown(), isEmpty);
    }
  });

  testWidgets('prefills same-name agents as qualified chips over plain text', (
    tester,
  ) async {
    final viewer = 'f' * 64;
    final first = 'a' * 64;
    final second = 'b' * 64;
    final third = 'c' * 64;
    List<String>? sent;
    TimelineMessage message(String id, int at, List<String> agents) =>
        TimelineMessage(
          id: id,
          pubkey: viewer,
          createdAt: at,
          content: '',
          tags: [
            const ['h', 'channel-1'],
            for (final key in agents) ['p', key],
          ],
        );
    var scope = [
      message('1', 10, [first, second]),
    ];
    Widget build() => _buildComposeBar(
      uploadService: _testUploadService(nostr.Keys.generate().nsec),
      currentPubkey: viewer,
      channels: [_makeCurrentChannel()],
      loadMembers: () async => [
        for (final key in [first, second, third])
          ChannelMember(
            pubkey: key,
            displayName: 'Jitter',
            role: 'bot',
            joinedAt: DateTime(2025),
          ),
      ],
      prefillScopeMessages: scope,
      onSend: (_, mentions, {mediaTags = const []}) async => sent = mentions,
    );
    await tester.pumpWidget(build());
    await tester.pumpAndSettle();
    // No key reaches the composer text; each chip shows its qualified
    // label, and each stays bound to its own agent.
    const prefill = '@Jitter @Jitter ';
    expect(
      find.byKey(const ValueKey('composer-agent-mention-chip')),
      findsNWidgets(2),
    );
    await tester.tap(_collapsedInput);
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      prefill,
    );
    expect(
      find.byKey(const ValueKey('composer-agent-mention-chip')),
      findsNWidgets(2),
    );
    final chipLabels = tester
        .widgetList<Text>(find.textContaining(RegExp(r'^Jitter · ')))
        .map((t) => t.data)
        .toSet();
    expect(chipLabels, hasLength(2));

    // A newer message tags a different namesake. The prefill reads the same
    // text, and its second chip is now the third agent's (review of #9699).
    scope = [
      ...scope,
      message('2', 20, [first, third]),
    ];
    await tester.pumpWidget(build());
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      prefill,
    );
    final refreshedLabels = tester
        .widgetList<Text>(find.textContaining(RegExp(r'^Jitter · ')))
        .map((t) => t.data)
        .toSet();
    expect(refreshedLabels, hasLength(2));
    expect(refreshedLabels, isNot(chipLabels));
    await tester.enterText(find.byType(TextField), '${prefill}hi');
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await tester.pumpAndSettle();
    expect(sent, [first, third]);
  });

  testWidgets('takes back an untouched prefill once it is out of date', (
    tester,
  ) async {
    final viewer = 'f' * 64;
    final agent = 'a' * 64;
    final person = 'b' * 64;
    var agentInChannel = true;
    var scope = <TimelineMessage>[];
    TimelineMessage message(String id, int at, List<String> tags) =>
        TimelineMessage(
          id: id,
          pubkey: viewer,
          createdAt: at,
          content: '',
          tags: [
            const ['h', 'channel-1'],
            for (final key in tags) ['p', key],
          ],
        );
    Widget build() => _buildComposeBar(
      uploadService: _testUploadService(nostr.Keys.generate().nsec),
      currentPubkey: viewer,
      channels: [_makeCurrentChannel()],
      loadMembers: () async => [
        if (agentInChannel)
          ChannelMember(
            pubkey: agent,
            displayName: 'Scout',
            role: 'bot',
            joinedAt: DateTime(2025),
          ),
      ],
      prefillScopeMessages: scope,
      onSend: (_, _, {mediaTags = const []}) async {},
    );
    bool shows(String text) => find.text(text).evaluate().isNotEmpty;
    void dropAgent() {
      agentInChannel = false;
      ProviderScope.containerOf(
        tester.element(find.byType(ComposeBar)),
      ).invalidate(channelMembersProvider('channel-1'));
    }

    // A newer message (sent elsewhere) that tags no agent clears the prefill.
    scope = [
      message('1', 10, [agent]),
    ];
    await tester.pumpWidget(build());
    await tester.pumpAndSettle();
    expect(shows('Scout'), isTrue);
    scope = [
      ...scope,
      message('2', 20, [person]),
    ];
    await tester.pumpWidget(build());
    await tester.pumpAndSettle();
    expect(shows('Scout'), isFalse);
    expect(shows('Message'), isTrue);

    // So does the last tagged agent leaving the channel.
    scope = [
      ...scope,
      message('3', 30, [agent]),
    ];
    await tester.pumpWidget(build());
    await tester.pumpAndSettle();
    expect(shows('Scout'), isTrue);
    dropAgent();
    await tester.pumpAndSettle();
    expect(shows('Scout'), isFalse);
    expect(shows('Message'), isTrue);

    // Text the viewer wrote is theirs, and stays.
    agentInChannel = true;
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(build());
    await tester.pumpAndSettle();
    await tester.tap(_collapsedInput);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '@Scout hi');
    await tester.pumpAndSettle();
    dropAgent();
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      '@Scout hi',
    );
  });
}

/// Stands in for the relay session the owned agent directory watches.
final _sessionProvider = NotifierProvider<_Session, int>(_Session.new);

class _Session extends Notifier<int> {
  @override
  int build() => 0;

  void reconnect() => state++;
}
