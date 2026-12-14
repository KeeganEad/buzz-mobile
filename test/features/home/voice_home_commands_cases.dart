part of 'voice_home_test.dart';

void _commandsCases() {
  testWidgets('confirms a misheard Agents request before opening it', (
    tester,
  ) async {
    final first = _HomeSpeech();
    final followUp = _HomeSpeech();
    final speech = [first, followUp].iterator;
    final spoken = captureSpokenReplies();
    await tester.pumpWidget(
      await buildHome(
        extraOverrides: [
          deviceTranscriptionProvider.overrideWithValue(() {
            speech.moveNext();
            return speech.current;
          }),
          homeVoiceRecorderFactoryProvider.overrideWithValue(_HomeRecorder.new),
          homeConversationProvider.overrideWithValue(null),
        ],
      ),
    );
    await tester.pumpAndSettle();
    await openLauncher(tester);
    await wakeAgent(tester);

    await tester.tap(find.bySemanticsLabel('Finish voice command'));
    first.result.complete('Can you go to the 18 section, please?');
    await tester.pumpAndSettle();
    expect(spoken, ['Did you mean Agents?']);
    expect(find.byType(AgentsPage), findsNothing);
    expect(find.text('Listening…'), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('Finish voice command'));
    followUp.result.complete('Yes.');
    await tester.pumpAndSettle();
    expect(find.byType(AgentsPage), findsOneWidget);
  });

  testWidgets('opens Agents for a spoken request for the agent section', (
    tester,
  ) async {
    final speech = _HomeSpeech();
    await tester.pumpWidget(
      await buildHome(speech: speech, recorder: _HomeRecorder()),
    );
    await tester.pumpAndSettle();
    await openLauncher(tester);
    await wakeAgent(tester);

    await tester.tap(find.bySemanticsLabel('Finish voice command'));
    speech.result.complete('Can you go to the agent section, please?');
    await tester.pumpAndSettle();
    expect(find.byType(AgentsPage), findsOneWidget);
  });

  testWidgets(
    'the bee explains a section, opens it on request and knows where it landed',
    (tester) async {
      final spoken = captureSpokenReplies();
      final turns = List.generate(4, (_) => _HomeSpeech()).iterator;
      final interpreted = <(String, String)>[];
      await tester.pumpWidget(
        await buildHome(
          startOnBriefing: true,
          bestie: 'a' * 64,
          loadBrief: () async => null,
          extraOverrides: [
            deviceTranscriptionProvider.overrideWithValue(() {
              turns.moveNext();
              return turns.current;
            }),
            homeVoiceRecorderFactoryProvider.overrideWithValue(
              _HomeRecorder.new,
            ),
            diagnosticScreenClassifierProvider.overrideWithValue(
              diagnosticScreenOf,
            ),
            homeNavigationInterpreterProvider.overrideWithValue(({
              required request,
              required screen,
              required hasRecentLink,
              required suggestedScreen,
              required cancelled,
            }) async {
              interpreted.add((request, screen));
              return (action: HomeNavigationAction.guide, target: 'activity');
            }),
          ],
        ),
      );
      await tester.pumpAndSettle();
      Future<void> say(String words) async {
        await tester.tap(find.bySemanticsLabel('Finish voice command'));
        turns.current.result.complete(words);
        await tester.pumpAndSettle();
      }

      await wakeAgent(tester, name: 'Bestie');
      await say('Where do I find my mentions?');
      expect(spoken.single, contains('Activity'));
      expect(find.byType(ActivityPage), findsNothing);
      await say('Take me there.');
      expect(find.byType(ActivityPage).hitTestable(), findsOneWidget);
      await wakeAgent(tester, name: 'Bestie');
      await say('Where am I?');
      expect(spoken.last.toLowerCase(), contains('activity'));
      await say('Go back.');
      expect(find.text('Buzzzup!').hitTestable(), findsOneWidget);
      expect(interpreted, [('Where do I find my mentions?', 'home')]);
    },
  );

  testWidgets('a navigation tool opens and returns through the actual screen', (
    tester,
  ) async {
    final speech = [_HomeSpeech(), _HomeSpeech()].iterator;
    final seen = <(String, String, bool)>[];
    await tester.pumpWidget(
      await buildHome(
        startOnBriefing: true,
        loadBrief: () async => null,
        extraOverrides: [
          deviceTranscriptionProvider.overrideWithValue(() {
            speech.moveNext();
            return speech.current;
          }),
          homeVoiceRecorderFactoryProvider.overrideWithValue(_HomeRecorder.new),
          diagnosticScreenClassifierProvider.overrideWithValue(
            diagnosticScreenOf,
          ),
          homeNavigationInterpreterProvider.overrideWithValue(({
            required request,
            required screen,
            required hasRecentLink,
            required suggestedScreen,
            required cancelled,
          }) async {
            seen.add((request, screen, hasRecentLink));
            return switch (request) {
              'I want the screen where I can look things up.' => (
                action: HomeNavigationAction.screen,
                target: 'search',
              ),
              'Return me to the last view.' => (
                action: HomeNavigationAction.back,
                target: null,
              ),
              _ => null,
            };
          }),
        ],
      ),
    );
    await tester.pumpAndSettle();
    await wakeAgent(tester);
    await tester.tap(find.bySemanticsLabel('Finish voice command'));
    speech.current.result.complete(
      'I want the screen where I can look things up.',
    );
    await tester.pumpAndSettle();
    expect(find.byType(SearchPage), findsOneWidget);

    await wakeAgent(tester);
    await tester.tap(find.bySemanticsLabel('Finish voice command'));
    speech.current.result.complete('Return me to the last view.');
    await tester.pumpAndSettle();
    expect(find.byType(SearchPage), findsNothing);
    expect(find.text('Buzzzup!').hitTestable(), findsOneWidget);
    expect(seen, [
      ('I want the screen where I can look things up.', 'home', false),
      ('Return me to the last view.', 'search', false),
    ]);
  });

  testWidgets(
    'Bestie voice discovers channels, excludes inaccessible matches and resolves a spoken choice',
    (tester) async {
      final spoken = captureSpokenReplies();
      final turns = List.generate(4, (_) => _HomeSpeech()).iterator;
      final directory = Completer<List<Channel>>();
      var reads = 0;
      Channel entry(
        int index,
        String name, {
        String visibility = 'open',
        bool archived = false,
        String type = 'stream',
      }) => Channel(
        id: '22222222-2222-4222-8222-22222222222$index',
        name: name,
        description: '',
        createdBy: 'owner',
        createdAt: DateTime(2026),
        memberCount: 2,
        visibility: visibility,
        channelType: type,
        isMember: false,
        archivedAt: archived ? DateTime(2026) : null,
      );
      final first = entry(1, 'river-design');
      final second = entry(2, 'river_design');
      final settings = entry(3, 'settings');
      await tester.pumpWidget(
        await buildHome(
          startOnBriefing: true,
          bestie: 'a' * 64,
          loadBrief: () async => null,
          teamChannels: const [],
          directory: () {
            reads++;
            return directory.future;
          },
          extraOverrides: [
            deviceTranscriptionProvider.overrideWithValue(() {
              turns.moveNext();
              return turns.current;
            }),
            homeVoiceRecorderFactoryProvider.overrideWithValue(
              _HomeRecorder.new,
            ),
            diagnosticScreenClassifierProvider.overrideWithValue(
              diagnosticScreenOf,
            ),
            homeNavigationInterpreterProvider.overrideWithValue(
              ({
                required request,
                required screen,
                required hasRecentLink,
                required suggestedScreen,
                required cancelled,
              }) async =>
                  (action: HomeNavigationAction.screen, target: 'settings'),
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      Future<void> say(String words) async {
        await tester.tap(find.bySemanticsLabel('Finish voice command'));
        turns.current.result.complete(words);
        await tester.pumpAndSettle();
      }

      await wakeAgent(tester, name: 'Bestie');
      try {
        await say('Open the channel called Settings.');
        expect(reads, 1);
        expect(find.byType(ChannelDetailPage), findsNothing);
      } finally {
        directory.complete([
          first,
          second,
          settings,
          entry(4, 'settings', visibility: 'private'),
          entry(5, 'settings', archived: true),
          entry(6, 'settings', type: 'dm'),
        ]);
      }
      await tester.pumpAndSettle();
      final detail = find.byType(ChannelDetailPage);
      expect(tester.widget<ChannelDetailPage>(detail).channel.id, settings.id);
      await wakeAgent(tester, name: 'Bestie');
      await say('Go home.');
      await wakeAgent(tester, name: 'Bestie');
      await say('Open the river design channel.');
      expect(detail, findsNothing);
      expect(spoken.last, contains('Which channel'));
      await say('The second one.');
      expect(tester.widget<ChannelDetailPage>(detail).channel.id, second.id);
      expect(reads, 1);
    },
  );

  testWidgets('voice opens named and recently active channels directly', (
    tester,
  ) async {
    final now = DateTime(2026, 12, 10, 17, 40);
    final captures = [_HomeSpeech(), _HomeSpeech()].iterator;
    Channel channel(String id, String name) => Channel(
      id: id,
      name: name,
      description: '',
      createdBy: 'owner',
      createdAt: now,
      memberCount: 2,
      visibility: 'open',
      channelType: 'stream',
      isMember: true,
    );
    final named = channel('general', 'mesh-monetization');
    final relay = _HomeActivityRelay(now);
    await withClock(Clock.fixed(now), () async {
      await tester.pumpWidget(
        await buildHome(
          startOnBriefing: true,
          loadBrief: () async => null,
          teamChannels: [
            named,
            channel('launch', 'Launch'),
            channel('research', 'Research'),
          ],
          extraOverrides: [
            deviceTranscriptionProvider.overrideWithValue(() {
              captures.moveNext();
              return captures.current;
            }),
            homeVoiceRecorderFactoryProvider.overrideWithValue(
              _HomeRecorder.new,
            ),
            relaySessionProvider.overrideWith(() => relay),
          ],
        ),
      );
      await tester.pumpAndSettle();
      for (final (request, id) in [
        ('Can you take me to the mesh monetization channel?', named.id),
        ('Take me to a channel where a conversation is happening.', 'launch'),
      ]) {
        await wakeAgent(tester);
        await tester.tap(find.bySemanticsLabel('Finish voice command'));
        captures.current.result.complete(request);
        await tester.pumpAndSettle();

        final page = find.byType(ChannelDetailPage);
        expect(page, findsOneWidget, reason: request);
        expect(tester.widget<ChannelDetailPage>(page).channel.id, id);
        expect(find.byType(SearchPage), findsNothing);
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(page, findsNothing);
        expect(find.text('Buzzzup!').hitTestable(), findsOneWidget);
        expect(find.text(named.name).hitTestable(), findsNothing);
      }
    });
  });

  testWidgets('a spoken agent name opens its profile with Home underneath', (
    tester,
  ) async {
    final speech = _HomeSpeech();
    final bruce = '1' * 64;
    await tester.pumpWidget(
      await buildHome(
        speech: speech,
        recorder: _HomeRecorder(),
        extraOverrides: [
          ownedAgentDirectoryProvider.overrideWith(
            (ref) async => [
              OwnedAgentDirectoryEntry(
                pubkey: bruce,
                displayName: 'Bruce Wayne',
              ),
              OwnedAgentDirectoryEntry(pubkey: '2' * 64, displayName: 'Cool'),
            ],
          ),
          homeConversationProvider.overrideWithValue(
            (_, _, {previousLookup, result}) async =>
                (action: HomeConversationAction.agents, text: '', query: null),
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    await openLauncher(tester);
    await wakeAgent(tester);
    await tester.tap(find.bySemanticsLabel('Finish voice command'));
    speech.result.complete('Open agent Bruce.');
    await tester.pumpAndSettle();

    final profile = find.byType(UserProfileSheet);
    expect(profile, findsOneWidget);
    expect(tester.widget<UserProfileSheet>(profile).pubkey, bruce);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(AgentsPage), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(HomeLauncher), findsOneWidget);
    expect(find.text('Buzzzup!'), findsOneWidget);
  });

  testWidgets(
    'phone tool reports when the named profile opens and when the name is ambiguous',
    (tester) async {
      final bruce = '1' * 64;
      await tester.pumpWidget(
        await buildHome(
          startOnBriefing: true,
          loadBrief: () async => null,
          extraOverrides: [
            diagnosticScreenClassifierProvider.overrideWithValue(
              diagnosticScreenOf,
            ),
            ownedAgentDirectoryProvider.overrideWith(
              (_) async => [
                OwnedAgentDirectoryEntry(
                  pubkey: bruce,
                  displayName: 'Bruce Wayne',
                ),
                OwnedAgentDirectoryEntry(
                  pubkey: '2' * 64,
                  displayName: 'Bruce Banner',
                ),
              ],
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final nav = tester
          .widget<HomeLauncher>(find.byType(HomeLauncher))
          .voiceNavigation!;
      Future<String> open(String name) async {
        final reply = nav.onPhoneOpen!('agent', name, () => true);
        await tester.pumpAndSettle();
        return reply;
      }

      expect(await open('Bruce'), 'ambiguous');
      expect(find.byType(UserProfileSheet), findsNothing);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(await open('Bruce Wayne'), 'opened');
      expect(
        tester.widget<UserProfileSheet>(find.byType(UserProfileSheet)).pubkey,
        bruce,
      );
      final launcher = tester.element(find.byType(HomeLauncher)) as WidgetRef;
      expect(nav.screen(launcher), 'profile');
      final home = nav.onPhoneOpen!('home', null, () => true);
      await tester.pumpAndSettle();
      expect(await home, 'opened');
      expect(find.byType(UserProfileSheet), findsNothing);
      expect(find.byType(AgentsPage), findsNothing);
      expect(find.text('Buzzzup!').hitTestable(), findsOneWidget);
    },
  );

  testWidgets('a quiet clip still reaches on-device recognition', (
    tester,
  ) async {
    final speech = _HomeSpeech();
    final recorder = _HomeRecorder();
    await tester.pumpWidget(
      await buildHome(speech: speech, recorder: recorder),
    );
    await tester.pumpAndSettle();
    await openLauncher(tester);
    // Measure from mic activation. The garden coasts while we listen.
    await tester.drag(dock, const Offset(0, -155));
    await tester.pump();
    expect(find.text('Listening…'), findsOneWidget);
    recorder.amplitude.add(.008);
    await tester.pump(const Duration(milliseconds: 7999));
    expect(find.text('Listening…'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pumpAndSettle();
    expect(find.text('Thinking…'), findsOneWidget);

    speech.result.complete('Open activity');
    await tester.pumpAndSettle();
    expect(find.byType(ActivityPage), findsOneWidget);
  });

  testWidgets(
    'inbox questions answer with unread Activity and local previews',
    (tester) async {
      final sentToNova = <String>[];
      final sentToConversation = <String>[];
      const voice = MethodChannel('buzz/home_speech');
      binding.defaultBinaryMessenger.setMockMethodCallHandler(
        voice,
        (_) async => true,
      );
      addTearDown(
        () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
          voice,
          null,
        ),
      );
      const preview = 'The rollout checklist is ready for review.';
      for (final phrase in [
        'Any new messages?',
        'Anything in my inbox?',
        'Show me my messages.',
        'Show me my inbox.',
        'Messages?',
        'Did someone send me something important?',
      ]) {
        final speech = _HomeSpeech();
        await tester.pumpWidget(
          await buildHome(
            speech: speech,
            recorder: _HomeRecorder(),
            extraOverrides: [
              activityProvider.overrideWith(_HomeActivity.new),
              readStateProvider.overrideWith(_HomeReadState.new),
              homeConversationProvider.overrideWithValue((
                messages,
                _, {
                previousLookup,
                result,
              }) async {
                sentToConversation.add(messages.last.content);
                return (
                  action: HomeConversationAction.messages,
                  text: '',
                  query: null,
                );
              }),
              homeNovaSpeechProvider.overrideWithValue((text, _) async* {
                sentToNova.add(text);
                yield List.filled(3200, 0);
              }),
            ],
          ),
        );
        await tester.pumpAndSettle();
        await openLauncher(tester);
        await wakeAgent(tester);
        await tester.tap(find.bySemanticsLabel('Finish voice command'));
        speech.result.complete(phrase);
        await tester.pumpAndSettle();

        expect(find.byType(HomeLauncher), findsOneWidget);
        expect(
          find.textContaining('1 unread item in Activity'),
          findsOneWidget,
        );
        expect(find.textContaining(preview), findsOneWidget);
        expect(find.textContaining('The old checklist is done.'), findsNothing);
        expect(
          sentToNova.last,
          'You have 1 unread item in Activity. 1 mention.',
        );
        await tester.pumpWidget(const SizedBox.shrink());
      }
      expect(sentToConversation, ['Did someone send me something important?']);
    },
  );

  testWidgets('latest Activity shows recent items even when all are read', (
    tester,
  ) async {
    final speech = _HomeSpeech();
    final playback = <String>[];
    const voice = MethodChannel('buzz/home_speech');
    binding.defaultBinaryMessenger.setMockMethodCallHandler(voice, (
      call,
    ) async {
      playback.add(call.method);
      return true;
    });
    addTearDown(
      () =>
          binding.defaultBinaryMessenger.setMockMethodCallHandler(voice, null),
    );
    final sentToNova = <String>[];
    final conversation = <String>[];
    const phrase = 'Can you tell me the latest messages in Activity?';
    await tester.pumpWidget(
      await buildHome(
        speech: speech,
        recorder: _HomeRecorder(),
        extraOverrides: [
          activityProvider.overrideWith(_HomeActivity.new),
          readStateProvider.overrideWith(() => _HomeReadState(200)),
          homeConversationProvider.overrideWithValue((
            messages,
            _, {
            previousLookup,
            result,
          }) async {
            conversation.add(messages.last.content);
            return (
              action: HomeConversationAction.inboxBrief,
              text: '',
              query: null,
            );
          }),
          homeNovaSpeechProvider.overrideWithValue((text, _) async* {
            sentToNova.add(text);
            yield List.filled(3200, 0);
          }),
        ],
      ),
    );
    await tester.pumpAndSettle();
    await openLauncher(tester);
    await wakeAgent(tester);
    await tester.tap(find.bySemanticsLabel('Finish voice command'));
    speech.result.complete(phrase);
    await tester.pumpAndSettle();

    expect(find.byType(HomeLauncher), findsOneWidget);
    final display = tester
        .widget<Text>(
          find.textContaining('The rollout checklist is ready for review.'),
        )
        .data!;
    expect(display, contains('The old checklist is done.'));
    expect(
      display.indexOf('The rollout checklist'),
      lessThan(display.indexOf('The old checklist')),
    );
    expect(conversation, isEmpty);
    expect(sentToNova, ['The latest Activity includes 2 mentions.']);
    expect(playback, ['beginNova', 'appendNova', 'finishNova']);
  });

  testWidgets('shows the answer when Nova fails without switching voices', (
    tester,
  ) async {
    final speech = _HomeSpeech();
    final spoken = captureSpokenReplies();
    const answer = 'The capital of Denmark is Copenhagen.';
    await tester.pumpWidget(
      await buildHome(
        speech: speech,
        recorder: _HomeRecorder(),
        extraOverrides: [
          homeConversationProvider.overrideWithValue(
            (_, _, {previousLookup, result}) async => (
              action: HomeConversationAction.reply,
              text: answer,
              query: null,
            ),
          ),
          homeNovaSpeechProvider.overrideWithValue((_, _) async* {
            throw HomeConversationFailure.connection;
          }),
        ],
      ),
    );
    await tester.pumpAndSettle();
    await openLauncher(tester);
    await wakeAgent(tester);
    await tester.tap(find.bySemanticsLabel('Finish voice command'));
    speech.result.complete('What is the capital of Denmark?');
    await tester.pumpAndSettle();

    expect(find.textContaining(answer), findsOneWidget);
    expect(
      find.textContaining('Nova couldn’t play this reply.'),
      findsOneWidget,
    );
    expect(spoken, isEmpty);
  });

  testWidgets('docking the bee cancels a pending conversation action', (
    tester,
  ) async {
    final speech = _HomeSpeech();
    final response = Completer<HomeConversationReply>();
    var cancelled = false;
    await tester.pumpWidget(
      await buildHome(
        speech: speech,
        recorder: _HomeRecorder(),
        extraOverrides: [
          homeConversationProvider.overrideWithValue((
            _,
            abort, {
            previousLookup,
            result,
          }) {
            unawaited(abort.then((_) => cancelled = true));
            return response.future;
          }),
        ],
      ),
    );
    await tester.pumpAndSettle();
    await openLauncher(tester);
    await wakeAgent(tester);
    await tester.tap(find.bySemanticsLabel('Finish voice command'));
    speech.result.complete('Take me to where my mentions are.');
    await tester.pumpAndSettle();
    expect(find.text('Thinking…'), findsOneWidget);

    await tester.tap(find.byTooltip('Dock Honeypenny'));
    await tester.pumpAndSettle();
    expect(cancelled, isTrue);
    response.complete((
      action: HomeConversationAction.activity,
      text: '',
      query: null,
    ));
    await tester.pumpAndSettle();

    expect(find.text('Buzzzup!'), findsOneWidget);
    expect(find.byType(ActivityPage), findsNothing);
  });

  testWidgets('the spoken catch-up refreshes and reads the summary', (
    tester,
  ) async {
    final speech = _HomeSpeech();
    final recorder = _HomeRecorder();
    final refreshed = Completer<NetworkBrief>();
    final spoken = captureSpokenReplies();
    var initial = true;
    final first = (
      date: DateTime(2026, 12, 3),
      messages: 12,
      authors: 6,
      mentions: 1,
      channels: {'first': 7, 'second': 5},
      capped: false,
    );
    await tester.pumpWidget(
      await buildHome(
        speech: speech,
        recorder: recorder,
        extraOverrides: [
          homeConversationProvider.overrideWithValue((
            _,
            _, {
            previousLookup,
            result,
          }) async {
            throw StateError('The conversation service is offline.');
          }),
        ],
        loadBrief: () async {
          if (!initial) return refreshed.future;
          initial = false;
          return first;
        },
      ),
    );
    await tester.pumpAndSettle();
    await openLauncher(tester);
    expect(
      find.textContaining('12 messages across 2 conversations'),
      findsOneWidget,
    );
    expect(find.textContaining('You were mentioned once.'), findsOneWidget);
    expect(find.textContaining('since midnight'), findsOneWidget);
    expect(find.byType(TextField), findsNothing);

    await wakeAgent(tester);
    await _pauseAfterSpeech(tester, recorder);
    speech.result.complete(
      "Hey, can you have a look at what's going on in the network, please?",
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('Checking the network…'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('Checking the network…'), findsOneWidget);
    expect(spoken, isEmpty);

    refreshed.complete((
      date: first.date,
      messages: 20,
      authors: 8,
      mentions: 0,
      channels: {'first': 12, 'second': 8},
      capped: false,
    ));
    await tester.pumpAndSettle();
    final updated = find.textContaining('20 messages across 2 conversations');
    final visibleReply = find.descendant(
      of: find.byKey(const ValueKey('home-agent-face')),
      matching: updated,
    );
    expect(visibleReply.hitTestable(), findsOneWidget);
    expect(find.text('Buzzzup!').hitTestable(), findsNothing);
    await tester.tap(find.byTooltip('Dock Honeypenny'));
    await tester.pumpAndSettle();
    expect(visibleReply, findsNothing);
    expect(updated.hitTestable(), findsOneWidget);
    expect(find.byType(HomeLauncher), findsOneWidget);
    expect(find.byType(ActivityPage), findsNothing);
    expect(spoken.length, 1);
    expect(spoken.last, contains('20 messages across 2 conversations'));
  });

  testWidgets('the bee reads a fresh briefing while the relay is slow', (
    tester,
  ) async {
    await withClock(Clock.fixed(DateTime(2026, 12, 9, 15)), () async {
      final speech = _HomeSpeech();
      final recorder = _HomeRecorder();
      final refresh = Completer<NetworkBrief>();
      final spoken = captureSpokenReplies();
      final snapshot = (
        date: clock.now(),
        messages: 12,
        authors: 6,
        mentions: 0,
        channels: {'first': 7, 'second': 5},
        capped: false,
      );
      var loaded = false;
      try {
        await tester.pumpWidget(
          await buildHome(
            speech: speech,
            recorder: recorder,
            loadBrief: () async {
              if (loaded) return refresh.future;
              loaded = true;
              return snapshot;
            },
          ),
        );
        await tester.pumpAndSettle();
        await openLauncher(tester);
        await wakeAgent(tester);
        await _pauseAfterSpeech(tester, recorder);
        speech.result.complete('What did I miss today?');
        await tester.pumpAndSettle();

        expect(spoken.single, contains('12 messages across 2 conversations'));
        expect(find.text('Checking the network…'), findsNothing);
      } finally {
        refresh.complete(snapshot);
      }
    });
  });
}
