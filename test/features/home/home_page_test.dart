import 'package:buzz/shared/widgets/mobile_tab_footer_backdrop.dart';
import 'package:buzz/shared/widgets/navigation_backdrop.dart';
import 'package:buzz/shared/widgets/ios_glass_navigation_button.dart';
import 'package:buzz/shared/widgets/adaptive_conversation_pane.dart';

import 'dart:async';
import 'dart:convert';
import 'package:buzz/shared/crypto/nip44.dart';
import 'dart:ui' as ui;

import 'package:buzz/diagnostic_screens.dart';

import 'package:buzz/features/channels/default_agent_launcher.dart';
import 'package:buzz/features/agents/agents_page.dart';
import 'package:buzz/features/profile/user_profile_sheet.dart';
import 'package:buzz/shared/agents/owned_agent_directory.dart';
import 'package:buzz/features/channels/me/me_section.dart';
import 'package:buzz/features/activity/activity_page.dart';
import 'package:buzz/features/activity/activity_provider.dart';
import 'package:buzz/features/activity/feed_item.dart';
import 'package:buzz/features/activity/inbox_unread_provider.dart';
import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channel_detail_page.dart';
import 'package:buzz/features/profile/profile_edit_page.dart';
import 'package:buzz/features/channels/channels_page.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/features/channels/channel_management_provider.dart';
import 'package:buzz/features/channels/send_message_provider.dart';
import 'package:buzz/features/profile/profile_provider.dart';
import 'package:buzz/shared/crypto/event_signing.dart';
import 'package:buzz/shared/deeplink/deep_link.dart';
import 'package:buzz/shared/diagnostics/diagnostic_navigation_observer.dart';
import 'package:buzz/shared/me/default_agent.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/widgets/ios_composition_layer.dart';
import 'package:buzz/shared/widgets/buzz_toast_host.dart';
import 'package:buzz/shared/read_state/read_state_provider.dart';
import 'package:buzz/shared/profile/user_cache_provider.dart';
import 'package:buzz/shared/profile/user_profile.dart';
import 'package:buzz/shared/shortcuts/home_screen_shortcuts.dart';
import 'package:buzz/shared/widgets/frosted_app_bar.dart';
import 'package:buzz/features/home/buzz_meadow.dart';
import 'package:buzz/features/home/home_launcher.dart';
import 'package:buzz/features/home/home_navigation_agent.dart';
import 'package:buzz/features/home/home_voice_capture.dart';
import 'package:buzz/features/home/home_conversation.dart';
import 'package:buzz/features/home/home_page.dart';
import 'package:buzz/features/home/network_brief.dart';
import 'package:buzz/shared/audio/voice_note_recorder.dart';
import 'package:buzz/shared/transcription/device_transcription.dart';
import 'package:buzz/features/home/messages_navigation_bar.dart';
import 'package:buzz/shared/widgets/ios_message_create_button.dart';
import 'package:buzz/shared/widgets/ios_navigation_bar.dart';
import 'package:buzz/features/search/search_page.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:hooks_riverpod/misc.dart' show Override;
import 'package:image_picker/image_picker.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform_views,
      (_) async => null,
    );
  });
  tearDown(() {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform_views,
      null,
    );
  });
  Future<Widget> buildHome({
    bool startOnBriefing = false,
    bool longSolo = false,
    bool inboxUnread = false,
    bool disableAnimations = false,
    Gradient? topSectionGradient,
    ValueChanged<ValueNotifier<VoidCallback?>>? onNewChatAction,
    String? bestie,
    Stream<String?>? bestieUpdates,
    ValueChanged<String>? onOpenBestie,
    DeviceTranscription? speech,
    VoiceNoteRecorder? recorder,
    Future<NetworkBrief?> Function()? loadBrief,
    List<Channel>? teamChannels,
    Future<List<Channel>> Function()? directory,
    double? textScale,
    List<Override> extraOverrides = const [],
  }) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final voiceNavigation = startOnBriefing ? HomeVoiceNavigation() : null;
    return ProviderScope(
      overrides: [
        if (loadBrief != null)
          networkBriefProvider.overrideWith((_) => loadBrief()),
        if (speech != null)
          deviceTranscriptionProvider.overrideWithValue(() => speech),
        if (recorder != null)
          homeVoiceRecorderFactoryProvider.overrideWithValue(() => recorder),
        savedPrefsProvider.overrideWithValue(prefs),
        inboxHasUnreadProvider.overrideWithValue(inboxUnread),
        defaultAgentProvider.overrideWith(
          (ref) => bestieUpdates ?? Stream.value(bestie),
        ),
        channelsProvider.overrideWith(() => _Channels(teamChannels, directory)),
        // Lifecycle changes here exercise Home, not the relay connection.
        appLifecycleProvider.overrideWith(_Lifecycle.new),
        ...extraOverrides,
      ],
      child: MaterialApp(
        navigatorObservers: [?voiceNavigation],
        theme: AppTheme.light(topSectionGradient: topSectionGradient),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            disableAnimations: disableAnimations,
            textScaler: textScale == null ? null : TextScaler.linear(textScale),
          ),
          child: voiceNavigation == null
              ? child!
              : BuzzToastHost(
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      child!,
                      IosCompositionLayer(
                        child: HomeLauncher(
                          onNavigate: voiceNavigation.navigate,
                          voiceNavigation: voiceNavigation,
                        ),
                      ),
                    ],
                  ),
                ),
        ),
        home: HomePage(
          voiceNavigation: voiceNavigation,
          onAgents: showAgents,
          openBestieConversation: (_, _, pubkey) async =>
              onOpenBestie?.call(pubkey),
          defaultAgentBuilder: (context) =>
              DefaultAgentLauncher(onChooseAgent: () => showAgents(context)),
          mePageBuilder: (_, action, workspace) {
            onNewChatAction?.call(action);
            return SliverToBoxAdapter(
              child: MeSection(
                label: 'Chats',
                children: [
                  const Text('Personal workspace'),
                  if (longSolo) ...[
                    const SizedBox(height: 1200),
                    const SizedBox(height: 44, child: Text('Last solo chat')),
                  ],
                ],
              ),
            );
          },
          settingsPageBuilder: _buildSettingsPage,
        ),
      ),
    );
  }

  Future<void> openLauncher(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Community menu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Home'));
    await tester.pumpAndSettle();
    expect(find.byType(HomeLauncher), findsOneWidget);
  }

  testWidgets('Home opens and dismisses both sheets with inward edge pulls', (
    tester,
  ) async {
    await tester.pumpWidget(
      await buildHome(
        startOnBriefing: true,
        speech: _HomeSpeech(),
        recorder: _HomeRecorder(),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Buzzzup!').hitTestable(), findsOneWidget);
    expect(find.text('General').hitTestable(), findsNothing);
    expect(find.byType(ActivityPage), findsNothing);
    await tester.dragFrom(const Offset(140, 210), const Offset(600, 0));
    await tester.pumpAndSettle();
    expect(find.text('Buzzzup!').hitTestable(), findsOneWidget);

    final shortPull = await tester.startGesture(const Offset(2, 210));
    await shortPull.moveBy(const Offset(28, 0));
    await tester.pump(const Duration(milliseconds: 600));
    await shortPull.up();
    await tester.pumpAndSettle();
    expect(find.text('Buzzzup!').hitTestable(), findsOneWidget);

    await tester.dragFrom(const Offset(2, 210), const Offset(220, 0));
    await tester.pumpAndSettle();
    expect(find.text('General').hitTestable(), findsOneWidget);
    expect(find.text('Buzzzup!').hitTestable(), findsNothing);
    final dock = find.byKey(const ValueKey('home-agent-dock'));
    expect(dock.hitTestable(), findsOneWidget);

    await tester.dragFrom(const Offset(798, 210), const Offset(-220, 0));
    await tester.pumpAndSettle();
    expect(find.text('Buzzzup!').hitTestable(), findsOneWidget);
    expect(find.byType(ActivityPage), findsNothing);

    await tester.dragFrom(const Offset(798, 210), const Offset(-220, 0));
    await tester.pumpAndSettle();
    expect(find.byType(ActivityPage).hitTestable(), findsOneWidget);
    expect(dock.hitTestable(), findsOneWidget);
    await tester.drag(dock, const Offset(0, -155));
    await tester.pumpAndSettle();
    expect(find.text('Listening…'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Honeypenny'), findsNothing);
    expect(find.byType(ActivityPage).hitTestable(), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Buzzzup!').hitTestable(), findsOneWidget);
    expect(find.byType(ActivityPage), findsNothing);
  });

  final dock = find.byKey(const ValueKey('home-agent-dock'));

  Future<void> wakeAgent(
    WidgetTester tester, {
    String name = 'Honeypenny',
  }) async {
    await tester.drag(dock, const Offset(0, -155));
    await tester.pumpAndSettle();
    expect(find.text(name), findsOneWidget);
    expect(find.text('Listening…'), findsOneWidget);
  }

  Future<void> pauseAfterSpeech(
    WidgetTester tester,
    _HomeRecorder recorder,
  ) async {
    await tester.pump(const Duration(milliseconds: 400));
    recorder.amplitude.add(.036);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 849));
    expect(find.text('Listening…'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump();
    expect(find.text('Thinking…'), findsOneWidget);
  }

  List<String> captureSpokenReplies() {
    final spoken = <String>[];
    const voice = MethodChannel('buzz/home_speech');
    binding.defaultBinaryMessenger.setMockMethodCallHandler(voice, (
      call,
    ) async {
      if (call.method != 'speak') return null;
      spoken.add(call.arguments as String);
      return true;
    });
    addTearDown(
      () =>
          binding.defaultBinaryMessenger.setMockMethodCallHandler(voice, null),
    );
    return spoken;
  }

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

  testWidgets(
    'iPhone voice blur spans the route and leaves the controls clear',
    (tester) async {
      tester.view.physicalSize = const Size(440, 956);
      tester.view.devicePixelRatio = 1;
      tester.view.padding = const FakeViewPadding(top: 62, bottom: 34);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        await buildHome(
          startOnBriefing: true,
          speech: _HomeSpeech(),
          extraOverrides: [
            homeVoiceRecorderFactoryProvider.overrideWithValue(
              _HomeRecorder.new,
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final nativeBlur = find.byWidgetPredicate(
        (widget) =>
            widget is UiKitView &&
            widget.viewType == 'buzz/toast_layer' &&
            (widget.creationParams as Map?)?['blur'] == true,
      );
      await wakeAgent(tester);
      expect(nativeBlur, findsNothing);
      await tester.tap(find.byTooltip('Dock Honeypenny'));
      await tester.pumpAndSettle();
      await tester.dragFrom(const Offset(2, 210), const Offset(240, 0));
      await tester.pumpAndSettle();
      expect(find.text('General').hitTestable(), findsOneWidget);
      await wakeAgent(tester);
      expect(nativeBlur, findsOneWidget);
      expect(tester.getRect(nativeBlur), const Rect.fromLTWH(0, 0, 440, 956));
      expect(
        find.bySemanticsLabel('Finish voice command').hitTestable(),
        findsOneWidget,
      );
      await tester.tap(find.byTooltip('Dock Honeypenny'));
      await tester.pumpAndSettle();
      expect(nativeBlur, findsNothing);
      expect(find.text('General').hitTestable(), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets('the bee blurs Messages and Escape restores the same sheet', (
    tester,
  ) async {
    await tester.pumpWidget(
      await buildHome(
        startOnBriefing: true,
        speech: _HomeSpeech(),
        recorder: _HomeRecorder(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.dragFrom(const Offset(2, 210), const Offset(240, 0));
    await tester.pumpAndSettle();
    final channel = find.text('General');
    final original = tester.element(channel);
    final blur = find.byKey(const ValueKey('home-agent-blur'));
    await tester.drag(dock, const Offset(0, -24));
    await tester.pumpAndSettle();
    expect(blur, findsNothing);
    expect(channel.hitTestable(), findsOneWidget);
    await wakeAgent(tester);
    expect(tester.widget<BackdropFilter>(blur).enabled, isTrue);
    expect(tester.element(channel), same(original));
    expect(channel.hitTestable(), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(blur, findsNothing);
    expect(tester.element(channel.hitTestable()), same(original));
  });

  testWidgets('large briefing and voice answer scroll clear of the dock', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(top: 52, bottom: 30);
    addTearDown(tester.view.reset);
    final viewer = 'a' * 64;
    final speech = _HomeSpeech();
    final recorder = _HomeRecorder();
    captureSpokenReplies();
    await tester.pumpWidget(
      await buildHome(
        startOnBriefing: true,
        textScale: 1.6,
        disableAnimations: true,
        speech: speech,
        recorder: recorder,
        extraOverrides: [myPubkeyProvider.overrideWithValue(viewer)],
        loadBrief: () async => (
          date: clock.now(),
          messages: 500,
          authors: 30,
          mentions: 2,
          channels: {'channel': 400, 'other': 100},
          capped: true,
        ),
      ),
    );
    await tester.pumpAndSettle();
    ProviderScope.containerOf(tester.element(find.byType(HomePage)))
        .read(userCacheProvider.notifier)
        .put(UserProfile(pubkey: viewer, displayName: 'Kai'));
    await tester.pumpAndSettle();
    expect(find.text('Buzzzup Kai!'), findsOneWidget);
    final summary = find.textContaining('at least 500 messages');
    expect(
      find.textContaining('#General was busiest in this sample.'),
      findsOneWidget,
    );
    final garden = find.byWidgetPredicate(
      (w) => w is CustomPaint && w.painter is BuzzMeadow,
    );
    final meadow = tester.element(garden);
    final gardenTop = tester.getTopLeft(garden).dy;
    final dockTop = tester.getTopLeft(dock).dy;
    expect(tester.getBottomLeft(summary).dy, greaterThan(dockTop));
    await tester.dragFrom(
      const Offset(120, 420),
      Offset(0, -tester.getSize(summary).height),
    );
    await tester.pumpAndSettle();
    expect(tester.getBottomLeft(summary).dy, lessThan(dockTop));
    await wakeAgent(tester);
    await pauseAfterSpeech(tester, recorder);
    speech.result.complete('Give me a briefing');
    await tester.pumpAndSettle();
    final reply = find.descendant(
      of: find.byKey(const ValueKey('home-agent-face')),
      matching: summary,
    );
    expect(find.byKey(const ValueKey('home-agent-blur')), findsNothing);
    expect(tester.element(garden), same(meadow));
    expect(tester.getBottomLeft(reply).dy, greaterThan(gardenTop));
    await tester.dragFrom(
      Offset(120, gardenTop - 32),
      Offset(0, -tester.getBottomLeft(reply).dy),
    );
    await tester.pumpAndSettle();
    expect(tester.getBottomLeft(reply).dy, lessThan(gardenTop));
    await tester.tap(find.byTooltip('Dock Honeypenny'));
    await tester.pumpAndSettle();
    expect(tester.getBottomLeft(summary).dy, lessThan(dockTop));
  });

  testWidgets(
    'the bee settles at the center while the meadow follows the throw speed',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final speech = _HomeSpeech();
      await tester.pumpWidget(
        await buildHome(
          startOnBriefing: true,
          speech: speech,
          extraOverrides: [
            homeVoiceRecorderFactoryProvider.overrideWithValue(
              _HomeRecorder.new,
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final bee = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is BuzzBee,
      );
      final garden = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is BuzzMeadow,
      );
      Offset camera() =>
          (tester.widget<CustomPaint>(garden).painter! as BuzzMeadow)
              .camera!
              .value;
      final rest = tester.getCenter(bee);
      await tester.drag(dock, const Offset(-8, -24));
      await tester.pumpAndSettle();
      expect(camera(), Offset.zero);
      expect(tester.getCenter(bee), rest);
      Future<({Offset bee, Offset garden, Offset header})> toss(int ms) async {
        await tester.timedDrag(
          dock,
          const Offset(-48, -96),
          Duration(milliseconds: ms),
          frequency: 120,
        );
        await tester.pump();
        expect(find.text('Listening…'), findsOneWidget);
        final release = tester.getCenter(bee);
        await tester.pump(const Duration(milliseconds: 180));
        final mid = tester.getCenter(bee);
        expect(mid.dy, lessThan(release.dy));
        expect(mid.dy, greaterThan(422));
        await tester.pump(const Duration(milliseconds: 360));
        final landed = tester.getCenter(bee);
        final atLanding = camera();
        expect(landed, const Offset(195, 422));
        await tester.pump(const Duration(milliseconds: 300));
        expect(tester.getCenter(bee), landed);
        // The meadow still has momentum well beyond the old 540 ms cutoff.
        expect(camera().dy, lessThan(atLanding.dy - 8));
        await tester.pumpAndSettle();
        expect(find.text('Listening…'), findsOneWidget);
        expect(find.byKey(const ValueKey('home-agent-blur')), findsNothing);
        final result = (
          bee: tester.getCenter(bee),
          garden: camera(),
          header: tester.getCenter(find.text('Listening…')),
        );
        await tester.tap(find.byTooltip('Dock Honeypenny'));
        await tester.pumpAndSettle();
        expect(camera(), Offset.zero);
        expect(tester.getCenter(bee), rest);
        return result;
      }

      final drag = await tester.startGesture(rest);
      await drag.moveBy(const Offset(-42, -90));
      await tester.pump();
      expect(tester.getCenter(bee), rest + const Offset(-42, -90));
      expect(camera().dy, lessThan(0));
      await drag.moveBy(const Offset(-250, -480));
      await tester.pump();
      expect(
        tester.getTopLeft(bee).dy,
        greaterThan(tester.getTopLeft(garden).dy),
      );
      await drag.cancel();
      await tester.pumpAndSettle();
      expect(camera(), Offset.zero);
      expect(tester.getCenter(bee), rest);
      final gentle = await toss(640);
      final fast = await toss(65);
      expect(fast.header, gentle.header);
      expect(gentle.garden.dy, lessThan(0));
      expect(fast.garden.dy, lessThan(gentle.garden.dy - 50));
      expect(fast.garden.dx, lessThan(gentle.garden.dx - 25));
      expect(fast.bee, const Offset(195, 422));
      expect(gentle.bee, fast.bee);
      expect(fast.bee.dy, greaterThan(tester.getTopLeft(garden).dy));
    },
  );

  testWidgets('the bee follows a pull and speaks search results in place', (
    tester,
  ) async {
    final speech = _HomeSpeech();
    final recorder = _HomeRecorder();
    final spoken = captureSpokenReplies();
    final search = _HomeSearchRelay();
    await tester.pumpWidget(
      await buildHome(
        speech: speech,
        recorder: recorder,
        extraOverrides: [relaySessionProvider.overrideWith(() => search)],
      ),
    );
    await tester.pumpAndSettle();
    await openLauncher(tester);

    expect(find.text('Type'), findsNothing);
    expect(find.byType(TextField), findsNothing);
    await tester.tap(dock);
    await tester.pumpAndSettle();
    expect(find.text('Buzzzup!'), findsOneWidget);
    await tester.drag(dock, const Offset(0, -24));
    await tester.pumpAndSettle();
    expect(find.text('Buzzzup!'), findsOneWidget);

    final bee = find.byWidgetPredicate(
      (widget) => widget is CustomPaint && widget.painter is BuzzBee,
    );
    final resting = tester.getCenter(bee);
    final pull = await tester.startGesture(tester.getCenter(dock));
    await pull.moveBy(const Offset(0, -75));
    await tester.pump();
    expect(tester.getCenter(bee).dy, lessThan(resting.dy));
    expect(find.byKey(const ValueKey('home-agent-blur')), findsNothing);
    expect(find.text('Listening…'), findsNothing);
    await pull.up();
    await tester.pumpAndSettle();
    expect(find.text('Honeypenny'), findsOneWidget);
    expect(find.text('Buzzzup!').hitTestable(), findsNothing);
    expect(find.text('Listening…'), findsOneWidget);

    await pauseAfterSpeech(tester, recorder);
    speech.result.complete('Hey Honeypenny, could you search for Q4 Roadmap?');
    await tester.pumpAndSettle();
    expect(search.queries, ['Q4 Roadmap']);
    expect(find.byType(HomeLauncher), findsOneWidget);
    expect(find.byType(SearchPage), findsNothing);
    expect(find.textContaining(_HomeSearchRelay.hit.content), findsOneWidget);
    expect(spoken, ['I found one matching message in Buzz.']);
    final landing = await tester.startGesture(tester.getCenter(bee));
    await landing.moveBy(const Offset(0, 160));
    await tester.pump();
    await landing.up();
    await tester.pumpAndSettle();
    expect(tester.getCenter(bee), resting);
    expect(find.text('Buzzzup!').hitTestable(), findsOneWidget);
  });

  testWidgets('pulling down docks the bee and discards a late result', (
    tester,
  ) async {
    final speech = _HomeSpeech();
    final recorder = _HomeRecorder();
    await tester.pumpWidget(
      await buildHome(speech: speech, recorder: recorder),
    );
    await tester.pumpAndSettle();
    await openLauncher(tester);

    await wakeAgent(tester);
    await pauseAfterSpeech(tester, recorder);
    await tester.drag(
      find.byKey(const ValueKey('home-agent-face')),
      const Offset(0, 160),
    );
    speech.result.complete('Could you show me the activity, please?');
    await tester.pumpAndSettle();

    expect(find.text('Buzzzup!'), findsOneWidget);
    expect(find.byType(ActivityPage), findsNothing);
    await tester.tap(find.byTooltip('Open Messages'));
    await tester.pumpAndSettle();
    expect(find.byType(HomeLauncher), findsNothing);
    expect(find.text('General'), findsOneWidget);
  });

  for (final reduceMotion in [false, true]) {
    testWidgets('the listening bee respects Reduce Motion ($reduceMotion)', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      const appLinksEvents = MethodChannel('com.llfbandit.app_links/events');
      binding.defaultBinaryMessenger.setMockMethodCallHandler(
        appLinksEvents,
        (_) async => null,
      );
      addTearDown(
        () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
          appLinksEvents,
          null,
        ),
      );
      final recorder = _HomeRecorder();
      final speech = _HomeSpeech();
      await tester.pumpWidget(
        await buildHome(
          speech: speech,
          recorder: recorder,
          disableAnimations: reduceMotion,
        ),
      );
      await tester.pumpAndSettle();
      await openLauncher(tester);
      await wakeAgent(tester);
      final bee = find.byWidgetPredicate(
        (widget) => widget is CustomPaint && widget.painter is BuzzBee,
      );
      Future<List<int>> pixels(Finder target) async {
        final recorder = ui.PictureRecorder();
        tester
            .widget<CustomPaint>(target)
            .painter!
            .paint(Canvas(recorder), tester.getSize(target));
        final picture = recorder.endRecording();
        final image = picture.toImageSync(160, 120);
        final bytes = await tester.runAsync(() => image.toByteData());
        image.dispose();
        picture.dispose();
        return bytes!.buffer.asUint8List();
      }

      // The microphone animation must leave the tap target centered.
      await tester.pump(const Duration(milliseconds: 1950));
      final meter = find.byKey(const ValueKey('home-voice-meter'));
      final silence = await pixels(meter);
      recorder.amplitude.add(.036);
      expect(listEquals(silence, await pixels(meter)), reduceMotion);
      recorder.amplitude.add(0.75);
      final before = await pixels(bee);
      final start = tester.getCenter(bee);
      await tester.pump(const Duration(milliseconds: 170));
      final after = await pixels(bee);
      expect(start, const Offset(195, 422));
      expect(tester.getCenter(bee), start);
      expect(find.byKey(const ValueKey('home-agent-blur')), findsNothing);
      expect(find.text('Listening…'), findsOneWidget);
      await tester.tap(bee);
      await tester.pump();
      expect(find.text('Thinking…'), findsOneWidget);
      speech.result.complete('');
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(listEquals(before, after), reduceMotion);
    });
  }

  testWidgets('a second phrase restarts the short pause after clear speech', (
    tester,
  ) async {
    final speech = _HomeSpeech();
    final recorder = _HomeRecorder();
    await tester.pumpWidget(
      await buildHome(speech: speech, recorder: recorder),
    );
    await tester.pumpAndSettle();
    await openLauncher(tester);
    await wakeAgent(tester);
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 80));
      recorder.amplitude.add(.12);
    }
    await tester.pump(const Duration(milliseconds: 480));
    recorder.amplitude.add(.09);
    await tester.pump(const Duration(milliseconds: 599));
    expect(find.text('Listening…'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump();
    expect(find.text('Thinking…'), findsOneWidget);
    speech.result.complete('');
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final started in [false, true]) {
    testWidgets(
      'interrupt waits for native stop and ignores late Nova audio (playing: $started)',
      (tester) async {
        final speech = _HomeSpeech();
        final audio = StreamController<List<int>>();
        final stopped = Completer<void>();
        final calls = <String>[];
        var captures = 0;
        var cancelled = false;
        const voice = MethodChannel('buzz/home_speech');
        binding.defaultBinaryMessenger.setMockMethodCallHandler(voice, (
          call,
        ) async {
          calls.add(call.method);
          if (call.method == 'stop') await stopped.future;
          return true;
        });
        addTearDown(() {
          binding.defaultBinaryMessenger.setMockMethodCallHandler(voice, null);
        });
        await tester.pumpWidget(
          await buildHome(
            startOnBriefing: true,
            extraOverrides: [
              deviceTranscriptionProvider.overrideWithValue(
                () => captures == 0 ? speech : _HomeSpeech(),
              ),
              homeVoiceRecorderFactoryProvider.overrideWithValue(() {
                captures++;
                return _HomeRecorder();
              }),
              homeConversationProvider.overrideWithValue(
                (_, _, {previousLookup, result}) async => (
                  action: HomeConversationAction.reply,
                  text: 'The review is Thursday.',
                  query: null,
                ),
              ),
              homeNovaSpeechProvider.overrideWithValue((_, abort) {
                unawaited(abort.then((_) => cancelled = true));
                return audio.stream;
              }),
            ],
          ),
        );
        await tester.pumpAndSettle();
        await wakeAgent(tester);
        await tester.tap(find.bySemanticsLabel('Finish voice command'));
        speech.result.complete('When is the review?');
        await tester.pumpAndSettle();
        if (started) {
          audio.add(List.filled(1920, 0));
          await tester.pumpAndSettle();
        }
        expect(find.text(started ? 'Speaking…' : 'Replying…'), findsOneWidget);
        await tester.tap(find.bySemanticsLabel('Interrupt reply and talk'));
        await tester.pumpAndSettle();
        expect(cancelled, isTrue);
        expect(captures, 1);
        expect(calls.last, 'stop');
        expect(find.text('Listening…'), findsNothing);
        stopped.complete();
        await tester.pumpAndSettle();
        expect(captures, 2);
        expect(find.text('Listening…'), findsOneWidget);
        expect(find.text('The review is Thursday.'), findsOneWidget);
        audio.add(List.filled(3200, 0));
        unawaited(audio.close());
        await tester.pumpAndSettle();
        expect(calls, [
          if (started) ...['beginNova', 'appendNova'],
          'stop',
        ]);
        expect(captures, 2);
        expect(find.text('Listening…'), findsOneWidget);
        await tester.tap(find.byTooltip('Dock Honeypenny'));
        await tester.pumpAndSettle();
      },
    );
  }

  testWidgets('the agent waits for speech setup and accepts tap to finish', (
    tester,
  ) async {
    final preparation = Completer<void>();
    final speech = _HomeSpeech(preparation: preparation);
    await tester.pumpWidget(
      await buildHome(speech: speech, recorder: _HomeRecorder()),
    );
    await tester.pumpAndSettle();
    await openLauncher(tester);
    await tester.drag(dock, const Offset(0, -155));
    await tester.pumpAndSettle();

    expect(find.text('Getting ready…'), findsOneWidget);
    expect(find.text('Listening…'), findsNothing);
    preparation.complete();
    await tester.pumpAndSettle();

    expect(find.text('Listening…'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Finish voice command'));
    await tester.pumpAndSettle();
    expect(find.text('Thinking…'), findsOneWidget);

    speech.result.complete('Could you show me the activity, please?');
    await tester.pumpAndSettle();
    expect(find.byType(ActivityPage), findsOneWidget);
  });

  testWidgets(
    'Honeypenny answers from a lookup and carries context into a follow-up',
    (tester) async {
      final speech = List.generate(4, (_) => _HomeSpeech());
      final recorder = List.generate(4, (_) => _HomeRecorder());
      var captures = 0;
      final delivered = Completer<bool>();
      final audio = StreamController<List<int>>();
      addTearDown(() async {
        if (!audio.isClosed) await audio.close();
      });
      final playback = <String>[];
      final search = _HomeSearchRelay();
      final sentToNova = <String>[];
      const question = 'What should I look for in Buzz?';
      const answer = 'The team has a roadmap review scheduled for Thursday.';
      const followUpAnswer = 'Thursday.';
      const voice = MethodChannel('buzz/home_speech');
      binding.defaultBinaryMessenger.setMockMethodCallHandler(voice, (
        call,
      ) async {
        playback.add(call.method);
        return switch (call.method) {
          'beginNova' || 'appendNova' => true,
          'finishNova' => delivered.future,
          _ => null,
        };
      });
      addTearDown(
        () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
          voice,
          null,
        ),
      );
      await tester.pumpWidget(
        await buildHome(
          extraOverrides: [
            relaySessionProvider.overrideWith(() => search),
            homeShareRelayContextProvider.overrideWithValue(true),
            deviceTranscriptionProvider.overrideWithValue(
              () => speech[captures],
            ),
            homeVoiceRecorderFactoryProvider.overrideWithValue(
              () => recorder[captures++],
            ),
            homeNovaSpeechProvider.overrideWithValue((text, _) {
              sentToNova.add(text);
              return text == question
                  ? audio.stream
                  : Stream.value(List.filled(3200, 0));
            }),
            homeConversationProvider.overrideWithValue((
              messages,
              _, {
              previousLookup,
              result,
            }) async {
              if (messages.length == 1) {
                expect(
                  messages.single.content,
                  'Can you look something up for me?',
                );
                return (
                  action: HomeConversationAction.clarify,
                  text: question,
                  query: null,
                );
              }
              if (result != null) {
                expect(result.lookup.query, 'next quarter roadmap');
                expect(result.excerpts, [_HomeSearchRelay.hit.content]);
                return (
                  action: HomeConversationAction.reply,
                  text: answer,
                  query: null,
                );
              }
              if (messages.length == 5) {
                expect(messages[3].content, answer);
                expect(messages.last.content, 'What day did they say?');
                expect(previousLookup, (
                  action: HomeConversationAction.search,
                  query: 'next quarter roadmap',
                ));
                return (
                  action: HomeConversationAction.reply,
                  text: followUpAnswer,
                  query: null,
                );
              }
              expect(messages[1], (role: 'assistant', content: question));
              expect(messages.last.content, 'The roadmap for next quarter.');
              return (
                action: HomeConversationAction.search,
                text: '',
                query: 'next quarter roadmap',
              );
            }),
          ],
        ),
      );
      await tester.pumpAndSettle();
      await openLauncher(tester);
      await wakeAgent(tester);

      await tester.tap(find.bySemanticsLabel('Finish voice command'));
      speech[0].result.complete('Can you look something up for me?');
      await tester.pumpAndSettle();

      expect(find.text(question), findsOneWidget);
      expect(playback, isEmpty);
      expect(find.text('Replying…'), findsOneWidget);
      expect(find.text('Speaking…'), findsNothing);
      audio.add(List.filled(1919, 0));
      await tester.pump();
      expect(playback, isEmpty);
      audio.add([0]);
      await tester.pumpAndSettle();
      expect(playback, ['beginNova', 'appendNova']);
      expect(find.text('Speaking…'), findsOneWidget);
      expect(find.text('Listening…'), findsNothing);
      expect(find.text('Send to Bestie'), findsNothing);
      unawaited(audio.close());
      await tester.pumpAndSettle();
      expect(playback.last, 'finishNova');
      expect(find.text('Listening…'), findsNothing);
      delivered.complete(true);
      await tester.pumpAndSettle();

      expect(find.text('Listening…'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Finish voice command'));
      speech[1].result.complete('The roadmap for next quarter.');
      await tester.pumpAndSettle();
      expect(search.queries, ['next quarter roadmap']);
      expect(find.byType(HomeLauncher), findsOneWidget);
      expect(find.byType(SearchPage), findsNothing);
      expect(find.textContaining(_HomeSearchRelay.hit.content), findsOneWidget);
      expect(sentToNova, [question, answer]);
      expect(find.text('Listening…'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Finish voice command'));
      speech[2].result.complete('What day did they say?');
      await tester.pumpAndSettle();
      expect(sentToNova, [question, answer, followUpAnswer]);
      expect(playback, isNot(contains('speak')));
      expect(find.text('Listening…'), findsOneWidget);
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(find.text('Listening…'), findsNothing);
      expect(find.text(followUpAnswer), findsOneWidget);
    },
  );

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
    await pauseAfterSpeech(tester, recorder);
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
        await pauseAfterSpeech(tester, recorder);
        speech.result.complete('What did I miss today?');
        await tester.pumpAndSettle();

        expect(spoken.single, contains('12 messages across 2 conversations'));
        expect(find.text('Checking the network…'), findsNothing);
      } finally {
        refresh.complete(snapshot);
      }
    });
  });

  testWidgets('every Home shortcut inherits the conversation controller', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final scenario in [
      (size: const Size(1024, 768), rail: 0.0),
      (size: const Size(466, 678), rail: 76.0),
      (size: const Size(951, 669), rail: 76.0),
    ]) {
      tester.view.physicalSize = scenario.size;
      tester.view.viewPadding = FakeViewPadding(right: scenario.rail);
      tester.view.padding = tester.view.viewPadding;
      await tester.pumpWidget(await buildHome());
      await tester.pumpAndSettle();
      final launcherContext = tester.element(find.byType(DefaultAgentLauncher));
      final controller = tester
          .widget<AdaptiveConversationPane>(
            find.byType(AdaptiveConversationPane),
          )
          .controller;
      expect(ConversationPaneScope.maybeOf(launcherContext), same(controller));
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('keyboard in a phone conversation does not rebuild Home', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var homeBuilds = 0;
    await tester.pumpWidget(
      await buildHome(onNewChatAction: (_) => homeBuilds++),
    );
    await tester.pumpAndSettle();
    tester
        .widget<AdaptiveConversationPane>(find.byType(AdaptiveConversationPane))
        .controller
        .open(
          'sample',
          (_) => const Scaffold(body: Text('Conversation content')),
        );
    await tester.pumpAndSettle();
    expect(find.text('Conversation content'), findsOneWidget);
    homeBuilds = 0;

    for (var frame = 1; frame <= 20; frame++) {
      tester.view.viewInsets = FakeViewPadding(bottom: frame * 15.0);
      await tester.pump(const Duration(milliseconds: 16));
    }

    expect(homeBuilds, 0);
  });

  for (final (name, size, rightInset, platform) in [
    ('phone', const Size(402, 874), 0.0, null),
    ('iOS Duo', const Size(951, 669), 76.0, TargetPlatform.iOS),
  ]) {
    testWidgets('a sheet opening above Home does not rebuild its inventory '
        '($name)', (tester) async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = size;
      tester.view.viewPadding = FakeViewPadding(right: rightInset);
      tester.view.padding = tester.view.viewPadding;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(await buildHome());
      await tester.pumpAndSettle();
      final rebuilds = <String>[];
      debugOnRebuildDirtyWidget = (element, _) {
        final type = '${element.widget.runtimeType}';
        if (const {'HomePage', 'ChannelsPage', '_ChannelTile'}.contains(type)) {
          rebuilds.add(type);
        }
      };
      addTearDown(() => debugOnRebuildDirtyWidget = null);

      unawaited(
        showModalBottomSheet<void>(
          context: tester.element(find.byType(ChannelsPage)),
          useRootNavigator: true,
          builder: (_) => const Text('Sheet'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Sheet'), findsOneWidget);
      Navigator.of(tester.element(find.text('Sheet'))).pop();
      await tester.pumpAndSettle();
      debugOnRebuildDirtyWidget = null;
      debugDefaultTargetPlatformOverride = null;

      expect(rebuilds, isEmpty);
    });
  }

  testWidgets('feedback clears floating navigation and wraps large text', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    tester.view.viewPadding = const FakeViewPadding(bottom: 34);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(await buildHome());
    await tester.pumpAndSettle();
    final navigation = find.byType(MessagesNavigationBar);
    final originalTop = tester.getTopLeft(navigation).dy;
    final context = tester.element(find.text('General'));
    final messenger = ScaffoldMessenger.of(context);
    messenger.showSnackBar(const SnackBar(content: Text('Copied')));
    await tester.pumpAndSettle();
    expect(
      tester.getBottomLeft(find.byType(SnackBar)).dy,
      lessThanOrEqualTo(originalTop),
    );
    expect(tester.getTopLeft(navigation).dy, originalTop);
    messenger.removeCurrentSnackBar();
    messenger.showSnackBar(
      const SnackBar(
        content: Text(
          'Could not share this image. Please try again in a moment.',
          textScaler: TextScaler.linear(2),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester.getBottomLeft(find.byType(SnackBar)).dy,
      lessThanOrEqualTo(tester.getTopLeft(navigation).dy),
    );
    expect(tester.takeException(), isNull);
    messenger.removeCurrentSnackBar();
    await tester.pumpAndSettle();
  });

  testWidgets(
    'Duo Messages keeps its title and switcher aligned across folds',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(951, 669);
      tester.view.viewPadding = const FakeViewPadding(right: 76);
      tester.view.padding = const FakeViewPadding(right: 76);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(await buildHome(longSolo: true));
      await tester.pumpAndSettle();
      final bar = find.byWidgetPredicate(
        (widget) => widget is FrostedAppBar && widget.nativeTitle == 'Messages',
      );
      expect(tester.widget<FrostedAppBar>(bar).nativeLargeTitle, isTrue);
      expect(tester.getSize(bar).width, 375);
      expect(
        find.byWidgetPredicate((w) => w is Image && w.semanticLabel == 'Buzz'),
        findsOneWidget,
      );
      expect(tester.getTopLeft(bar).dy, 0);
      final menu = find.byWidgetPredicate(
        (widget) =>
            widget is IosMessageCreateButton &&
            widget.accessibilityLabel == 'Community menu',
      );
      final nativeTitle = find.byWidgetPredicate(
        (w) => w is IosNavigationBar && w.title == 'Messages',
      );
      final navigation = tester.widget<IosNavigationBar>(nativeTitle);
      expect(navigation.alignCollapsedTitleToLeading, isFalse);
      final options = find.byTooltip('Messages options');
      final optionsAtRest = tester.getCenter(options);
      expect(optionsAtRest.dx, lessThan(tester.getCenter(bar).dx));
      expect(navigation.prefersSoftTopEdge, isTrue);
      final controlsAtRest = tester.getCenter(menu);
      final originalHeaderRect = tester.getRect(bar);
      final scrollable = find.byType(Scrollable).first;
      await tester.drag(scrollable, const Offset(0, -250));
      await tester.pumpAndSettle();
      expect(tester.getSize(bar).height, lessThan(originalHeaderRect.height));
      expect(tester.getCenter(menu), controlsAtRest);
      expect(tester.getCenter(options), optionsAtRest);
      expect(
        find.byWidgetPredicate(
          (widget) =>
              widget is IosMessageCreateButton &&
              widget.accessibilityLabel == 'Community menu',
        ),
        findsOneWidget,
      );
      tester.view.physicalSize = const Size(466, 678);
      await tester.pumpAndSettle();
      expect(tester.widget<FrostedAppBar>(bar).nativeLargeTitle, isTrue);
      expect(
        tester
            .widget<IosNavigationBar>(nativeTitle)
            .alignCollapsedTitleToLeading,
        isTrue,
      );
      expect(tester.getSize(find.byTooltip('Search')), const Size.square(48));
      final coverMenu = tester.widget<IosMessageCreateButton>(
        find.byKey(const ValueKey('vertical-create-menu')),
      );
      expect(coverMenu.width, 48);
      final closedHeaderRect = tester.getRect(bar);
      expect(closedHeaderRect.left, 0);
      expect(closedHeaderRect.right, 466);
      expect(tester.getRect(scrollable).right, lessThanOrEqualTo(390));
      expect(tester.getRect(menu).right, lessThanOrEqualTo(466 - 76));
      final bell = find.byWidgetPredicate(
        (w) => w is IosGlassNavigationButton && w.semanticLabel == 'Activity',
      );
      expect(tester.getCenter(menu).dy, closeTo(47.8, .01));
      expect(tester.getCenter(bell).dy, closeTo(47.8, .01));
      final railOptions = find.byKey(
        const ValueKey('duo-toolbar-Messages options'),
      );
      expect(
        tester.getCenter(railOptions).dx,
        closeTo(tester.getCenter(find.byTooltip('Search')).dx, 1),
      );
      expect(options, findsNothing);
      expect(
        tester.widget<FrostedAppBar>(bar).alignLargeTitleWithActions,
        isTrue,
      );

      await tester.drag(scrollable, const Offset(0, -200));
      await tester.pumpAndSettle();
      expect(tester.getRect(bar).height, lessThan(closedHeaderRect.height));
      tester.view.physicalSize = const Size(951, 669);
      tester.view.viewPadding = const FakeViewPadding(left: 76);
      tester.view.padding = const FakeViewPadding(left: 76);
      await tester.pumpAndSettle();
      expect(tester.getRect(bar).left, 0);
      expect(tester.getSize(bar).width, 375 + 76);
      expect(tester.getRect(nativeTitle).left, greaterThanOrEqualTo(76));
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets('Duo rail retains unified Messages selection across folds', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(466, 678);
    tester.view.viewPadding = const FakeViewPadding(right: 76);
    tester.view.padding = const FakeViewPadding(right: 76);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(await buildHome(disableAnimations: true));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<MessagesNavigationBar>(find.byType(MessagesNavigationBar))
          .axis,
      Axis.vertical,
    );
    expect(tester.getCenter(find.byTooltip('Search')).dx, greaterThan(390));
    final create = tester.widget<IosMessageCreateButton>(
      find.descendant(
        of: find.byType(MessagesNavigationBar),
        matching: find.byType(IosMessageCreateButton),
      ),
    );
    expect(create.mergingNavigation, isTrue);
    expect(create.navigationAxis, Axis.vertical);
    create.onMenuVisibilityChanged!(true);
    await tester.pumpAndSettle();
    expect(
      tester
          .widgetList<IgnorePointer>(
            find.ancestor(
              of: find.byTooltip('Search'),
              matching: find.byType(IgnorePointer),
            ),
          )
          .any((widget) => widget.ignoring),
      isTrue,
    );
    create.onMenuVisibilityChanged!(false);
    await tester.pumpAndSettle();
    expect(
      tester
          .widgetList<IgnorePointer>(
            find.ancestor(
              of: find.byTooltip('Search'),
              matching: find.byType(IgnorePointer),
            ),
          )
          .any((widget) => widget.ignoring),
      isFalse,
    );

    expect(find.text('Personal workspace'), findsOneWidget);
    final pane = ConversationPaneScope.maybeOf(
      tester.element(find.text('Personal workspace')),
    )!;
    pane.open(
      'sample',
      (_) => const Scaffold(body: Text('Conversation content')),
    );
    await tester.pumpAndSettle();
    expect(find.text('Conversation content'), findsOneWidget);
    expect(find.byType(MessagesNavigationBar), findsNothing);
    tester.view.physicalSize = const Size(951, 669);
    await tester.pumpAndSettle();
    expect(find.byType(MessagesNavigationBar), findsOneWidget);
    expect(find.text('Conversation content'), findsOneWidget);
    expect(pane.selectedId, 'sample');
    final openNavigation = find.byType(MessagesNavigationBar);
    expect(
      tester.widget<MessagesNavigationBar>(openNavigation).axis,
      Axis.horizontal,
    );
    final openBounds = tester.getRect(openNavigation);
    expect(openBounds.left, greaterThanOrEqualTo(0));
    expect(openBounds.right, lessThanOrEqualTo(375));
    expect(openBounds.center.dx, 375 / 2);
    expect(669 - openBounds.bottom, mobileTabBarBottomGap);
    final openCreate = tester.widget<IosMessageCreateButton>(
      find.descendant(
        of: openNavigation,
        matching: find.byType(IosMessageCreateButton),
      ),
    );
    expect(openCreate.navigationAxis, Axis.horizontal);
    openCreate.onMenuVisibilityChanged!(true);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    openCreate.onMenuVisibilityChanged!(false);
    await tester.pumpAndSettle();
    tester.widget<MessagesNavigationBar>(openNavigation).onSearch();
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(SearchPage)).width, 375);
    tester.view.physicalSize = const Size(466, 678);
    await tester.pumpAndSettle();
    final searchHeader = find.descendant(
      of: find.byType(SearchPage),
      matching: find.byType(NavigationBackdrop),
    );
    final searchField = find.byKey(const Key('search-field-container'));
    expect(tester.getRect(searchHeader).left, 0);
    expect(tester.getRect(searchHeader).right, 466);
    expect(tester.getRect(searchField).top, Grid.xs);
    expect(tester.getRect(searchField).right, lessThanOrEqualTo(390));
    tester.view.physicalSize = const Size(951, 669);
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(SearchPage)).width, 375);
    expect(tester.getRect(searchField).top, Grid.twelve);
    Navigator.of(tester.element(find.byType(SearchPage))).pop();
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(669, 951);
    tester.view.viewPadding = const FakeViewPadding(top: 82, bottom: 34);
    tester.view.padding = const FakeViewPadding(top: 82, bottom: 34);
    await tester.pumpAndSettle();
    expect(find.byType(MessagesNavigationBar), findsNothing);
    expect(find.text('Personal workspace'), findsNothing);
    expect(find.text('Conversation content'), findsOneWidget);
    expect(pane.selectedId, 'sample');
    tester.view.viewPadding = const FakeViewPadding(right: 76);
    tester.view.padding = const FakeViewPadding(right: 76);
    tester.view.physicalSize = const Size(951, 669);
    await tester.pumpAndSettle();
    expect(find.text('Personal workspace'), findsOneWidget);
    expect(find.text('Conversation content'), findsOneWidget);

    tester.view.physicalSize = const Size(466, 678);
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Personal workspace'), findsOneWidget);
    expect(find.byType(MessagesNavigationBar), findsOneWidget);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.viewPadding = const FakeViewPadding(bottom: 34);
    tester.view.padding = const FakeViewPadding(bottom: 34);
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<MessagesNavigationBar>(find.byType(MessagesNavigationBar))
          .axis,
      Axis.horizontal,
    );
    expect(tester.takeException(), isNull);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets(
    'Messages lists its inventory and opens Search and Settings above it',
    (tester) async {
      await tester.pumpWidget(await buildHome());
      await tester.pumpAndSettle();
      final navigation = find.byType(MessagesNavigationBar);
      final mountedNavigation = tester.element(navigation);
      final focus = find.byKey(const ValueKey('voice-recording-focus'));
      expect(tester.widget<ImageFiltered>(focus).enabled, isFalse);
      tester.widget<MessagesNavigationBar>(navigation).onRecordingChanged!(
        true,
      );
      await tester.pump();
      expect(tester.widget<ImageFiltered>(focus).enabled, isTrue);
      expect(tester.element(navigation), same(mountedNavigation));
      tester.widget<MessagesNavigationBar>(navigation).onRecordingChanged!(
        false,
      );
      await tester.pump();
      expect(tester.widget<ImageFiltered>(focus).enabled, isFalse);
      expect(find.byTooltip('Messages'), findsNothing);
      expect(find.byTooltip('Solo'), findsNothing);
      expect(find.text('Personal workspace'), findsOneWidget);
      expect(find.text('General'), findsOneWidget);
      final header = tester.widget<FrostedAppBar>(find.byType(FrostedAppBar));
      expect(header.useNativeNavigation, isFalse);
      expect(header.nativeLargeTitle, isFalse);
      expect(header.alwaysFrosted, isTrue);
      expect(header.titleStyle?.fontSize, 17);
      expect(header.centerTitle, isTrue);

      final teamSection = find.descendant(
        of: find.byType(CustomScrollView),
        matching: find.text('Team'),
      );
      await tester.tap(find.text('Chats'));
      await tester.tap(teamSection);
      await tester.pumpAndSettle();
      expect(find.text('Personal workspace').hitTestable(), findsNothing);
      expect(find.text('General').hitTestable(), findsNothing);
      await tester.tap(find.text('Chats'));
      await tester.tap(teamSection);
      await tester.pumpAndSettle();
      expect(find.text('Personal workspace').hitTestable(), findsOneWidget);
      expect(find.text('General').hitTestable(), findsOneWidget);
      expect(find.text('Activity'), findsNothing);
      await tester.tap(find.byTooltip('Activity'));
      await tester.pumpAndSettle();
      expect(find.byType(ActivityPage), findsOneWidget);
      Navigator.of(tester.element(find.byType(ActivityPage))).pop();
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Search'));
      await tester.pumpAndSettle();
      expect(find.byType(SearchPage), findsOneWidget);
      expect(find.byKey(const Key('search-close')), findsOneWidget);
      await tester.tap(find.byKey(const Key('search-close')));
      await tester.pumpAndSettle();
      expect(find.text('General'), findsOneWidget);
      expect(find.byType(MessagesNavigationBar), findsOneWidget);
      await tester.tap(find.byTooltip('Community menu'));
      await tester.pumpAndSettle();
      expect(find.text('Switch community'), findsOneWidget);
      expect(find.text('Agents'), findsOneWidget);
      expect(find.text('Settings'), findsOneWidget);
      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();
      expect(find.text('Your profile destination'), findsOneWidget);
      Navigator.of(tester.element(find.text('Your profile destination'))).pop();
      await tester.pumpAndSettle();
      expect(find.text('General'), findsOneWidget);
      await tester.pumpWidget(await buildHome(longSolo: true));
      await tester.pumpAndSettle();
      await tester.drag(
        find.byType(CustomScrollView).first,
        const Offset(0, -2000),
      );
      await tester.pumpAndSettle();
      expect(
        tester.getBottomLeft(find.text('Last solo chat')).dy,
        lessThanOrEqualTo(
          tester.getTopLeft(find.byType(MessagesNavigationBar)).dy,
        ),
      );
    },
  );

  for (final reduced in [false, true]) {
    testWidgets('New opens creation actions with reduced motion $reduced', (
      tester,
    ) async {
      ValueNotifier<VoidCallback?>? chat;
      var created = 0;
      await tester.pumpWidget(
        await buildHome(
          disableAnimations: reduced,
          onNewChatAction: (value) => chat = value,
        ),
      );
      await tester.pumpAndSettle();
      chat!.value = () => created++;
      await tester.pumpAndSettle();
      final controlsBounds = tester.getRect(find.byType(MessagesNavigationBar));
      await tester.tap(find.byTooltip('New'));
      await tester.pumpAndSettle();
      expect(find.text('New workspace'), findsOneWidget);
      final menu = find
          .ancestor(
            of: find.text('New workspace'),
            matching: find.byType(Material),
          )
          .first;
      final menuBounds = tester.getRect(menu);
      expect(menuBounds.left, closeTo(controlsBounds.left, .01));
      expect(menuBounds.right, closeTo(controlsBounds.right, .01));
      expect(menuBounds.bottom, closeTo(controlsBounds.bottom, .01));
      final rows = ['New chat', 'New channel', 'New DM', 'New workspace'];
      final positions = rows.map(
        (label) => tester.getCenter(find.text(label)).dy,
      );
      expect(positions, orderedEquals(positions.toList()..sort()));
      final divider = find.descendant(of: menu, matching: find.byType(Divider));
      expect(
        tester.getCenter(divider).dy,
        inExclusiveRange(positions.elementAt(2), positions.last),
      );
      for (final heading in ['Solo', 'Team']) {
        expect(
          find.descendant(of: menu, matching: find.text(heading)),
          findsNothing,
        );
      }
      await tester.tap(find.text('New chat'));
      await tester.pumpAndSettle();
      expect(created, 1);
    });
  }

  testWidgets('app icon shortcuts name the Bestie and open each destination', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(402, 874);
    addTearDown(tester.view.reset);
    addTearDown(() => pendingHomeScreenShortcut.value = null);
    const channel = MethodChannel('buzz/home_screen_shortcuts');
    final published = <List<String>>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      if (call.method == 'setItems') {
        published.add([
          for (final item in call.arguments as List)
            '${(item as Map)['title']}',
        ]);
      }
      return null;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    Future<Object?> tap(String type) async {
      Object? reply;
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        channel.name,
        const StandardMethodCodec().encodeMethodCall(MethodCall('open', type)),
        (data) => reply = const StandardMethodCodec().decodeEnvelope(data!),
      );
      await tester.pumpAndSettle();
      return reply;
    }

    final bestie = 'b' * 64;
    final bestieUpdates = StreamController<String?>();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      await bestieUpdates.close();
    });
    // Until the Bestie read succeeds, the menu still offers New chat and
    // New DM.
    bestieUpdates.addError(StateError('Bestie read failed'));
    ValueNotifier<VoidCallback?>? chat;
    var homeBuilds = 0;
    var created = 0;
    final opened = <String>[];
    await tester.pumpWidget(
      await buildHome(
        bestieUpdates: bestieUpdates.stream,
        onOpenBestie: opened.add,
        onNewChatAction: (value) {
          chat = value;
          homeBuilds++;
        },
      ),
    );
    await tester.pumpAndSettle();
    expect(published, [
      ['New chat', 'New DM'],
    ]);
    bestieUpdates.add(bestie);
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    // A tap that launched the app waits for its destination to be ready.
    expect(await tap('new-chat'), 'handled');
    expect(created, 0);
    chat!.value = () => created++;
    ProviderScope.containerOf(tester.element(find.byType(HomePage)))
        .read(userCacheProvider.notifier)
        .put(UserProfile(pubkey: bestie, displayName: 'Pip'));
    await tester.pumpAndSettle();
    // iOS delivers the tap before the app is active again.
    expect(created, 0);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(created, 1);
    expect(published.last, ['New chat', 'New DM', 'Message Pip']);

    // A tap with another screen open returns to Home first.
    Navigator.of(
      tester.element(find.byType(HomePage)),
    ).push(MaterialPageRoute<void>(builder: (_) => const Text('Open sheet')));
    await tester.pumpAndSettle();
    await tap('message-bestie');
    expect(find.text('Open sheet'), findsNothing);
    expect(opened, [bestie]);
    await tap('new-chat');
    expect(created, 2);

    // With a New chat draft open, the tap leaves the draft and starts one.
    final startChat = chat!.value;
    Navigator.of(
      tester.element(find.byType(HomePage)),
    ).push(MaterialPageRoute<void>(builder: (_) => const Text('Draft')));
    chat!.value = null;
    await tester.pumpAndSettle();
    await tap('new-chat');
    expect(find.text('Draft'), findsNothing);
    expect(created, 2);
    chat!.value = startChat;
    await tester.pumpAndSettle();
    expect(created, 3);
    expect(pendingHomeScreenShortcut.value, isNull);

    // A New DM tap with a New DM picker already open replaces it, and the
    // replacement keeps receiving the native picker's callbacks.
    const dmBridge = MethodChannel('buzz/add_members_sheet');
    final dmStates = <Map<Object?, Object?>>[];
    final dmCalls = <String>[];
    String? nativeSession;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(dmBridge, (
      call,
    ) async {
      final args = Map<Object?, Object?>.from(call.arguments as Map);
      dmCalls.add('${call.method}:${args['session']}');
      if (call.method == 'present') {
        if (nativeSession != null) throw PlatformException(code: 'busy');
        nativeSession = args['session'] as String;
        dmStates.add(args);
      } else if (call.method == 'dismiss') {
        if (nativeSession == args['session']) nativeSession = null;
      } else if (call.method == 'update') {
        dmStates.add(args);
      }
      return null;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        dmBridge,
        null,
      ),
    );
    await tap('new-dm');
    expect(dmStates.last['title'], 'New DM');
    final firstSession = nativeSession;
    expect(firstSession, isNotNull);
    await tap('new-dm');
    expect(nativeSession, isNotNull, reason: dmCalls.join('\n'));
    expect(nativeSession, isNot(firstSession));
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      dmBridge.name,
      const StandardMethodCodec().encodeMethodCall(
        MethodCall('closed', {'session': nativeSession}),
      ),
      (_) {},
    );
    await tester.pumpAndSettle();
    expect(
      Navigator.of(tester.element(find.byType(HomePage))).canPop(),
      isFalse,
      reason: dmCalls.join(', '),
    );

    // Search uses a pane even on an ordinary phone. Drive the real search
    // result and channel page, then dispatch each shortcut through the bridge.
    Future<void> openSearchResult() async {
      tester
          .widget<MessagesNavigationBar>(find.byType(MessagesNavigationBar))
          .onSearch();
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '#');
      // Advance the production search debounce, then settle its results.
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('search-channel-row-channel')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ChannelDetailPage), findsOneWidget);
    }

    for (final shortcut in HomeScreenShortcut.values) {
      await openSearchResult();
      final beforeChat = created;
      final beforeBestie = opened.length;
      final beforeDm = dmStates.length;
      await tap(shortcut.type);
      expect(find.byType(ChannelDetailPage), findsNothing);
      expect(find.byType(SearchPage), findsNothing);
      expect(pendingHomeScreenShortcut.value, isNull);
      switch (shortcut) {
        case HomeScreenShortcut.newChat:
          expect(created, beforeChat + 1);
        case HomeScreenShortcut.messageBestie:
          expect(opened, hasLength(beforeBestie + 1));
          expect(opened.last, bestie);
        case HomeScreenShortcut.newDm:
          expect(dmStates.length, greaterThan(beforeDm));
          expect(nativeSession, isNotNull);
          await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
            dmBridge.name,
            const StandardMethodCodec().encodeMethodCall(
              MethodCall('closed', {'session': nativeSession}),
            ),
            (_) {},
          );
          await tester.pumpAndSettle();
      }
    }

    // A real page veto, including one under another nested page, must not be
    // mistaken for the pane's navigation-only Back interception.
    await openSearchResult();
    final nested = Navigator.of(tester.element(find.byType(ChannelDetailPage)));
    nested.push(
      MaterialPageRoute<void>(
        builder: (_) => const ProfileEditPage(startInPhotoEditor: true),
      ),
    );
    await tester.pumpAndSettle();
    nested.push(
      MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('Above editor')),
      ),
    );
    await tester.pumpAndSettle();
    final beforeVeto = opened.length;
    await tap('message-bestie');
    expect(find.text('Above editor'), findsNothing);
    expect(
      find.byKey(const ValueKey('profile-avatar-editor-page')),
      findsOneWidget,
    );
    expect(opened, hasLength(beforeVeto));
    expect(pendingHomeScreenShortcut.value, isNull);
    await nested.maybePop();
    await tester.pumpAndSettle();
    expect(find.byType(ProfileEditPage), findsNothing);
    await tap('message-bestie');
    expect(find.byType(ChannelDetailPage), findsNothing);
    expect(find.byType(SearchPage), findsNothing);
    expect(opened, hasLength(beforeVeto + 1));
    final completedOpens = List<String>.of(opened);

    // Shortcut state rebuilds only its own leaf, never Home.
    final builds = homeBuilds;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(homeBuilds, builds);

    // A tap waiting on an unavailable Bestie returns to Home once, never
    // closing screens opened while it waits.
    bestieUpdates.addError(StateError('Bestie sync stopped'));
    await tester.pumpAndSettle();
    await tap('message-bestie');
    Navigator.of(
      tester.element(find.byType(HomePage)),
    ).push(MaterialPageRoute<void>(builder: (_) => const Text('Opened later')));
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text('Opened later'), findsOneWidget);
    // Once the Bestie is back, the stale tap opens nothing, even after the
    // newer screen closes.
    bestieUpdates.add(bestie);
    await tester.pumpAndSettle();
    expect(find.text('Opened later'), findsOneWidget);
    Navigator.of(
      tester.element(find.byType(HomePage, skipOffstage: false)),
    ).pop();
    await tester.pumpAndSettle();
    expect(opened, completedOpens);
    expect(pendingHomeScreenShortcut.value, isNull);

    // Signing out drops a tap that is still waiting, so it can't run in the
    // next account's Home.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tap('new-chat');
    await tester.pumpWidget(const SizedBox());
    expect(pendingHomeScreenShortcut.value, isNull);
    expect(published.last, isEmpty);
    pendingHomeScreenShortcut.value = null;
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('$platform scrolled bell opens Activity', (tester) async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(await buildHome(longSolo: true));
      await tester.pumpAndSettle();
      final scroll = tester
          .widget<CustomScrollView>(find.byType(CustomScrollView).first)
          .controller!;
      final collapseHeight = tester
          .widget<FrostedAppBar>(find.byType(FrostedAppBar))
          .bottomHeight;
      final title = find.text('Messages');
      final expandedCenter = platform == TargetPlatform.android
          ? tester.getCenter(title)
          : Offset.zero;
      for (final fraction in [0.01, 0.25, 0.5, 0.75, 1.0]) {
        scroll.jumpTo(collapseHeight * fraction);
        await tester.pumpAndSettle();
        expect(
          find.byTooltip('Activity').hitTestable(),
          findsOneWidget,
          reason: 'Bell must remain tappable at collapse fraction $fraction',
        );
      }
      if (platform == TargetPlatform.android) {
        final compactCenter = tester.getCenter(title);
        expect(compactCenter.dx, closeTo(195, 1));
        expect(compactCenter.dy, lessThan(expandedCenter.dy));
        scroll.jumpTo(0);
        await tester.pumpAndSettle();
        expect(tester.getCenter(title), expandedCenter);
        scroll.jumpTo(collapseHeight);
        await tester.pumpAndSettle();
      }
      if (platform == TargetPlatform.iOS) {
        // Widget tests hit-test the platform view but cannot run UIKit's
        // button action. Exercise the callback that native taps dispatch.
        tester
            .widget<IosGlassNavigationButton>(
              find.byWidgetPredicate(
                (widget) =>
                    widget is IosGlassNavigationButton &&
                    widget.icon == IosGlassNavigationIcon.bell,
              ),
            )
            .onPressed!();
      } else {
        await tester.tap(find.byTooltip('Activity'));
      }
      await tester.pumpAndSettle();
      expect(find.byType(ActivityPage), findsOneWidget);
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('$platform bell follows unread inbox state', (tester) async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      for (final unread in [false, true, false]) {
        await tester.pumpWidget(await buildHome(inboxUnread: unread));
        await tester.pumpAndSettle();
        expect(
          tester.getCenter(find.byKey(const Key('home-inbox-dot'))) -
              tester.getTopLeft(find.byKey(const Key('home-inbox-badge'))),
          const Offset(17, 5),
        );
        final opacity = tester.widget<AnimatedOpacity>(
          find.ancestor(
            of: find.byKey(const Key('home-inbox-badge')),
            matching: find.byType(AnimatedOpacity),
          ),
        );
        expect(opacity.opacity, unread ? 1 : 0);
        expect(opacity.duration, const Duration(milliseconds: 150));
        expect(
          tester.getSize(find.byKey(const Key('home-inbox-badge'))),
          const Size.square(24),
        );
        expect(
          find.byTooltip(unread ? 'Activity, unread items' : 'Activity'),
          findsOneWidget,
        );
      }
      await tester.pumpWidget(
        await buildHome(inboxUnread: true, disableAnimations: true),
      );
      await tester.pump();
      expect(
        tester
            .widget<AnimatedOpacity>(
              find.ancestor(
                of: find.byKey(const Key('home-inbox-badge')),
                matching: find.byType(AnimatedOpacity),
              ),
            )
            .duration,
        Duration.zero,
      );
      debugDefaultTargetPlatformOverride = null;
    });
  }

  testWidgets(
    'iOS shows Messages above filters with the native creation menu',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      await tester.pumpWidget(await buildHome());
      await tester.pumpAndSettle();
      final bar = tester.widget<FrostedAppBar>(find.byType(FrostedAppBar));
      expect(bar.nativeTitle, 'Messages');
      expect(
        tester
            .widget<IosNavigationBar>(
              find.byWidgetPredicate(
                (w) => w is IosNavigationBar && w.title == 'Messages',
              ),
            )
            .externalExpandedTitle,
        isFalse,
      );
      expect(bar.nativeLargeTitle, isTrue);
      expect(
        find.byWidgetPredicate(
          (w) => w is IosNavigationBar && w.title == 'Messages',
        ),
        findsOneWidget,
      );
      expect(bar.nativeActions, isEmpty);
      expect(find.byTooltip('Messages options'), findsOneWidget);
      expect(
        tester
            .widget<IosMessageCreateButton>(
              find.byWidgetPredicate(
                (w) => w is IosMessageCreateButton && w.label == 'New',
              ),
            )
            .actions
            .map((a) => a.label),
        ['New chat', 'New channel', 'New DM', 'New workspace'],
      );
      final creationMenu = tester.widget<IosMessageCreateButton>(
        find.byWidgetPredicate(
          (w) => w is IosMessageCreateButton && w.label == 'New',
        ),
      );
      final search = find.byTooltip('Search');
      final shortcuts = [search, find.byType(DefaultAgentLauncher)];
      Iterable<double> shortcutOpacities() => shortcuts.map((shortcut) {
        final fade = find
            .ancestor(of: shortcut, matching: find.byType(FadeTransition))
            .first;
        return tester.widget<FadeTransition>(fade).opacity.value;
      });
      final initialX = tester.getCenter(search).dx;
      final initialWidth =
          (tester.getTopRight(search).dx - tester.getTopLeft(search).dx);
      creationMenu.onMenuVisibilityChanged!(true);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 90));
      expect(shortcutOpacities(), everyElement(inExclusiveRange(0, 1)));
      final midwayX = tester.getCenter(search).dx;
      expect(midwayX, greaterThan(initialX + 50));
      expect(midwayX, lessThan(initialX + 100));
      await tester.pumpAndSettle();
      expect(tester.getCenter(search).dx, closeTo(initialX + 100, .01));
      expect(
        (tester.getTopRight(search).dx - tester.getTopLeft(search).dx),
        closeTo(initialWidth * .9, .01),
      );
      expect(shortcutOpacities(), [0.0, 0.0]);
      expect(search.hitTestable(), findsNothing);
      creationMenu.onMenuVisibilityChanged!(false);
      await tester.pumpAndSettle();
      expect(tester.getCenter(search).dx, closeTo(initialX, .01));
      expect(
        (tester.getTopRight(search).dx - tester.getTopLeft(search).dx),
        closeTo(initialWidth, .01),
      );
      expect(shortcutOpacities(), [1.0, 1.0]);
      expect(search.hitTestable(), findsOneWidget);
      final dispatcher = tester.platformDispatcher;
      dispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(reduceMotion: true);
      addTearDown(dispatcher.clearAccessibilityFeaturesTestValue);
      expect(MediaQuery.disableAnimationsOf(tester.element(search)), isFalse);
      for (final open in [true, false]) {
        creationMenu.onMenuVisibilityChanged!(open);
        await tester.pump();
        expect(shortcutOpacities(), everyElement(open ? 0.0 : 1.0));
        expect(
          tester.getCenter(search).dx,
          closeTo(initialX + (open ? 100 : 0), .01),
        );
      }
      final inbox = find.byWidgetPredicate(
        (w) => w is IosGlassNavigationButton && w.semanticLabel == 'Activity',
      );
      expect(inbox, findsOneWidget);
      expect(find.text('Activity'), findsNothing);
      final inboxButton = tester.widget<IosGlassNavigationButton>(inbox);
      expect(inboxButton.icon, IosGlassNavigationIcon.bell);

      expect(tester.getSize(inbox), const Size(44, 44));
      final communityTrigger = find.byWidgetPredicate(
        (w) =>
            w is IosMessageCreateButton &&
            w.accessibilityLabel == 'Community menu',
      );
      expect(
        tester.getRect(inbox).right,
        lessThan(tester.getRect(communityTrigger).left),
      );
      inboxButton.onPressed!();
      await tester.pumpAndSettle();
      expect(find.byType(ActivityPage), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (w) => w is IosGlassNavigationButton && w.semanticLabel == 'Activity',
          skipOffstage: false,
        ),
        findsOneWidget,
      );
      Navigator.of(tester.element(find.byType(ActivityPage))).pop();
      await tester.pumpAndSettle();
      final communityMenu = tester.widget<IosMessageCreateButton>(
        find.byWidgetPredicate(
          (w) =>
              w is IosMessageCreateButton &&
              w.accessibilityLabel == 'Community menu',
        ),
      );
      communityMenu.actions.last.onPressed!();
      await tester.pump();
      expect(
        find.descendant(
          of: find.byType(IosMessageCreateButton, skipOffstage: false),
          matching: find.byType(UiKitView, skipOffstage: false),
        ),
        findsNothing,
      );
      await tester.pumpAndSettle();
      Navigator.of(tester.element(find.text('Your profile destination'))).pop();
      await tester.pump();
      expect(
        find.descendant(
          of: find.byType(IosMessageCreateButton, skipOffstage: false),
          matching: find.byType(UiKitView, skipOffstage: false),
        ),
        findsNothing,
      );
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(IosMessageCreateButton),
          matching: find.byType(UiKitView),
        ),
        findsNWidgets(2),
      );
      communityMenu.actions.first.onPressed!();
      await tester.pump();
      // Finish the route entrance while the community inventory is loading.
      await tester.pump(const Duration(milliseconds: 150));
      expect(find.text('Switch Community'), findsOneWidget);
      final homeOpacity = find.byKey(
        const Key('home-community-surface-visibility'),
      );
      expect(tester.widget<Opacity>(homeOpacity).opacity, 0);
      Navigator.of(tester.element(find.text('Switch Community'))).pop();
      await tester.pumpAndSettle();
      expect(tester.widget<Opacity>(homeOpacity).opacity, 1);
      expect(
        find.byWidgetPredicate(
          (w) => w is IosNavigationBar && w.title == 'Messages',
        ),
        findsOneWidget,
      );
      // A sheet's dim barrier can't composite over the native header edge.
      final headerNativeView = find.descendant(
        of: find.byType(FrostedAppBar),
        matching: find.byType(IosNavigationBar),
      );
      expect(headerNativeView, findsOneWidget);
      const bridge = MethodChannel('buzz/channel_actions_sheet');
      final selection = Completer<String?>();
      final calls = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(bridge, (
        call,
      ) async {
        calls.add(call);
        return call.method == 'present' ? selection.future : null;
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          bridge,
          null,
        ),
      );
      await tester.longPress(find.text('General'));
      await tester.pumpAndSettle();
      expect(find.text('Mark unread'), findsOneWidget);
      expect(find.byType(BottomSheet), findsNothing);
      await tester.tapAt(const Offset(20, 20));
      await tester.pumpAndSettle();
      expect(find.text('Mark unread'), findsNothing);
      expect(headerNativeView, findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    },
  );
}

