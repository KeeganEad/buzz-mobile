import 'dart:async';

import 'package:buzz/hosted_app_gate.dart';
import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channel_link_navigation.dart';
import 'package:buzz/features/channels/channel_detail_page.dart';
import 'package:buzz/features/channels/channel_messages_provider.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/features/channels/deep_link_dispatcher.dart';
import 'package:buzz/features/channels/thread_detail_page.dart';
import 'package:buzz/features/forum/forum_thread_page.dart';
import 'package:buzz/features/channels/thread_replies_provider.dart';
import 'package:buzz/features/invites/invite_join_provider.dart';
import 'package:buzz/shared/auth/auth.dart';
import 'package:buzz/shared/channels/channel_list_snapshot.dart';
import 'package:buzz/shared/deeplink/deep_link.dart';
import 'package:buzz/shared/deeplink/pending_deep_link_provider.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/theme/theme_provider.dart';
import 'package:buzz/shared/widgets/adaptive_conversation_pane.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/fake_relay.dart';
import '../../helpers/widget_helpers.dart';
import '../../shared/community/community_storage_test.dart';

part 'deep_link_dispatcher_test/open_chat_links.dart';

void main() {
  for (final outcome in ['handled', 'declined', 'failed']) {
    testWidgets('hosted handler drains queued links after $outcome setup', (
      tester,
    ) async {
      final BuzzDeepLink first = outcome == 'declined'
          ? const AddCommunityDeepLink(
              relayUrl: 'wss://one.communities.buzz.xyz',
              name: 'One',
            )
          : const InviteDeepLink(
              relayUrl: 'wss://one.communities.buzz.xyz',
              code: 'same',
            );
      final duplicate = outcome == 'declined'
          ? first
          : InviteDeepLink(
              relayUrl: 'wss://one.communities.buzz.xyz',
              code: 'same',
            );
      const second = InviteDeepLink(
        relayUrl: 'wss://two.communities.buzz.xyz',
        code: 'invite',
      );
      final pending = _QueuedPendingDeepLinkNotifier([
        first,
        duplicate,
        second,
      ]);
      final handled = <BuzzDeepLink>[];
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            pendingDeepLinkProvider.overrideWith(() => pending),
            inviteKeyGeneratorProvider.overrideWithValue(
              () => throw StateError('must not generate'),
            ),
          ],
          child: MaterialApp(
            home: DeepLinkDispatcher(
              dispatchMessageLinks: false,
              onboardingHandler: (_, link) async {
                handled.add(link);
                if (link == first) {
                  if (outcome == 'declined') return false;
                  if (outcome == 'failed') throw StateError('setup failed');
                }
                return true;
              },
              child: const Scaffold(body: SizedBox()),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(handled, [first, duplicate, second]);
      expect(pending.consumeCalls, 3);
    });
  }
  testWidgets('queues deep links in arrival order until acknowledged', (
    tester,
  ) async {
    final controller = StreamController<Uri>();
    PendingDeepLinkNotifier.debugUriStreamOverride = controller.stream;
    addTearDown(() async {
      PendingDeepLinkNotifier.debugUriStreamOverride = null;
      await controller.close();
    });
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container.read(pendingDeepLinkProvider);

    const channelId = '580ca78b-9dae-46f3-8854-bd671853ba32';
    final firstId = 'aa' * 32;
    final secondId = 'bb' * 32;
    controller
      ..add(Uri.parse('buzz://message?channel=$channelId&id=$firstId'))
      ..add(Uri.parse('buzz://message?channel=$channelId&id=$secondId'));
    await tester.pump();

    expect(
      container.read(pendingDeepLinkProvider),
      MessageDeepLink(channelId: channelId, messageId: firstId),
    );
    container.read(pendingDeepLinkProvider.notifier).consume();
    expect(
      container.read(pendingDeepLinkProvider),
      MessageDeepLink(channelId: channelId, messageId: secondId),
    );
    container.read(pendingDeepLinkProvider.notifier).consume();
    expect(container.read(pendingDeepLinkProvider), isNull);
  });

  testWidgets('drops a missing channel and dispatches the next queued link', (
    tester,
  ) async {
    const missing = ChannelDeepLink(channelId: 'missing-channel');
    const next = ChannelDeepLink(channelId: 'channel-1');
    final pending = _QueuedPendingDeepLinkNotifier([missing, next]);
    final session = _MetadataRelaySession(const []);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          pendingDeepLinkProvider.overrideWith(() => pending),
          relaySessionProvider.overrideWith(() => session),
          channelsProvider.overrideWith(
            () => _FakeChannelsNotifier(Future.value([_channel])),
          ),
        ],
        child: MaterialApp(
          home: DeepLinkDispatcher(
            destinationBuilder: (channel, link) =>
                _CapturedDestination(channel: channel, link: link),
            child: const Scaffold(body: SizedBox()),
          ),
        ),
      ),
    );

    await tester.pumpAndSettle();

    expect(pending.consumeCalls, 2);
    final destination = tester.widget<_CapturedDestination>(
      find.byType(_CapturedDestination),
    );
    expect(destination.channel.id, 'channel-1');
    expect(destination.link, same(next));
  });

  testWidgets('opens two unlisted links in arrival order', (tester) async {
    const slow = ChannelDeepLink(channelId: 'unjoined-channel');
    const next = ChannelDeepLink(channelId: 'next-channel');
    final pending = _QueuedPendingDeepLinkNotifier([slow, next]);
    final gate = Completer<void>();
    final session = _MetadataRelaySession([
      _channelMeta('unjoined-channel', 'agents', 'open'),
      _channelMeta('next-channel', 'next', 'open'),
    ], gate: gate);
    final opened = <BuzzDeepLink>[];

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          pendingDeepLinkProvider.overrideWith(() => pending),
          relaySessionProvider.overrideWith(() => session),
          channelsProvider.overrideWith(
            () => _FakeChannelsNotifier(Future.value([_channel])),
          ),
        ],
        child: MaterialApp(
          home: DeepLinkDispatcher(
            destinationBuilder: (channel, link) {
              opened.add(link);
              return _CapturedDestination(channel: channel, link: link);
            },
            child: const Scaffold(body: SizedBox()),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump();

    gate.complete();
    await tester.pumpAndSettle();

    expect(opened, [slow, next]);
  });

  for (final id in ['first', 'second']) {
    testWidgets('incoming $id follows an active in-app lookup', (tester) async {
      final pending = _QueuedPendingDeepLinkNotifier([
        ChannelDeepLink(channelId: id),
      ]);
      final gate = Completer<void>();
      final session = _MetadataRelaySession([
        _channelMeta('first', 'one', 'open'),
        _channelMeta('second', 'two', 'open'),
      ], gate: gate);
      final enabled = ValueNotifier(false);
      addTearDown(enabled.dispose);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            pendingDeepLinkProvider.overrideWith(() => pending),
            relaySessionProvider.overrideWith(() => session),
            channelsProvider.overrideWith(
              () => _FakeChannelsNotifier(Future.value([])),
            ),
          ],
          child: MaterialApp(
            home: ValueListenableBuilder(
              valueListenable: enabled,
              builder: (_, ready, _) => DeepLinkDispatcher(
                dispatchMessageLinks: ready,
                destinationBuilder: (channel, _) =>
                    Text('opened ${channel.id}'),
                child: const Scaffold(),
              ),
            ),
          ),
        ),
      );
      final first = resolveChannelToOpen(
        tester.element(find.byType(DeepLinkDispatcher)),
        'first',
      );
      enabled.value = true;
      await tester.pump();
      await tester.pump();
      expect(pending.consumeCalls, 0);
      gate.complete();
      await tester.pumpAndSettle();
      expect((await first)?.id, 'first');
      expect(find.text('opened $id'), findsOneWidget);
    });
  }

  testWidgets('opens DMs started since the channel list was saved', (
    tester,
  ) async {
    // A friend starts a DM while the app is closed, and its notification
    // launches the app. The saved channel list predates the DM.
    const general = '11111111-1111-4111-8111-111111111111';
    const firstDm = '44444444-4444-4444-8444-444444444444';
    const secondDm = '55555555-5555-4555-8555-555555555555';
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final relay = FakeRelay();
    var version = 0;
    List<NostrEvent> joined(String id, String name, String type) => [
      relay.sign(
        kind: 39002,
        createdAt: 1700000000 + ++version,
        tags: [
          ['d', id],
          ['p', relay.pubkey],
        ],
      ),
      relay.sign(
        kind: 39000,
        createdAt: 1700000000 + ++version,
        tags: [
          ['d', id],
          ['name', name],
          ['t', type],
          if (type == 'dm') ['private'] else ['public'],
        ],
      ),
    ];
    final storage = ChannelListSnapshotStorage(prefs);
    await storage.write(
      storage.capture(relay.pubkey, 'https://relay.test'),
      ChannelListSnapshot(
        channels: [
          Channel(
            id: general,
            name: 'general',
            channelType: 'stream',
            visibility: 'open',
            description: '',
            createdBy: relay.pubkey,
            createdAt: DateTime(2026),
            memberCount: 1,
            isMember: true,
          ).toJson(),
        ],
        hiddenDmIds: const {},
      ),
    );
    relay.seed([
      ...joined(general, 'general', 'stream'),
      ...joined(firstDm, 'friend', 'dm'),
    ]);
    final links = StreamController<Uri>();
    PendingDeepLinkNotifier.debugUriStreamOverride = links.stream;
    addTearDown(() async {
      PendingDeepLinkNotifier.debugUriStreamOverride = null;
      await links.close();
    });
    final auth = relay.holdAuth();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          ...relay.overrides,
          savedPrefsProvider.overrideWithValue(prefs),
        ],
        child: MaterialApp(
          home: DeepLinkDispatcher(
            destinationBuilder: (channel, link) =>
                _CapturedDestination(channel: channel, link: link),
            child: const Scaffold(body: SizedBox()),
          ),
        ),
      ),
    );
    links.add(Uri.parse('buzz://channel/$firstDm'));
    await tester.pump();
    auth.complete();
    await tester.pumpAndSettle();

    String opened() => tester
        .widget<_CapturedDestination>(find.byType(_CapturedDestination).last)
        .channel
        .id;
    expect(opened(), firstDm);
    expect(find.text('Could not open the conversation'), findsNothing);

    // While the app is open, another friend starts a DM. Its notification
    // arrives before any list change notice does.
    relay.seed(joined(secondDm, 'other friend', 'dm'));
    links.add(Uri.parse('buzz://message?channel=$secondDm&id=${'c' * 64}'));
    await tester.pumpAndSettle();

    expect(opened(), secondDm);
    expect(find.text('Conversation not found here'), findsNothing);
  });

  for (final visibility in ['open', 'private']) {
    testWidgets('resolves an unlisted $visibility channel from the relay', (
      tester,
    ) async {
      const link = MessageDeepLink(
        channelId: 'unjoined-channel',
        messageId: 'message-2',
        threadRootId: 'message-1',
      );
      final pending = _RecordingPendingDeepLinkNotifier(link);
      final session = _MetadataRelaySession([
        _channelMeta('unjoined-channel', 'agents', visibility, createdAt: 1),
        _channelMeta('unjoined-channel', 'agents-renamed', visibility),
      ]);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            pendingDeepLinkProvider.overrideWith(() => pending),
            relaySessionProvider.overrideWith(() => session),
            channelsProvider.overrideWith(
              () => _FakeChannelsNotifier(Future.value([_channel])),
            ),
          ],
          child: MaterialApp(
            home: DeepLinkDispatcher(
              destinationBuilder: (channel, link) =>
                  _CapturedDestination(channel: channel, link: link),
              child: const Scaffold(body: SizedBox()),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(session.filters, hasLength(1));
      expect(session.filters.single.kinds, [39000]);
      expect(session.filters.single.tags['#d'], ['unjoined-channel']);
      expect(pending.consumeCalls, 1);
      if (visibility == 'private') {
        expect(find.byType(_CapturedDestination), findsNothing);
        expect(find.text('Conversation not found here'), findsOneWidget);
        return;
      }
      final destination = tester.widget<_CapturedDestination>(
        find.byType(_CapturedDestination),
      );
      expect(destination.channel.id, 'unjoined-channel');
      expect(destination.channel.name, 'agents-renamed');
      expect(destination.channel.isMember, isFalse);
      expect(destination.link, same(link));
    });
  }

  testWidgets('opens a listed channel link while the session reconnects', (
    tester,
  ) async {
    const link = ChannelDeepLink(channelId: 'channel-1');
    final pending = _RecordingPendingDeepLinkNotifier(link);
    final session = _MetadataRelaySession(
      const [],
      initialStatus: SessionStatus.reconnecting,
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          pendingDeepLinkProvider.overrideWith(() => pending),
          relaySessionProvider.overrideWith(() => session),
          channelsProvider.overrideWith(
            () => _FakeChannelsNotifier(Future.value([_channel])),
          ),
        ],
        child: MaterialApp(
          home: DeepLinkDispatcher(
            destinationBuilder: (channel, link) =>
                _CapturedDestination(channel: channel, link: link),
            child: const Scaffold(body: SizedBox()),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(session.filters, isEmpty);
    final destination = tester.widget<_CapturedDestination>(
      find.byType(_CapturedDestination),
    );
    expect(destination.channel.id, 'channel-1');
    expect(pending.consumeCalls, 1);
  });

  testWidgets('dispatches a link that is already ready on mount', (
    tester,
  ) async {
    const link = MessageDeepLink(
      channelId: 'channel-1',
      messageId: 'message-2',
      threadRootId: 'message-1',
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          pendingDeepLinkProvider.overrideWith(
            () => _FakePendingDeepLinkNotifier(link),
          ),
          channelsProvider.overrideWith(
            () => _FakeChannelsNotifier(Future.value([_channel])),
          ),
        ],
        child: MaterialApp(
          home: DeepLinkDispatcher(
            destinationBuilder: (channel, link) =>
                _CapturedDestination(channel: channel, link: link),
            child: const Scaffold(body: SizedBox()),
          ),
        ),
      ),
    );

    await tester.pumpAndSettle();

    final destination = tester.widget<_CapturedDestination>(
      find.byType(_CapturedDestination),
    );
    final messageLink = destination.link as MessageDeepLink;
    expect(destination.channel.id, 'channel-1');
    expect(messageLink.messageId, 'message-2');
    expect(messageLink.threadRootId, 'message-1');
  });

  testWidgets('dispatches a channel-only link to the channel root', (
    tester,
  ) async {
    const link = ChannelDeepLink(channelId: 'channel-1');

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          pendingDeepLinkProvider.overrideWith(
            () => _FakePendingDeepLinkNotifier(link),
          ),
          channelsProvider.overrideWith(
            () => _FakeChannelsNotifier(Future.value([_channel])),
          ),
        ],
        child: MaterialApp(
          home: DeepLinkDispatcher(
            destinationBuilder: (channel, link) =>
                _CapturedDestination(channel: channel, link: link),
            child: const Scaffold(body: SizedBox()),
          ),
        ),
      ),
    );

    await tester.pumpAndSettle();

    final destination = tester.widget<_CapturedDestination>(
      find.byType(_CapturedDestination),
    );
    expect(destination.channel.id, 'channel-1');
    expect(destination.link, same(link));
  });

  testWidgets('repeated channel links leave one Back to the starting page', (
    tester,
  ) async {
    final (open, navigator) = await _pumpChannelLinks(tester);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(DeepLinkDispatcher)),
    );
    for (var i = 0; i < 5; i++) {
      open(_channelLink);
    }
    await tester.pumpAndSettle();
    expect(find.byType(ChannelDetailPage), findsOneWidget);

    open(_channelLink);
    await tester.pumpAndSettle();
    navigator.pop();
    await tester.pumpAndSettle();
    expect(find.text('Start'), findsOneWidget);
    expect(container.read(pendingDeepLinkProvider), isNull);
  });

  testWidgets('reuses the active conversation pane and keeps a hidden pane', (
    tester,
  ) async {
    final active = ValueNotifier(true);
    final pane = ConversationPaneController();
    addTearDown(active.dispose);
    addTearDown(pane.dispose);
    final (open, navigator) = await _pumpChannelLinks(
      tester,
      home: (channel) => ValueListenableBuilder<bool>(
        valueListenable: active,
        builder: (context, shown, child) => ConversationPaneScope(
          controller: pane,
          active: shown,
          child: Offstage(offstage: !shown, child: child),
        ),
        child: Navigator(
          onGenerateRoute: (_) => MaterialPageRoute<void>(
            builder: (_) => ChannelDetailPage(channel: channel),
          ),
        ),
      ),
    );
    final panePage = tester.element(find.byType(ChannelDetailPage));

    open(_channelLink);
    await tester.pumpAndSettle();
    expect(navigator.canPop(), isFalse);
    expect(tester.element(find.byType(ChannelDetailPage)), same(panePage));

    active.value = false;
    await tester.pumpAndSettle();
    open(_channelLink);
    await tester.pumpAndSettle();
    expect(navigator.canPop(), isTrue);
    expect(
      tester.element(find.byType(ChannelDetailPage)),
      isNot(same(panePage)),
    );

    navigator.pop();
    await tester.pumpAndSettle();
    active.value = true;
    await tester.pumpAndSettle();
    expect(tester.element(find.byType(ChannelDetailPage)), same(panePage));
  });

  testWidgets(
    'message and thread links focus their targets in an open chat',
    _openChatLinks,
    variant: TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );

  testWidgets('a link opens over a thread that took over its chat', (
    tester,
  ) async {
    final (open, navigator) = await _pumpChannelLinks(tester);
    open('$_messageLink&id=$_replyId&thread=$_rootId');
    await tester.pumpAndSettle();
    expect(find.byType(ThreadDetailPage), findsOneWidget);
    final timeline = find.byKey(const ValueKey('channel-message-list'));
    expect(timeline, findsNothing);

    // Only the thread is on screen, so a later message in the chat gets its
    // own page rather than being handed to a timeline that is not mounted.
    open('$_messageLink&id=$_rootId');
    await tester.pumpAndSettle();
    expect(timeline, findsOneWidget);

    navigator.pop();
    await tester.pumpAndSettle();
    expect(find.byType(ThreadDetailPage), findsOneWidget);
  });

  testWidgets('a link to a buried chat opens over unsaved work', (
    tester,
  ) async {
    final (open, navigator) = await _pumpChannelLinks(tester);
    open(_channelLink);
    await tester.pumpAndSettle();
    final channelPage = tester.element(find.byType(ChannelDetailPage));
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => const PopScope(
            canPop: false,
            child: Scaffold(body: Text('Unsaved edit')),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    open(_channelLink);
    await tester.pumpAndSettle();
    expect(find.text('Unsaved edit'), findsNothing);
    expect(find.byType(ChannelDetailPage), findsOneWidget);
    expect(
      tester.element(find.byType(ChannelDetailPage)),
      isNot(same(channelPage)),
    );

    navigator.pop();
    await tester.pumpAndSettle();
    expect(find.text('Unsaved edit'), findsOneWidget);
  });

  testWidgets('a live post keeps a message link waiting on history', (
    tester,
  ) async {
    final relay = _TargetRelay();
    final (open, _) = await _pumpChannelLinks(tester, relay: relay);
    open(_channelLink);
    await tester.pumpAndSettle();
    final oldId = 'c' * 64;

    open('$_messageLink&id=$oldId');
    await tester.pumpAndSettle();
    expect(relay.requested, contains(oldId));
    _linkMessagesOf(tester).insert('live', 1400, 'Live post');
    await tester.pumpAndSettle();
    relay.deliver(oldId, 950, 'Older linked post');
    await tester.pumpAndSettle();

    expect(find.text('Older linked post').hitTestable(), findsOneWidget);
  });

  testWidgets('a message link right after a thread link keeps the thread', (
    tester,
  ) async {
    final (open, navigator) = await _pumpChannelLinks(tester);
    open(_channelLink);
    await tester.pumpAndSettle();

    open('$_messageLink&id=$_replyId&thread=$_rootId');
    open('$_messageLink&id=$_rootId');
    await tester.pumpAndSettle();
    expect(find.text('Post 0').hitTestable(), findsOneWidget);
    expect(find.byType(ThreadDetailPage), findsNothing);

    navigator.pop();
    await tester.pumpAndSettle();
    expect(find.byType(ThreadDetailPage), findsOneWidget);
  });

  testWidgets('a message link keeps a thread whose root is still loading', (
    tester,
  ) async {
    final relay = _TargetRelay();
    final (open, navigator) = await _pumpChannelLinks(tester, relay: relay);
    open(_channelLink);
    await tester.pumpAndSettle();
    final loadingRoot = 'd' * 64;

    open('$_messageLink&id=$loadingRoot&thread=$loadingRoot');
    await tester.pumpAndSettle();
    expect(relay.requested, contains(loadingRoot));
    open('$_messageLink&id=$_rootId');
    await tester.pumpAndSettle();
    expect(find.text('Post 0').hitTestable(), findsOneWidget);
    relay.deliver(loadingRoot, 940, 'Loading root');
    await tester.pumpAndSettle();

    navigator.pop();
    await tester.pumpAndSettle();
    expect(find.byType(ThreadDetailPage), findsOneWidget);
  });

  testWidgets('a message link keeps the thread a link opened the chat for', (
    tester,
  ) async {
    final relay = _TargetRelay();
    final (open, navigator) = await _pumpChannelLinks(tester, relay: relay);
    final loadingRoot = 'd' * 64;
    open('$_messageLink&id=$loadingRoot&thread=$loadingRoot');
    await tester.pumpAndSettle();
    expect(relay.requested, contains(loadingRoot));

    open('$_messageLink&id=$_rootId');
    await tester.pumpAndSettle();
    expect(find.text('Post 0').hitTestable(), findsOneWidget);
    relay.deliver(loadingRoot, 940, 'Loading root');
    await tester.pumpAndSettle();

    navigator.pop();
    await tester.pumpAndSettle();
    expect(find.byType(ThreadDetailPage), findsOneWidget);
  });

  testWidgets('a thread root that never arrives does not hold later links', (
    tester,
  ) async {
    final relay = _TargetRelay();
    final (open, navigator) = await _pumpChannelLinks(tester, relay: relay);
    final missingRoot = 'e' * 64;
    open('$_messageLink&id=$missingRoot&thread=$missingRoot');
    await tester.pumpAndSettle();

    open('$_messageLink&id=$_rootId');
    await tester.pumpAndSettle();
    expect(find.text('Post 0').hitTestable(), findsOneWidget);

    navigator.pop();
    await tester.pumpAndSettle();
    expect(find.byType(ChannelDetailPage), findsOneWidget);
    expect(find.byType(ThreadDetailPage), findsNothing);
  });

  testWidgets('a channel link opens a forum over a reply opened from Home', (
    tester,
  ) async {
    final (open, navigator) = await _pumpChannelLinks(
      tester,
      channelType: 'forum',
    );
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => ChannelDetailPage(
            channel: _linkedForum,
            focusComposer: true,
            initialThreadRootId: _rootId,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(ForumThreadPage), findsOneWidget);

    open(_channelLink);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(find.byType(ForumThreadPage), findsNothing);
    expect(
      find.byType(ChannelDetailPage, skipOffstage: false),
      findsNWidgets(2),
    );
  });

  testWidgets('switches to the notification community before dispatch', (
    tester,
  ) async {
    final storage = CommunityStorage(secure: FakeSecureStorage());
    await storage.save(_firstCommunity);
    await storage.save(_notificationCommunity);
    await storage.saveActiveId(_firstCommunity.id);
    const link = MessageDeepLink(
      communityId: 'community-2',
      channelId: 'channel-1',
      messageId: 'message-2',
    );

    final container = ProviderContainer(
      overrides: [
        communityStorageProvider.overrideWithValue(storage),
        communitySnapshotWriterProvider.overrideWithValue((_) async {}),
        pendingDeepLinkProvider.overrideWith(
          () => _FakePendingDeepLinkNotifier(link),
        ),
        channelsProvider.overrideWith(
          () => _FakeChannelsNotifier(Future.value([_channel])),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: DeepLinkDispatcher(
            destinationBuilder: (channel, link) =>
                _CapturedDestination(channel: channel, link: link),
            child: const Scaffold(body: SizedBox()),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(await storage.loadActiveId(), _notificationCommunity.id);
    final destination = tester.widget<_CapturedDestination>(
      find.byType(_CapturedDestination),
    );
    expect(destination.link, link);
  });

  for (final (link, error) in const <(BuzzDeepLink, String)>[
    (
      InviteDeepLink(relayUrl: 'wss://relay.example.com', code: 'invite-code'),
      'Couldn’t open invite. Reopen the link.',
    ),
    (
      MessageDeepLink(
        communityId: 'community-2',
        channelId: 'channel-1',
        messageId: 'message-2',
      ),
      'Couldn’t open community',
    ),
  ]) {
    testWidgets('failed ${link.runtimeType} preparation releases later links', (
      tester,
    ) async {
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          communityStorageProvider.overrideWithValue(
            _ThrowingCommunityStorage(),
          ),
          pendingDeepLinkProvider.overrideWith(
            () => _FakePendingDeepLinkNotifier(link),
          ),
          channelsProvider.overrideWith(
            () => _FakeChannelsNotifier(Future.value([_linkedForum])),
          ),
        ],
      );
      addTearDown(container.dispose);
      final pending = container.read(pendingDeepLinkProvider.notifier);
      pending.open(Uri.parse(_channelLink));
      final opened = <BuzzDeepLink>[];
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: DeepLinkDispatcher(
              destinationBuilder: (channel, link) {
                opened.add(link);
                return _CapturedDestination(channel: channel, link: link);
              },
              child: const Scaffold(body: SizedBox()),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(container.read(pendingDeepLinkProvider), isNull);
      expect(container.read(inviteJoinProvider).status, InviteJoinStatus.idle);
      expect(find.text(error, skipOffstage: false), findsOneWidget);
      expect(opened, [const ChannelDeepLink(channelId: _linkedChannelId)]);
      pending.open(Uri.parse(_channelLink));
      await tester.pumpAndSettle();
      expect(opened, hasLength(2));
    });
  }

  testWidgets('prepares an invite once while listeners re-enter', (
    tester,
  ) async {
    const link = InviteDeepLink(
      relayUrl: 'wss://relay.example.com',
      code: 'invite-code',
    );
    final storage = _CountingCommunityStorage();
    final pending = _RecordingPendingDeepLinkNotifier(link);
    final container = ProviderContainer(
      overrides: [
        communityStorageProvider.overrideWithValue(storage),
        pendingDeepLinkProvider.overrideWith(() => pending),
        channelsProvider.overrideWith(
          () => _FakeChannelsNotifier(Future.value([_channel])),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          home: DeepLinkDispatcher(child: Scaffold(body: SizedBox())),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(storage.loadCalls, 1);
    expect(pending.consumeCalls, 1);
    expect(find.text('Join this Buzz community?'), findsOneWidget);
  });

  testWidgets('opens retry setup after durable starter recovery fails', (
    tester,
  ) async {
    const link = InviteDeepLink(
      relayUrl: 'wss://relay.example.com',
      code: 'invite-code',
    );
    final container = ProviderContainer(
      overrides: [
        pendingDeepLinkProvider.overrideWith(
          () => _FakePendingDeepLinkNotifier(link),
        ),
        inviteJoinProvider.overrideWith(
          _FailedStarterRecoveryInviteJoinNotifier.new,
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          home: DeepLinkDispatcher(child: Scaffold(body: SizedBox())),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Finish setting up'), findsOneWidget);
    expect(find.text('Retry setup'), findsOneWidget);
    expect(find.text('Starter setup failed'), findsOneWidget);
  });

  testWidgets(
    'shows saved starter recovery progress, then opens welcome-everyone',
    (tester) async {
      const relayUrl = 'wss://relay.example.com';
      const welcomeId = 'welcome-everyone-id';
      final storage = CommunityStorage(secure: FakeSecureStorage());
      await storage.save(
        Community(
          id: 'incomplete-community',
          name: 'Relay',
          relayUrl: relayUrl,
          pubkey: 'pubkey',
          nsec: nostr.Keys.generate().nsec,
          addedAt: DateTime.utc(2026),
          starterSetupIncomplete: true,
        ),
      );
      final recovery = _DeferredInviteJoinRecovery();
      final container = ProviderContainer(
        overrides: [
          communityStorageProvider.overrideWithValue(storage),
          pendingDeepLinkProvider.overrideWith(
            () => _FakePendingDeepLinkNotifier(
              const InviteDeepLink(relayUrl: relayUrl, code: 'invite-code'),
            ),
          ),
          inviteJoinRecoveryProvider.overrideWithValue((_) => recovery),
          channelsProvider.overrideWith(
            () =>
                _FakeChannelsNotifier(Future.value([_welcomeEveryoneChannel])),
          ),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: DeepLinkDispatcher(
              destinationBuilder: (channel, link) =>
                  _CapturedDestination(channel: channel, link: link),
              child: const Scaffold(body: SizedBox()),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(recovery.started.isCompleted, isTrue);

      expect(find.text('Finish setting up'), findsOneWidget);
      expect(find.text('Finishing setup…'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(
              find.widgetWithText(FilledButton, 'Finishing setup…'),
            )
            .onPressed,
        isNull,
      );

      recovery.complete(welcomeId);
      await tester.pumpAndSettle();

      expect(find.text('Continue to #welcome-everyone'), findsOneWidget);
      await tester.tap(find.text('Continue to #welcome-everyone'));
      await tester.pumpAndSettle();
      final destination = tester.widget<_CapturedDestination>(
        find.byType(_CapturedDestination),
      );
      expect(destination.link, const ChannelDeepLink(channelId: welcomeId));
    },
  );

  testWidgets('renders setup-specific recovery failures after membership', (
    tester,
  ) async {
    const relayUrl = 'wss://relay.example.com';
    final storage = CommunityStorage(secure: FakeSecureStorage());
    await storage.save(
      Community(
        id: 'incomplete-community',
        name: 'Relay',
        relayUrl: relayUrl,
        pubkey: 'pubkey',
        nsec: nostr.Keys.generate().nsec,
        addedAt: DateTime.utc(2026),
        starterSetupIncomplete: true,
      ),
    );
    final recovery = _DeferredInviteJoinRecovery();
    final container = ProviderContainer(
      overrides: [
        communityStorageProvider.overrideWithValue(storage),
        pendingDeepLinkProvider.overrideWith(
          () => _FakePendingDeepLinkNotifier(
            const InviteDeepLink(relayUrl: relayUrl, code: 'invite-code'),
          ),
        ),
        inviteJoinRecoveryProvider.overrideWithValue((_) => recovery),
        channelsProvider.overrideWith(
          () => _FakeChannelsNotifier(Future.value(const [])),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          home: DeepLinkDispatcher(child: Scaffold(body: SizedBox())),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(recovery.started.isCompleted, isTrue);

    recovery.completeError(Exception('relay did not respond'));
    await tester.pumpAndSettle();

    expect(
      find.text(
        'Starter channels could not be set up. Retry setup to try again.',
      ),
      findsOneWidget,
    );
    expect(find.text('Retry setup'), findsOneWidget);
    expect(find.textContaining('Could not join this community'), findsNothing);
  });

  testWidgets('waits for an invite modal before preparing the next invite', (
    tester,
  ) async {
    const first = InviteDeepLink(
      relayUrl: 'wss://relay.example.com',
      code: 'invite-one',
    );
    const second = InviteDeepLink(
      relayUrl: 'wss://relay.example.com',
      code: 'invite-two',
    );
    final pending = _QueuedPendingDeepLinkNotifier([first, second]);
    final container = ProviderContainer(
      overrides: [
        communityStorageProvider.overrideWithValue(
          CommunityStorage(secure: FakeSecureStorage()),
        ),
        pendingDeepLinkProvider.overrideWith(() => pending),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          home: DeepLinkDispatcher(child: Scaffold(body: SizedBox())),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(pending.consumeCalls, 1);
    expect(pending.current, same(second));
    expect(container.read(inviteJoinProvider).invite, same(first));
    expect(find.text('Join this Buzz community?'), findsOneWidget);

    await tester.tap(find.widgetWithText(OutlinedButton, 'Cancel'));
    await tester.pumpAndSettle();

    expect(pending.consumeCalls, 2);
    expect(pending.current, isNull);
    expect(container.read(inviteJoinProvider).invite, same(second));
    expect(find.text('Join this Buzz community?'), findsOneWidget);
  });

  testWidgets('dispatches a queued channel after preparing an invite', (
    tester,
  ) async {
    const invite = InviteDeepLink(
      relayUrl: 'wss://relay.example.com',
      code: 'invite-code',
    );
    const channelLink = ChannelDeepLink(channelId: 'channel-1');
    final pending = _QueuedPendingDeepLinkNotifier([invite, channelLink]);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          communityStorageProvider.overrideWithValue(
            CommunityStorage(secure: FakeSecureStorage()),
          ),
          pendingDeepLinkProvider.overrideWith(() => pending),
          channelsProvider.overrideWith(
            () => _FakeChannelsNotifier(Future.value([_channel])),
          ),
        ],
        child: MaterialApp(
          home: DeepLinkDispatcher(
            destinationBuilder: (channel, link) =>
                _CapturedDestination(channel: channel, link: link),
            child: const Scaffold(body: SizedBox()),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(pending.consumeCalls, 1);
    expect(pending.current, same(channelLink));
    expect(find.text('Join this Buzz community?'), findsOneWidget);
    expect(find.byType(_CapturedDestination), findsNothing);

    await tester.tap(find.widgetWithText(OutlinedButton, 'Cancel'));
    await tester.pumpAndSettle();

    expect(pending.consumeCalls, 2);
    expect(pending.current, isNull);
    final destination = tester.widget<_CapturedDestination>(
      find.byType(_CapturedDestination),
    );
    expect(destination.link, same(channelLink));
  });

  testWidgets(
    'dispatches invite before auth while leaving message links parked',
    (tester) async {
      final inviteStorage = CommunityStorage(secure: FakeSecureStorage());
      final inviteContainer = ProviderContainer(
        overrides: [
          communityStorageProvider.overrideWithValue(inviteStorage),
          pendingDeepLinkProvider.overrideWith(
            () => _FakePendingDeepLinkNotifier(
              const InviteDeepLink(
                relayUrl: 'wss://relay.example.com',
                code: 'invite-code',
              ),
            ),
          ),
        ],
      );
      addTearDown(inviteContainer.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: inviteContainer,
          child: const MaterialApp(
            home: DeepLinkDispatcher(
              dispatchMessageLinks: false,
              child: Scaffold(body: Text('Pairing')),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Join this Buzz community?'), findsOneWidget);
      expect(inviteContainer.read(pendingDeepLinkProvider), isNull);

      final active = Completer<Community?>();
      final signedIn = ValueNotifier(false);
      addTearDown(signedIn.dispose);
      final pending = _RecordingPendingDeepLinkNotifier(
        const MessageDeepLink(channelId: 'channel-1', messageId: 'message-1'),
      );
      final session = _MetadataRelaySession(const []);
      await tester.pumpWidget(
        WidgetHelpers.testable(
          overrides: [
            communityStorageProvider.overrideWithValue(inviteStorage),
            activeCommunityProvider.overrideWith((_) => active.future),
            pendingDeepLinkProvider.overrideWith(() => pending),
            channelsProvider.overrideWith(
              () => _FakeChannelsNotifier(Future.value([])),
            ),
            relaySessionProvider.overrideWith(() => session),
          ],
          child: ValueListenableBuilder(
            valueListenable: signedIn,
            builder: (_, authenticated, _) => HostedAppGate(
              authenticated: authenticated,
              child: const Text('Pairing'),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(pending.consumeCalls, 0);
      signedIn.value = true;
      await tester.pump();
      await tester.pump();
      expect(pending.consumeCalls, 0);
      active.complete(_firstCommunity);
      await tester.pumpAndSettle();
      expect(pending.consumeCalls, 1);
      expect(session.filters, hasLength(1));
      expect(find.text('Conversation not found here'), findsOneWidget);
    },
  );

  testWidgets('continues a successful invite into welcome-everyone', (
    tester,
  ) async {
    const invite = InviteDeepLink(
      relayUrl: 'wss://relay.example.com',
      code: 'invite-code',
    );
    final container = ProviderContainer(
      overrides: [
        pendingDeepLinkProvider.overrideWith(
          () => _FakePendingDeepLinkNotifier(invite),
        ),
        channelsProvider.overrideWith(
          () => _FakeChannelsNotifier(Future.value([_welcomeEveryoneChannel])),
        ),
        inviteJoinProvider.overrideWith(_SuccessfulInviteJoinNotifier.new),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: DeepLinkDispatcher(
            destinationBuilder: (channel, link) =>
                _CapturedDestination(channel: channel, link: link),
            child: const Scaffold(body: SizedBox()),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(FilledButton, 'Join'));
    await tester.pumpAndSettle();
    expect(find.text('Continue to #welcome-everyone'), findsOneWidget);

    await tester.tap(find.text('Continue to #welcome-everyone'));
    await tester.pumpAndSettle();

    final destination = tester.widget<_CapturedDestination>(
      find.byType(_CapturedDestination),
    );
    expect(destination.channel.id, 'welcome-everyone-id');
    expect(
      destination.link,
      const ChannelDeepLink(channelId: 'welcome-everyone-id'),
    );
  });
}

final _channel = Channel(
  id: 'channel-1',
  name: 'general',
  channelType: 'stream',
  visibility: 'open',
  description: 'General discussion',
  createdBy: 'creator',
  createdAt: DateTime(2026),
  memberCount: 2,
  isMember: true,
);

const _linkedChannelId = '6cc97ab0-e26a-4c16-ad06-3829c93055ee';
const _channelLink = 'buzz://channel/$_linkedChannelId';
const _messageLink = 'buzz://message?channel=$_linkedChannelId';
final _rootId = 'a' * 64;
final _replyId = 'b' * 64;

final _linkedForum = Channel(
  id: _linkedChannelId,
  name: 'linked',
  channelType: 'forum',
  visibility: 'open',
  description: 'Example conversation',
  createdBy: 'creator',
  createdAt: DateTime(2026),
  memberCount: 2,
  isMember: true,
);

Future<(void Function(String), NavigatorState)> _pumpChannelLinks(
  WidgetTester tester, {
  Widget Function(Channel)? home,
  _TargetRelay? relay,
  String channelType = 'stream',
}) async {
  final incoming = StreamController<Uri>.broadcast();
  PendingDeepLinkNotifier.debugUriStreamOverride = incoming.stream;
  addTearDown(() {
    PendingDeepLinkNotifier.debugUriStreamOverride = null;
    unawaited(incoming.close());
  });
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final channel = Channel(
    id: _linkedChannelId,
    name: 'linked',
    channelType: channelType,
    visibility: 'open',
    description: 'Example conversation',
    createdBy: 'creator',
    createdAt: DateTime(2026),
    memberCount: 2,
    isMember: true,
  );
  final reply = NostrEvent(
    id: _replyId,
    pubkey: 'author',
    createdAt: 1100,
    kind: EventKind.streamMessage,
    tags: [
      ['e', _rootId, '', 'reply'],
    ],
    content: 'Linked reply',
    sig: 'sig',
  );
  await tester.pumpWidget(
    WidgetHelpers.testable(
      overrides: [
        savedPrefsProvider.overrideWithValue(prefs),
        if (relay != null) relaySessionProvider.overrideWith(() => relay),
        channelsProvider.overrideWith(
          () => _FakeChannelsNotifier(Future.value([channel])),
        ),
        channelMessagesProvider(channel.id).overrideWith(
          () => _LinkMessages([
            for (var i = 0; i < 30; i++)
              NostrEvent(
                id: i == 0 ? _rootId : 'post-$i',
                pubkey: 'author',
                createdAt: 1000 + i,
                kind: EventKind.streamMessage,
                tags: const [],
                content: 'Post $i',
                sig: 'sig',
              ),
            reply,
          ]),
        ),
        threadRepliesProvider(
          ThreadRepliesArgs(channelId: channel.id, rootId: _rootId),
        ).overrideWith((_) async => [reply]),
      ],
      child: DeepLinkDispatcher(
        child: Row(
          children: [
            const Text('Start'),
            if (home != null) Expanded(child: home(channel)),
          ],
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return (
    (link) => incoming.add(Uri.parse(link)),
    Navigator.of(tester.element(find.text('Start'))),
  );
}

class _LinkMessages extends ChannelMessagesNotifier {
  _LinkMessages(this.messages) : super(_linkedChannelId);

  final List<NostrEvent> messages;

  @override
  bool get hasLoadedMessages => true;

  @override
  bool get hasLoadedHistory => true;

  @override
  AsyncValue<List<NostrEvent>> build() => AsyncData(messages);

  /// A live post, as the channel subscription delivers it.
  void insert(String id, int createdAt, String content) {
    state = AsyncData(
      [
        ...state.requireValue,
        NostrEvent(
          id: id,
          pubkey: 'author',
          createdAt: createdAt,
          kind: EventKind.streamMessage,
          tags: const [],
          content: content,
          sig: 'sig',
        ),
      ]..sort((a, b) => a.createdAt.compareTo(b.createdAt)),
    );
  }
}

NostrEvent _linkedPost(String id, int createdAt, String content) => NostrEvent(
  id: id,
  pubkey: 'author',
  createdAt: createdAt,
  kind: EventKind.streamMessage,
  tags: const [
    ['h', _linkedChannelId],
  ],
  content: content,
  sig: 'sig',
);

/// A relay that answers each by-id read only when the test delivers it.
class _TargetRelay extends RelaySessionNotifier {
  final requested = <String>[];
  final _reads = <String, Completer<List<NostrEvent>>>{};

  @override
  SessionState build() =>
      const SessionState(status: SessionStatus.disconnected);

  @override
  Future<List<NostrEvent>> fetchHistory(
    NostrFilter filter, {
    Duration timeout = const Duration(seconds: 8),
  }) {
    final ids = filter.ids;
    if (ids == null || ids.isEmpty) return Future.value(const []);
    requested.addAll(ids);
    final read = Completer<List<NostrEvent>>();
    for (final id in ids) {
      _reads[id] = read;
    }
    return read.future;
  }

  void deliver(String id, int createdAt, String content) =>
      _reads.remove(id)!.complete([_linkedPost(id, createdAt, content)]);
}

_LinkMessages _linkMessagesOf(WidgetTester tester) =>
    ProviderScope.containerOf(
          tester.element(find.byType(ChannelDetailPage).first),
        ).read(channelMessagesProvider(_linkedChannelId).notifier)
        as _LinkMessages;

final _firstCommunity = Community(
  id: 'community-1',
  name: 'First',
  relayUrl: 'wss://first.example',
  addedAt: DateTime(2026),
);

final _notificationCommunity = Community(
  nsec: nostr.Keys.generate().nsec,
  id: 'community-2',
  name: 'Notification',
  relayUrl: 'wss://notification.example',
  addedAt: DateTime(2026),
);
final _welcomeEveryoneChannel = Channel(
  id: 'welcome-everyone-id',
  name: 'welcome-everyone',
  channelType: 'stream',
  visibility: 'open',
  description: 'Say hi',
  createdBy: 'creator',
  createdAt: DateTime(2026),
  memberCount: 1,
  isMember: true,
);

class _SuccessfulInviteJoinNotifier extends InviteJoinNotifier {
  @override
  InviteJoinState build() => const InviteJoinState();

  @override
  Future<void> prepare(InviteDeepLink invite) async {
    state = InviteJoinState(
      status: InviteJoinStatus.confirming,
      invite: invite,
      host: 'relay.example.com',
      communityName: 'Example',
    );
  }

  @override
  Future<void> confirmJoin() async {
    state = state.copyWith(
      status: InviteJoinStatus.success,
      focusChannelId: 'welcome-everyone-id',
    );
  }
}

class _FailedStarterRecoveryInviteJoinNotifier extends InviteJoinNotifier {
  @override
  InviteJoinState build() => const InviteJoinState();

  @override
  Future<void> prepare(InviteDeepLink invite) async {
    state = InviteJoinState(
      status: InviteJoinStatus.error,
      invite: invite,
      host: 'relay.example.com',
      communityName: 'Relay',
      errorMessage: 'Starter setup failed',
      isStarterSetupRecovery: true,
    );
  }
}

class _CountingCommunityStorage extends CommunityStorage {
  int loadCalls = 0;

  @override
  Future<List<Community>> loadAll() async {
    loadCalls++;
    return [];
  }
}

class _ThrowingCommunityStorage extends CommunityStorage {
  @override
  Future<List<Community>> loadAll() async {
    throw StateError('secure storage unavailable');
  }
}

class _QueuedPendingDeepLinkNotifier extends PendingDeepLinkNotifier {
  _QueuedPendingDeepLinkNotifier(List<BuzzDeepLink> links)
    : _links = List.of(links);

  final List<BuzzDeepLink> _links;
  int consumeCalls = 0;

  BuzzDeepLink? get _firstOrNull => _links.isEmpty ? null : _links.first;
  BuzzDeepLink? get current => _firstOrNull;

  @override
  BuzzDeepLink? build() => _firstOrNull;

  @override
  void consume() {
    consumeCalls++;
    _links.removeAt(0);
    state = _firstOrNull;
  }
}

class _RecordingPendingDeepLinkNotifier extends PendingDeepLinkNotifier {
  _RecordingPendingDeepLinkNotifier(this.link);

  final BuzzDeepLink link;
  int consumeCalls = 0;

  @override
  BuzzDeepLink? build() => link;

  @override
  void consume() {
    consumeCalls++;
    super.consume();
  }
}

class _FakePendingDeepLinkNotifier extends PendingDeepLinkNotifier {
  _FakePendingDeepLinkNotifier(this.link);

  final BuzzDeepLink link;

  @override
  BuzzDeepLink? build() => link;
}

NostrEvent _channelMeta(
  String id,
  String name,
  String visibility, {
  int createdAt = 2,
}) => NostrEvent(
  id: 'meta-$id-$createdAt',
  pubkey: 'relay',
  createdAt: createdAt,
  kind: 39000,
  tags: [
    ['d', id],
    ['name', name],
    ['t', 'stream'],
    [visibility == 'private' ? 'private' : 'public'],
  ],
  content: '',
  sig: 'sig',
);

/// Answers kind:39000 lookups with canned metadata and records each filter.
class _MetadataRelaySession extends RelaySessionNotifier {
  _MetadataRelaySession(
    this.metas, {
    this.gate,
    this.initialStatus = SessionStatus.connected,
  });

  final Completer<void>? gate;
  final List<NostrEvent> metas;
  final SessionStatus initialStatus;
  final filters = <NostrFilter>[];

  @override
  SessionState build() => SessionState(status: initialStatus);

  @override
  Future<List<NostrEvent>> queryRelay(
    List<NostrFilter> request, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final filter = request.first;
    filters.add(filter);
    await gate?.future;
    final ids = filter.tags['#d'] ?? const <String>[];
    return [
      for (final event in metas)
        if (ids.contains(event.getTagValue('d'))) event,
    ];
  }
}

class _FakeChannelsNotifier extends ChannelsNotifier {
  _FakeChannelsNotifier(this.channels);

  final Future<List<Channel>> channels;

  @override
  Future<List<Channel>> build() => channels;

  /// A membership re-read finds the loaded list.
  @override
  Future<List<Channel>> fetchFresh({
    bool fetchDirectory = false,
    bool fetchLastMessage = true,
  }) => channels;
}

class _DeferredInviteJoinRecovery implements InviteJoinRecovery {
  final Completer<String?> _result = Completer<String?>();
  final Completer<void> started = Completer<void>();

  @override
  Future<String?> ensureStarterChannels() {
    started.complete();
    return _result.future;
  }

  void complete(String? focusChannelId) => _result.complete(focusChannelId);

  void completeError(Object error) => _result.completeError(error);
}

class _CapturedDestination extends StatelessWidget {
  const _CapturedDestination({required this.channel, required this.link});

  final Channel channel;
  final BuzzDeepLink link;

  @override
  Widget build(BuildContext context) => const SizedBox();
}
