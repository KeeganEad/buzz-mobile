import 'dart:async';
import 'dart:convert';
import 'package:buzz/shared/crypto/nip44.dart';
import 'dart:ui' as ui;

import 'package:buzz/diagnostic_screens.dart';

import 'package:buzz/features/agents/agents_page.dart';
import 'package:buzz/features/profile/user_profile_sheet.dart';
import 'package:buzz/shared/agents/owned_agent_directory.dart';
import 'package:buzz/features/channels/me/me_section.dart';
import 'package:buzz/features/activity/activity_page.dart';
import 'package:buzz/features/activity/activity_provider.dart';
import 'package:buzz/shared/activity/feed_item.dart';
import 'package:buzz/features/activity/inbox_unread_provider.dart';
import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channel_detail_page.dart';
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

part 'voice_home_bestie_cases.dart';
part 'voice_home_interaction_cases.dart';
part 'voice_home_commands_cases.dart';

TestWidgetsFlutterBinding get binding => TestWidgetsFlutterBinding.instance;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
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

  _bestieCases();
  _interactionCases();
  _commandsCases();
}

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
  tester
      .widget<MessagesNavigationBar>(find.byType(MessagesNavigationBar))
      .selectTab(MobileTab.messages);
  await tester.pumpAndSettle();
  await tester.tap(find.byTooltip('Community menu'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Voice Home'));
  await tester.pumpAndSettle();
  expect(find.byType(HomeLauncher), findsOneWidget);
}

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

Future<void> _pauseAfterSpeech(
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
  binding.defaultBinaryMessenger.setMockMethodCallHandler(voice, (call) async {
    if (call.method != 'speak') return null;
    spoken.add(call.arguments as String);
    return true;
  });
  addTearDown(
    () => binding.defaultBinaryMessenger.setMockMethodCallHandler(voice, null),
  );
  return spoken;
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