Widget _buildSettingsPage(BuildContext context) =>
    const Scaffold(body: Text('Your profile destination'));

class _Channels extends ChannelsNotifier {
  _Channels([this.channels, this.directory]);
  final Future<List<Channel>> Function()? directory;

  @override
  Future<void> ensureDirectoryLoaded() async {
    if (directory == null) return super.ensureDirectoryLoaded();
    final result = await directory!();
    if (ref.mounted) state = AsyncData(result);
  }

  final List<Channel>? channels;

  @override
  Future<List<Channel>> build() async =>
      channels ??
      [
        Channel(
          id: 'channel',
          name: 'General',
          description: '',
          createdBy: 'owner',
          createdAt: DateTime(2026),
          memberCount: 1,
          visibility: 'open',
          channelType: 'stream',
          isMember: true,
        ),
      ];
}

class _Lifecycle extends AppLifecycleNotifier {
  @override
  AppLifecycleState build() => AppLifecycleState.resumed;
}

class _HomeActivityRelay extends RelaySessionNotifier {
  _HomeActivityRelay(this.now);
  final DateTime now;
  final filters = <NostrFilter>[];

  @override
  SessionState build() =>
      const SessionState(status: SessionStatus.disconnected);

  @override
  Future<List<NostrEvent>> fetchHistory(
    NostrFilter filter, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final id = filter.tags['#d']?.singleOrNull;
    if (filter.kinds.singleOrNull != 39000 || id == null) return const [];
    return [
      NostrEvent(
        id: 'meta-$id',
        pubkey: 'owner',
        createdAt: now.millisecondsSinceEpoch ~/ 1000,
        kind: 39000,
        tags: [
          ['d', id],
          ['name', id == 'general' ? 'mesh-monetization' : 'Launch'],
        ],
        content: '',
        sig: 'sig',
      ),
    ];
  }

