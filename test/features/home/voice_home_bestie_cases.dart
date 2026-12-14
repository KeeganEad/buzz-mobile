part of 'voice_home_test.dart';

void _bestieCases() {
  testWidgets(
    'voice opens private Top Channels, changes range and drills down',
    (tester) async {
      tester.view.physicalSize = const Size(780, 1536);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final now = DateTime(2026, 12, 9, 19);
      final relay = _HomeActivityRelay(now);
      final capture = [
        _HomeSpeech(),
        _HomeSpeech(),
        _HomeSpeech(),
        _HomeSpeech(),
      ].iterator;
      final spoken = captureSpokenReplies();
      Channel channel(String id, String name, {String type = 'stream'}) =>
          Channel(
            id: id,
            name: name,
            description: '',
            createdBy: 'owner',
            createdAt: now,
            memberCount: 2,
            visibility: 'open',
            channelType: type,
            isMember: true,
          );
      await withClock(Clock.fixed(now), () async {
        await tester.pumpWidget(
          await buildHome(
            textScale: 1.4,
            teamChannels: [
              channel('general', 'General'),
              channel('launch', 'Launch'),
              channel('research', 'Research'),
              channel('private', 'Private DM', type: 'dm'),
            ],
            loadBrief: () async => null,
            extraOverrides: [
              deviceTranscriptionProvider.overrideWithValue(() {
                capture.moveNext();
                return capture.current;
              }),
              homeVoiceRecorderFactoryProvider.overrideWithValue(
                _HomeRecorder.new,
              ),
              relaySessionProvider.overrideWith(() => relay),
              homeConversationProvider.overrideWithValue((
                _,
                _, {
                previousLookup,
                result,
              }) async {
                fail(
                  'A private chart command went to the conversation service',
                );
              }),
            ],
          ),
        );
        await tester.pumpAndSettle();
        await openLauncher(tester);
        await wakeAgent(tester);
        Future<void> say(String text) async {
          await tester.tap(find.bySemanticsLabel('Finish voice command'));
          capture.current.result.complete(text);
          await tester.pumpAndSettle();
        }

        await say('Show me the three most active channels today.');
        expect(find.text('Top Channels'), findsOneWidget);
        expect(find.text('Private DM'), findsNothing);
        expect(
          tester.getTopLeft(find.text('General')).dy,
          lessThan(tester.getTopLeft(find.text('Launch')).dy),
        );
        expect(
          tester.getTopLeft(find.text('Launch')).dy,
          lessThan(tester.getTopLeft(find.text('Research')).dy),
        );
        await say('Make that this week.');
        expect(
          tester.getTopLeft(find.text('Launch')).dy,
          lessThan(tester.getTopLeft(find.text('General')).dy),
        );
        await say('Show me the second one.');
        expect(find.text('General'), findsOneWidget);
        expect(find.text('Busiest threads'), findsOneWidget);
        expect(find.text('Launch'), findsNothing);
        expect(relay.filters.map((filter) => filter.since), [
          DateTime(2026, 12, 9).millisecondsSinceEpoch ~/ 1000,
          DateTime(2026, 12, 7).millisecondsSinceEpoch ~/ 1000,
        ]);
        expect(
          spoken.last,
          'I opened the channel with 3 messages in this view.',
        );
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(find.text('Top Channels'), findsNothing);
        expect(find.byType(HomeLauncher), findsOneWidget);
        final bee = find.byWidgetPredicate(
          (w) => w is CustomPaint && w.painter is BuzzBee,
        );
        expect(tester.getCenter(bee), const Offset(195, 384));
        expect(find.byTooltip('Dock Honeypenny').hitTestable(), findsOneWidget);
      });
    },
  );

  Future<void> checkBestieNavigation(
    WidgetTester tester, {
    required bool linkAlreadyShown,
    bool textLinkOnly = false,
    bool openPrevious = false,
    bool liveContext = false,
  }) async {
    final speech = _HomeSpeech();
    final followUp = _HomeSpeech();
    final nameQuestion = _HomeSpeech();
    final navigation = _HomeSpeech();
    final returnAndExplore = List.generate(4, (_) => _HomeSpeech());
    var captures = 0;
    final spoken = captureSpokenReplies();
    final relay = _HomeBestieRelay();
    final keys = nostr.Keys.generate();
    final signer = SignedEventRelay(session: relay, nsec: keys.nsec);
    final viewer = signer.pubkey!;
    final actions = _HomeBestieActions(viewer);
    final destination = Channel(
      id: '22222222-2222-4222-8222-222222222222',
      name: 'launch',
      description: '',
      createdBy: viewer,
      createdAt: DateTime(2026),
      memberCount: 2,
      visibility: 'open',
      channelType: 'stream',
      isMember: true,
    );
    final rootId = 'a' * 64;
    final messageId = 'b' * 64;
    final link = buildMessageLink(
      channelId: destination.id,
      messageId: messageId,
      threadRootId: rootId,
    );
    final laterLink = buildMessageLink(
      channelId: destination.id,
      messageId: 'c' * 64,
      threadRootId: rootId,
    );
    if (liveContext) {
      tester.view.physicalSize = const Size(780, 1688);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
    }
    final question = liveContext
        ? 'Show the three busiest channels.'
        : 'Visualize what the team decided about the rollout.';
    const reply = 'The team moved the rollout to Thursday.';
    await tester.pumpWidget(
      await buildHome(
        startOnBriefing: true,
        disableAnimations: true,
        loadBrief: () async => null,
        bestie: relay.bestie,
        textScale: liveContext ? 1.4 : null,
        teamChannels: [
          destination,
          if (liveContext)
            for (final (index, name) in [(1, 'Garden'), (3, 'Studio')])
              Channel(
                id: '22222222-2222-4222-8222-22222222222$index',
                name: name,
                description: '',
                createdBy: viewer,
                createdAt: DateTime(2026),
                memberCount: 2,
                visibility: 'open',
                channelType: 'stream',
                isMember: true,
              ),
        ],
        extraOverrides: [
          deviceTranscriptionProvider.overrideWithValue(
            () => [
              speech,
              followUp,
              nameQuestion,
              navigation,
              ...returnAndExplore,
            ][captures++],
          ),
          homeVoiceRecorderFactoryProvider.overrideWithValue(_HomeRecorder.new),
          myPubkeyProvider.overrideWithValue(viewer),
          diagnosticScreenClassifierProvider.overrideWithValue(
            diagnosticScreenOf,
          ),
          relayConfigProvider.overrideWith(() => _VoiceRelayConfig(keys.nsec)),
          homeNavigationInterpreterProvider.overrideWithValue(
            ({
              required request,
              required screen,
              required hasRecentLink,
              required suggestedScreen,
              required cancelled,
            }) async =>
                liveContext ||
                    request == 'I want the place where I can look things up.'
                ? (action: HomeNavigationAction.screen, target: 'search')
                : null,
          ),

          profileProvider.overrideWith(() => _HomeProfile(viewer)),
          relaySessionProvider.overrideWith(() => relay),
          channelActionsProvider.overrideWithValue(actions),
          sendMessageProvider.overrideWithValue(
            SendMessage(
              signedEventRelay: signer,
              fetchMembers: (_) async => [
                ChannelMember(
                  pubkey: relay.bestie,
                  role: 'bot',
                  joinedAt: DateTime(2026),
                ),
              ],
              readUserCache: () => {},
              addLocalMessage: (_, _) {},
              completeLocalMessage: (_, _) {},
              removeLocalMessage: (_, _) {},
            ),
          ),
          homeConversationProvider.overrideWithValue(
            (_, _, {previousLookup, result}) async =>
                throw StateError('The generic agent was used.'),
          ),
        ],
      ),
    );
    await tester.pump();
    await tester.pump();
    await wakeAgent(tester, name: 'Bestie');
    await tester.tap(
      find.byWidgetPredicate(
        (widget) =>
            widget is Semantics &&
            widget.properties.label == 'Finish voice command',
      ),
    );
    speech.result.complete(question);
    await tester.pump();
    await tester.pump();

    expect(actions.requested, [relay.bestie]);
    final sent = relay.sent.single;
    expect(sent.channelId, _HomeBestieActions.channelId);
    expect(sent.content, question);
    final surface = sent.tags.singleWhere((tag) => tag.first == 'buzz-surface');
    expect(surface.take(4), [
      'buzz-surface',
      'mobile-voice',
      liveContext ? '390' : '800',
      'home',
    ]);
    expect(int.parse(surface[4]), lessThanOrEqualTo(sent.createdAt));
    expect(int.parse(surface[5]), greaterThan(sent.createdAt));
    if (liveContext) {
      final shared = getConversationKey(_HomeBestieRelay._secret, viewer);
      var callId = 0;
      Future<Map<String, dynamic>> tool(
        String destination, {
        String? target,
        bool open = false,
      }) async {
        final turn = relay.sent.lastWhere(
          (e) => e.kind == EventKind.streamMessage,
        );
        final call = 'voice-${++callId}';
        relay.phone(
          NostrEvent.fromJson(
            signNostrEvent(
              kind: EventKind.agentObserverFrame,
              secretKey: _HomeBestieRelay._secret,
              tags: [
                ['p', viewer],
                ['agent', relay.bestie],
                ['frame', 'telemetry'],
              ],
              content: nip44Encrypt(
                shared,
                jsonEncode({
                  'kind': open ? 'phone_open' : 'phone_read',
                  'turnId': turn.id,
                  'channelId': turn.channelId,
                  'payload': {
                    'destination': destination,
                    'target': target,
                    'expiresAt': turn.createdAt + 12,
                    'requestId': call,
                  },
                }),
              ),
            ).toMap(),
          ),
        );
        await tester.pump();
        await tester.pump();
        await tester.pump();
        final receipt =
            jsonDecode(nip44Decrypt(shared, relay.sent.last.content))
                as Map<String, dynamic>;
        expect(receipt['requestId'], call);
        return receipt;
      }

      Future<dynamic> contextSnapshot() async =>
          jsonDecode((await tool('context'))['snapshot'] as String);
      Future<void> answer(String words) async {
        relay.receive(
          words,
          parentId: relay.sent
              .lastWhere((e) => e.kind == EventKind.streamMessage)
              .id,
        );
        await tester.pump();
        await tester.pump();
        await tester.pump();
      }

      Future<void> ask(_HomeSpeech capture, String words) async {
        await tester.tap(
          find.byWidgetPredicate(
            (widget) =>
                widget is Semantics &&
                widget.properties.label == 'Finish voice command',
          ),
        );
        capture.result.complete(words);
        await tester.pump();
        await tester.pump();
        await tester.pump();
        expect(relay.sent.last.content, words);
      }

      expect(sent.getTagValue('buzz-phone'), '2');
      expect((await contextSnapshot())['screen'], 'home');
      final ranking = jsonDecode(
        (await tool('top_today'))['snapshot'] as String,
      );
      expect(ranking['rows'][1], {
        'channel': destination.id,
        'text': 'launch',
        'value': 20,
      });
      final blocks = [
        {'type': 'bar', 'text': 'Garden', 'value': 32},
        {
          'type': 'bar',
          'text': 'Launch',
          'channel': destination.id,
          'value': 20,
        },
        {'type': 'bar', 'text': 'Studio', 'value': 5},
      ];
      final sheet = {'title': 'Top channels', 'blocks': blocks};
      expect(
        (await tool('detail', open: true, target: jsonEncode(sheet)))['status'],
        'opened',
      );
      await answer('Garden is busiest.');
      expect(find.text('Launch · 20'), findsOneWidget);
      await ask(followUp, 'What’s going on in the second one?');
      final snap = await contextSnapshot();
      expect(snap['underlying'], 'home');
      expect(snap['screen'], 'canvas');
      expect(snap['sheet']['blocks'][1]['channel'], destination.id);
      final id = snap['sheet']['id'];
      expect(
        (await tool('channel', open: true, target: destination.id))['status'],
        'blocked',
      );
      await answer('They are planning the launch.');
      await ask(nameQuestion, 'Take me there.');
      expect(
        (await tool('channel', open: true, target: destination.id))['status'],
        'opened',
      );
      await answer('Opened Launch.');
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<ChannelDetailPage>(find.byType(ChannelDetailPage))
            .channel
            .id,
        destination.id,
      );
      await wakeAgent(tester, name: 'Bestie');
      await ask(navigation, 'Go back and make that this week.');
      final after = await contextSnapshot();
      expect(after['recentSheet']['id'], id);
      expect(after['lastOpen']['target'], destination.id);
      expect((await tool('back', open: true))['status'], 'opened');
      await tester.pumpAndSettle();
      final revised = {
        ...sheet,
        'id': id,
        'title': 'Weekly activity',
        'blocks': [
          ...blocks,
          {'type': 'text', 'text': 'Updated for this week.'},
        ],
      };
      expect(
        (await tool(
          'detail',
          open: true,
          target: jsonEncode({...revised, 'id': 'stale'}),
        ))['status'],
        'unavailable',
      );
      expect(
        (await tool(
          'detail',
          open: true,
          target: jsonEncode(revised),
        ))['status'],
        'opened',
      );
      expect((await contextSnapshot())['sheet']['id'], id);
      await answer('Garden still leads.');
      expect(find.text('Weekly activity'), findsOneWidget);
      expect(find.text('Updated for this week.'), findsOneWidget);
      expect(find.byType(ChannelDetailPage), findsNothing);
      expect(spoken.last, 'Garden still leads.');
      await tester.tap(find.text('Launch · 20'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<ChannelDetailPage>(find.byType(ChannelDetailPage))
            .channel
            .id,
        destination.id,
      );
      expect(
        relay.sent.where((e) => e.kind == EventKind.streamMessage),
        hasLength(4),
      );
      return;
    }
    relay.receive('An older Bestie message.', createdAt: sent.createdAt - 1);
    relay.receive('A reply to another request.', parentId: 'a' * 64);
    relay.receive(
      'A different author cannot answer this turn.',
      parentId: sent.id,
      agent: false,
    );
    await tester.pump();
    await tester.pump();
    expect(spoken, isEmpty);
    expect(find.textContaining('An older Bestie message.'), findsNothing);
    relay.receive('Honeypenny posted a standalone DM.');
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('New Bestie DM'), findsOneWidget);
    expect(
      find.textContaining('Honeypenny posted a standalone DM.'),
      findsOneWidget,
    );
    expect(spoken, isEmpty);
    relay.receive(
      'A typed message from desktop.',
      authorSecret: nostr.Nip19.decode(payload: keys.nsec).data,
    );
    relay.receive('A DM after the typed message.', addressedTo: viewer);
    await tester.pump();
    await tester.pump();
    expect(spoken, isEmpty);
    relay.receive(
      '$reply The release notes still need captions and reviewers.\n\n'
      '```buzz-chart\n'
      '{"title":"Rollout status","rows":[{"label":"Ready","value":3}]}\n'
      '```\n\n![Status poster](https://buzz.example/preview.png)',
      parentId: sent.id,
    );
    await tester.pump();
    await tester.pump();
    expect(find.byType(HomeLauncher), findsOneWidget);
    expect(find.textContaining(reply, findRichText: true), findsOneWidget);
    expect(find.text('Rollout status'), findsOneWidget);
    expect(find.text('Ready · 3'), findsOneWidget);
    expect(find.byType(MediaImage), findsOneWidget);
    expect(spoken, [reply]);
    expect(find.textContaining('New Bestie DM'), findsNothing);
    expect(relay.unsubscribed, isTrue);
    await tester.tap(
      find.byWidgetPredicate(
        (widget) =>
            widget is Semantics &&
            widget.properties.label == 'Finish voice command',
      ),
    );
    followUp.result.complete('What else did the team decide?');
    await tester.pump();
    await tester.pump();
    expect(relay.sent, hasLength(2));
    const hostedReply = 'The team also postponed the demo.';
    relay.receive(
      linkAlreadyShown
          ? '$hostedReply Here is [the launch conversation]($link) and [another message in it]($laterLink).'
          : hostedReply,
      addressedTo: viewer,
    );
    await tester.pump();
    await tester.pump();
    expect(spoken, [reply, hostedReply]);

    await tester.tap(
      find.byWidgetPredicate(
        (widget) =>
            widget is Semantics &&
            widget.properties.label == 'Finish voice command',
      ),
    );
    if (openPrevious) {
      nameQuestion.result.complete('Take me to that conversation.');
      await tester.pump();
      await tester.pump();
      expect(
        tester
            .widget<ChannelDetailPage>(find.byType(ChannelDetailPage))
            .initialMessageId,
        messageId,
      );
      expect(relay.sent, hasLength(2));
      return;
    }
    nameQuestion.result.complete('What is my Buzz profile name?');
    await tester.pump();
    await tester.pump();
    final profileTurn = relay.sent.last;
    expect(profileTurn.content, 'What is my Buzz profile name?');
    final shared = getConversationKey(_HomeBestieRelay._secret, viewer);
    relay.phone(
      NostrEvent.fromJson(
        signNostrEvent(
          kind: EventKind.agentObserverFrame,
          secretKey: _HomeBestieRelay._secret,
          tags: [
            ['p', viewer],
            ['agent', relay.bestie],
            ['frame', 'telemetry'],
          ],
          content: nip44Encrypt(
            shared,
            jsonEncode({
              'kind': 'phone_read',
              'channelId': profileTurn.channelId,
              'turnId': profileTurn.id,
              'payload': {
                'requestId': 'profile-call',
                'destination': 'profile',
                'expiresAt': profileTurn.createdAt + 12,
              },
            }),
          ),
        ).toMap(),
      ),
    );
    await tester.pump();
    final snapshot = jsonDecode(nip44Decrypt(shared, relay.sent.last.content));
    expect(snapshot['snapshot'], 'Sample Buzz Profile');
    expect(snapshot['status'], 'read');
    expect(find.byType(UserProfileSheet), findsNothing);
    relay.receive(
      'Your Buzz name is Sample Buzz Profile.',
      parentId: profileTurn.id,
    );
    await tester.pump();
    await tester.pump();
    expect(spoken.last, contains('Sample Buzz Profile'));

    await tester.tap(
      find.byWidgetPredicate(
        (widget) =>
            widget is Semantics &&
            widget.properties.label == 'Finish voice command',
      ),
    );
    const spokenRequest =
        'Okay, can you take me to that conversation so I can see it?';
    navigation.result.complete(spokenRequest);
    await tester.pump();
    await tester.pump();
    expect(relay.sent, hasLength(5));
    final turn = relay.sent.last;
    expect(turn.content, spokenRequest);
    expect(find.byType(ChannelDetailPage), findsNothing);
    if (textLinkOnly) {
      relay.receive('Here is [the conversation]($link).', parentId: turn.id);
      await tester.pump();
      await tester.pump();
      final detail = tester.widget<ChannelDetailPage>(
        find.byType(ChannelDetailPage),
      );
      expect(detail.channel.id, destination.id);
      expect(detail.initialThreadRootId, rootId);
      expect(detail.initialMessageId, messageId);
      expect(spoken.last, contains('Opened'));
      final sentBeforeNavigating = relay.sent.length;
      Future<void> say(int turn, String words) async {
        await tester.pumpAndSettle();
        await wakeAgent(tester, name: 'Bestie');
        await tester.tap(find.bySemanticsLabel('Finish voice command'));
        returnAndExplore[turn].result.complete(words);
        await tester.pumpAndSettle();
      }

      await say(0, 'Great, can you take me back to the front?');
      expect(find.byType(ChannelDetailPage), findsNothing);
      expect(find.text('Buzzzup!').hitTestable(), findsOneWidget);
      await say(1, 'I want the place where I can look things up.');
      expect(find.byType(SearchPage).hitTestable(), findsOneWidget);
      await say(2, 'Can you please take me back to home?');
      expect(find.byType(SearchPage), findsNothing);
      expect(find.text('Buzzzup!').hitTestable(), findsOneWidget);
      await say(3, 'Switch to my messages.');
      expect(find.text('Buzzzup!').hitTestable(), findsNothing);
      expect(find.text(destination.name).hitTestable(), findsOneWidget);
      expect(relay.sent, hasLength(sentBeforeNavigating));
      return;
    }
    NostrEvent command(String origin, String actionTarget) =>
        NostrEvent.fromJson(
          signNostrEvent(
            kind: EventKind.agentObserverFrame,
            secretKey: _HomeBestieRelay._secret,
            tags: [
              ['p', viewer],
              ['agent', relay.bestie],
              ['frame', 'telemetry'],
            ],
            content: nip44Encrypt(
              shared,
              jsonEncode({
                'kind': 'phone_open',
                'channelId': turn.channelId,
                'turnId': origin,
                'payload': {
                  'requestId': 'test-call',
                  'destination': 'message',
                  'target': actionTarget,
                  'expiresAt': turn.createdAt + 12,
                },
              }),
            ),
          ).toMap(),
        );
    relay.phone(command(sent.id, link));
    await tester.pump();
    await tester.pump();
    expect(relay.sent, hasLength(5));
    expect(find.byType(ChannelDetailPage), findsNothing);
    final request = command(
      turn.id,
      linkAlreadyShown ? link : 'buzz://invalid',
    );
    relay.phone(request);
    await tester.pump();
    await tester.pump();
    final receipt = relay.sent.last;
    expect(receipt.kind, EventKind.agentObserverFrame);
    expect(receipt.getTagValue('e'), request.id);
    expect(receipt.pubkey, viewer);
    final result = jsonDecode(nip44Decrypt(shared, receipt.content));
    expect(result, {
      'type': 'phone_result',
      'turnId': turn.id,
      'requestId': 'test-call',
      'status': linkAlreadyShown ? 'conversation_opened' : 'unavailable',
    });
    relay.phone(request);
    await tester.pump();
    expect(jsonDecode(nip44Decrypt(shared, relay.sent.last.content)), result);
    expect(
      find.byType(ChannelDetailPage, skipOffstage: false),
      findsNWidgets(linkAlreadyShown ? 1 : 0),
    );
    final finalAnswer = linkAlreadyShown
        ? 'I opened the launch conversation.'
        : 'That conversation is unavailable.';
    relay.receive(finalAnswer, parentId: turn.id);
    await tester.pump();
    await tester.pump();
    expect(spoken.last, finalAnswer);
    if (!linkAlreadyShown) {
      expect(find.byType(ChannelDetailPage), findsNothing);
      return;
    }
    final detail = tester.widget<ChannelDetailPage>(
      find.byType(ChannelDetailPage),
    );
    expect(detail.channel.id, destination.id);
    expect(detail.initialThreadRootId, rootId);
    expect(detail.initialMessageId, messageId);
    expect(relay.sent, hasLength(7));
    relay.phone(command(turn.id, link));
    await tester.pump();
    expect(relay.sent, hasLength(7));
  }

  testWidgets(
    'same Bestie handles interactive detail, follow-up, navigation and revision',
    (tester) => checkBestieNavigation(
      tester,
      linkAlreadyShown: false,
      liveContext: true,
    ),
  );
  testWidgets(
    'Bestie opens a linked conversation only through a signed live tool call and receives the result',
    (tester) => checkBestieNavigation(tester, linkAlreadyShown: true),
  );
  testWidgets(
    'a navigation request opens the conversation in a plain Bestie reply',
    (tester) => checkBestieNavigation(
      tester,
      linkAlreadyShown: false,
      textLinkOnly: true,
    ),
  );
  testWidgets(
    'take me there opens the thread from the preceding briefing immediately',
    (tester) => checkBestieNavigation(
      tester,
      linkAlreadyShown: true,
      openPrevious: true,
    ),
  );
  testWidgets(
    'Bestie receives a refused phone action and can answer in the same turn',
    (tester) => checkBestieNavigation(tester, linkAlreadyShown: false),
  );
}