  @override
  Future<List<NostrEvent>> queryRelay(
    List<NostrFilter> requests, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final filter = requests.single;
    if (filter.since == null) return const [];
    filters.add(filter);
    expect(
      filter.tags['#h'],
      unorderedEquals(['general', 'launch', 'research']),
    );
    final root = 'a' * 64;
    NostrEvent message(
      String id,
      String channel, {
      int daysAgo = 0,
      int minutesAgo = 0,
      bool reply = false,
      String author = 'teammate',
    }) => NostrEvent(
      id: id,
      pubkey: author,
      createdAt:
          now
              .subtract(Duration(days: daysAgo, minutes: minutesAgo))
              .millisecondsSinceEpoch ~/
          1000,
      kind: EventKind.streamMessage,
      tags: [
        ['h', channel],
        if (reply) ['e', root, '', 'reply'],
      ],
      content: 'Planning the rollout',
      sig: 'sig',
    );
    return [
      message(root, 'general'),
      message('g2', 'general', reply: true),
      message('g3', 'general', reply: true),
      message('l1', 'launch', minutesAgo: 2),
      message('l2', 'launch', minutesAgo: 4, author: 'second-teammate'),
      message('l3', 'launch', daysAgo: 1),
      message('l4', 'launch', daysAgo: 1),
      message('r1', 'research'),
      message('p1', 'private'),
    ];
  }
}

class _HomeSearchRelay extends RelaySessionNotifier {
  final queries = <String>[];
  static const hit = NostrEvent(
    id: 'matching-message',
    pubkey: 'teammate',
    createdAt: 200,
    kind: 9,
    tags: [],
    content: 'The roadmap review is on Thursday.',
    sig: 'sig',
  );

  @override
  SessionState build() =>
      const SessionState(status: SessionStatus.disconnected);

  @override
  Future<List<NostrEvent>> fetchHistory(
    NostrFilter filter, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final query = filter.search;
    if (query == null) return const [];
    queries.add(query);
    return const [hit];
  }
}

class _HomeProfile extends ProfileNotifier {
  _HomeProfile(this.viewer);

  final String viewer;

  @override
  Future<UserProfile?> build() async =>
      UserProfile(pubkey: viewer, displayName: 'Sample Buzz Profile');
}

class _HomeBestieActions implements ChannelActions {
  _HomeBestieActions(this.viewer);

  static const channelId = '11111111-1111-4111-8111-111111111111';
  final String viewer;
  final requested = <String>[];

  @override
  Future<Channel> openDm({
    required List<String> pubkeys,
    bool waitForChannelList = true,
    bool includeHistory = false,
  }) async {
    requested.addAll(pubkeys);
    return Channel(
      id: channelId,
      name: 'Bestie',
      channelType: 'dm',
      visibility: 'private',
      description: '',
      createdBy: pubkeys.single,
      createdAt: DateTime(2026),
      memberCount: 2,
      participantPubkeys: [viewer, ...pubkeys],
      isMember: true,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _VoiceRelayConfig extends RelayConfigNotifier {
  _VoiceRelayConfig(this.nsec);
  final String nsec;
  @override
  RelayConfig build() =>
      RelayConfig(baseUrl: 'https://relay.example', nsec: nsec);
}

class _HomeBestieRelay extends RelaySessionNotifier {
  static final _secret = '0' * 63 + '1';
  static final _other = '0' * 63 + '2';
  final bestie = derivePublicKeyHex(_secret);
  final sent = <NostrEvent>[];
  bool unsubscribed = false;
  late void Function(NostrEvent) _receive;
  late void Function(NostrEvent) phone;
  @override
  Future<List<NostrEvent>> queryRelay(
    List<NostrFilter> requests, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final filter = requests.single;
    if (filter.since == null || filter.tags['#h']?.length != 3) return const [];
    return [
      for (final (index, count) in [(1, 32), (2, 20), (3, 5)])
        for (var i = 0; i < count; i++)
          NostrEvent(
            id: '$index-$i',
            pubkey: 'participant',
            createdAt: filter.since!,
            kind: EventKind.streamMessage,
            tags: [
              ['h', '22222222-2222-4222-8222-22222222222$index'],
            ],
            content: 'Only counts should leave the phone.',
            sig: 'sig',
          ),
    ];
  }

  @override
  SessionState build() =>
      const SessionState(status: SessionStatus.disconnected);

  @override
  Future<void Function()> subscribeWithStatus(
    NostrFilter filter,
    void Function(NostrEvent) onEvent, {
    void Function(String message)? onClosed,
    required void Function(RelaySubscriptionStatus status) onStatusChanged,
    bool resumeSince = true,
  }) async {
    if (filter.authors?.contains(bestie) != true) return () {};
    if (filter.kinds.contains(EventKind.agentObserverFrame)) {
      phone = onEvent;
      return () {};
    }
    expect(filter.tags['#h'], [_HomeBestieActions.channelId]);
    _receive = onEvent;
    return () => unsubscribed = true;
  }

  @override
  Future<List<NostrEvent>> fetchHistory(
    NostrFilter filter, {
    Duration timeout = const Duration(seconds: 8),
  }) async => const [];

  @override
  Future<NostrEvent> publish(
    NostrEvent event, {
    Duration timeout = const Duration(seconds: 8),
    Future<bool> Function()? mayPublish,
  }) async {
    if (await mayPublish?.call() != true) {
      throw StateError('Voice turn ended before publish');
    }
    sent.add(event);
    return event;
  }

  void receive(
    String text, {
    String? parentId,
    bool agent = true,
    int? createdAt,
    String? addressedTo,
    String? authorSecret,
  }) {
    _receive(
      NostrEvent.fromJson(
        signNostrEvent(
          kind: EventKind.streamMessage,
          content: text,
          secretKey: authorSecret ?? (agent ? _secret : _other),
          createdAt: createdAt,
          tags: [
            const ['h', _HomeBestieActions.channelId],
            if (addressedTo != null) ['p', addressedTo],
            if (parentId != null) ...[
              ['e', parentId, '', 'reply'],
              const ['broadcast', '1'],
            ],
          ],
        ).toMap(),
      ),
    );
  }
}

class _HomeActivity extends ActivityNotifier {
  @override
  Future<HomeFeedResponse> build() async => HomeFeedResponse(
    mentions: const [
      FeedItem(
        id: 'new-mention',
        kind: 9,
        pubkey: 'teammate',
        content: 'The rollout checklist is ready for review.',
        createdAt: 200,
        channelId: 'channel',
        channelName: 'General',
        tags: [],
        category: 'mention',
      ),
      FeedItem(
        id: 'old-mention',
        kind: 9,
        pubkey: 'teammate',
        content: 'The old checklist is done.',
        createdAt: 100,
        channelId: 'channel',
        channelName: 'General',
        tags: [],
        category: 'mention',
      ),
    ],
    needsAction: const [],
    activity: const [],
    agentActivity: const [],
  );
}

class _HomeReadState extends ReadStateNotifier {
  _HomeReadState([this.readThrough = 150]);

  final int readThrough;

  @override
  ReadStateState build() => ReadStateState(
    isReady: true,
    pubkey: 'viewer',
    contexts: {'channel': readThrough},
    version: 0,
  );
}

class _HomeRecorder implements VoiceNoteRecorder {
  final amplitude = StreamController<double>.broadcast(sync: true);

  @override
  Stream<double> get levels => amplitude.stream;

  @override
  Future<void> start() async {}

  @override
  Future<VoiceNoteRecording> stop() async => VoiceNoteRecording(
    file: XFile('/nonexistent-home-command.m4a'),
    duration: const Duration(seconds: 2),
    waveform: const [],
  );

  @override
  Future<void> cancel() async {}

  @override
  Future<void> dispose() async => unawaited(amplitude.close());
}

class _HomeSpeech implements DeviceTranscription {
  _HomeSpeech({this.preparation});

  final Completer<void>? preparation;
  final result = Completer<String>();

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<void> prepare() async => await preparation?.future;

  @override
  Future<String> transcribe(String path) => result.future;

  @override
  Future<void> cancel() async {}
}
