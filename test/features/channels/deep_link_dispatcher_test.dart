import 'dart:async';

import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channel_detail_page.dart';
import 'package:buzz/features/channels/channel_link_navigation.dart';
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
    final readsBefore = relay.queries.length;
    links.add(Uri.parse('buzz://message?channel=$secondDm&id=${'c' * 64}'));
    await tester.pumpAndSettle();

    expect(opened(), secondDm);
    // Opening it reads the new DM's latest message, not the listed channels'.
    // (Unread catch-up reads, which carry `since`, are a separate concern.)
    final latestRead = {
      for (final filters in relay.queries.skip(readsBefore))
        for (final filter in filters)
          if (filter['kinds'] case final List<dynamic> kinds
              when kinds.contains(EventKind.streamMessage) &&
                  !filter.containsKey('since'))
            ...?(filter['#h'] as List<dynamic>?),
    };
    expect(latestRead, {secondDm});
    expect(find.text('Conversation not found here'), findsNothing);
  });

  testWidgets('keeps a link to a private channel whose membership check '
      'failed until the retried list opens it', (tester) async {
    const target = '66666666-6666-4666-8666-666666666666';
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final relay = FakeRelay();
    final links = StreamController<Uri>();
    PendingDeepLinkNotifier.debugUriStreamOverride = links.stream;
    addTearDown(() async {
      PendingDeepLinkNotifier.debugUriStreamOverride = null;
      await links.close();
    });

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
    await tester.pumpAndSettle();

    // Since the list was read, a handoff names the viewer in a private
    // channel, and its notification arrives. Checking whether a newer list
    // replaced the handoff fails for the link's read and the first retry.
    bool newestRead(Map<String, dynamic> filter) =>
        filter.containsKey('#d') &&
        !filter.containsKey('#p') &&
        ((filter['kinds'] as List?)?.contains(39002) ?? false);
    relay
      ..seed([
        relay.sign(
          kind: 39002,
          author: nostr.Keys.generate(),
          createdAt: 1700000001,
          tags: [
            ['d', target],
            ['membership_authority', 'b' * 64],
            ['p', relay.pubkey, '', 'member'],
          ],
        ),
        relay.sign(
          kind: 39000,
          createdAt: 1700000002,
          tags: [
            ['d', target],
            ['name', 'secret'],
            ['t', 'stream'],
            ['private'],
          ],
        ),
      ])
      ..failQuery(newestRead)
      ..failQuery(newestRead);
    links.add(Uri.parse('buzz://channel/$target'));
    await tester.pumpAndSettle();

    expect(find.byType(_CapturedDestination), findsNothing);
    expect(find.text('Conversation not found here'), findsNothing);

    // The list read's retries check it, and the link opens with no new tap.
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    await tester.pumpAndSettle();

    final opened = tester.widget<_CapturedDestination>(
      find.byType(_CapturedDestination).last,
    );
    expect(opened.channel.id, target);
    expect(find.text('Conversation not found here'), findsNothing);
  });

  for (final joinedWithoutRow in [false, true]) {
    final what = joinedWithoutRow
        ? 'joined before its row can be read'
        : 'whose membership check failed';
    testWidgets('a tap on a channel $what offers a retry instead of reporting '
        'it gone or queueing it', (tester) async {
      const target = '77777777-7777-4777-8777-777777777777';
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final relay = FakeRelay();
      relay.seed([
        relay.sign(
          kind: 39002,
          author: nostr.Keys.generate(),
          createdAt: 1700000001,
          tags: [
            ['d', target],
            if (!joinedWithoutRow) ['membership_authority', 'b' * 64],
            ['p', relay.pubkey, '', 'member'],
          ],
        ),
        if (!joinedWithoutRow)
          relay.sign(
            kind: 39000,
            createdAt: 1700000002,
            tags: [
              ['d', target],
              ['name', 'secret'],
              ['t', 'stream'],
              ['private'],
            ],
          ),
      ]);
      if (!joinedWithoutRow) {
        relay.failQuery(
          (filter) =>
              filter.containsKey('#d') &&
              !filter.containsKey('#p') &&
              ((filter['kinds'] as List?)?.contains(39002) ?? false),
        );
      }
      final opened = <Channel?>[];
      late ProviderContainer container;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            ...relay.overrides,
            savedPrefsProvider.overrideWithValue(prefs),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: Consumer(
                builder: (context, ref, _) {
                  container = ProviderScope.containerOf(context);
                  ref.watch(channelsProvider);
                  return TextButton(
                    onPressed: () async => opened.add(
                      await resolveChannelToOpen(context, ref, target),
                    ),
                    child: const Text('link'),
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('link'));
      await tester.pumpAndSettle();

      expect(opened, [null]);
      expect(find.text('Conversation not found here'), findsNothing);
      expect(find.text('Could not open the conversation'), findsOneWidget);
      expect(container.read(pendingDeepLinkProvider), isNull);
    });
  }

  testWidgets('a link to a channel joined before its row can be read waits '
      'for the list read\'s own retry, then opens', (tester) async {
    const target = '99999999-9999-4999-8999-999999999999';
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final relay = FakeRelay();
    final links = StreamController<Uri>();
    PendingDeepLinkNotifier.debugUriStreamOverride = links.stream;
    addTearDown(() async {
      PendingDeepLinkNotifier.debugUriStreamOverride = null;
      await links.close();
    });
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
    await tester.pumpAndSettle();

    // The viewer was added; their member list is readable, the channel's
    // kind:39000 isn't yet.
    relay.seed([
      relay.sign(
        kind: 39002,
        author: nostr.Keys.generate(),
        createdAt: 1700000001,
        tags: [
          ['d', target],
          ['p', relay.pubkey, '', 'member'],
        ],
      ),
    ]);
    links.add(Uri.parse('buzz://channel/$target'));
    await tester.pumpAndSettle();
    expect(find.text('Opening conversation…'), findsOneWidget);
    expect(find.byType(_CapturedDestination), findsNothing);
    expect(find.text('Conversation not found here'), findsNothing);

    // The row becomes readable; nothing else happens but the list's backoff.
    relay.seed([
      relay.sign(
        kind: 39000,
        createdAt: 1700000002,
        tags: [
          ['d', target],
          ['name', 'secret'],
          ['t', 'stream'],
          ['private'],
        ],
      ),
    ]);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    await tester.pumpAndSettle();

    expect(
      tester
          .widget<_CapturedDestination>(find.byType(_CapturedDestination).last)
          .channel
          .id,
      target,
    );
    expect(find.text('Opening conversation…'), findsNothing);
  });

  Future<(FakeRelay, StreamController<Uri>, ProviderContainer)> pumpRelayApp(
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final relay = FakeRelay();
    final links = StreamController<Uri>();
    PendingDeepLinkNotifier.debugUriStreamOverride = links.stream;
    addTearDown(() async {
      PendingDeepLinkNotifier.debugUriStreamOverride = null;
      await links.close();
    });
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
    await tester.pumpAndSettle();
    final container = ProviderScope.containerOf(
      tester.element(find.byType(DeepLinkDispatcher)),
    );
    return (relay, links, container);
  }

  testWidgets('cancelling waits for a channel whose check keeps failing '
      'leaves none registered', (tester) async {
    const target = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
    final (relay, links, container) = await pumpRelayApp(tester);
    final notifier = container.read(channelsProvider.notifier);
    relay.seed([
      relay.sign(
        kind: 39002,
        author: nostr.Keys.generate(),
        createdAt: 1700000001,
        tags: [
          ['d', target],
          ['membership_authority', 'b' * 64],
          ['p', relay.pubkey, '', 'member'],
        ],
      ),
    ]);
    for (var i = 0; i < 40; i++) {
      relay.failQuery(
        (filter) =>
            filter.containsKey('#d') &&
            !filter.containsKey('#p') &&
            ((filter['kinds'] as List?)?.contains(39002) ?? false),
      );
    }

    for (var attempt = 0; attempt < 3; attempt++) {
      links.add(Uri.parse('buzz://channel/$target'));
      await tester.pumpAndSettle();
      expect(find.text('Opening conversation…'), findsOneWidget);
      expect(notifier.debugMembershipWaitCount, 1);

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.text('Opening conversation…'), findsNothing);
      expect(notifier.debugMembershipWaitCount, 0);
    }
  });

  testWidgets('a channel joined with no readable row gets one extra list '
      'read, then settles and retries no more', (tester) async {
    const target = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
    final (relay, _, container) = await pumpRelayApp(tester);
    final notifier = container.read(channelsProvider.notifier);
    relay.seed([
      relay.sign(
        kind: 39002,
        author: nostr.Keys.generate(),
        createdAt: 1700000001,
        tags: [
          ['d', target],
          ['p', relay.pubkey, '', 'member'],
        ],
      ),
    ]);
    int memberListReads() => relay.queries
        .expand((filters) => filters)
        .where(
          (f) =>
              f.containsKey('#p') &&
              !f.containsKey('until') &&
              ((f['kinds'] as List?)?.contains(39002) ?? false),
        )
        .length;

    await notifier.refresh();
    await tester.pumpAndSettle();
    expect(notifier.membershipOf(target), Membership.unconfirmed);
    final settled = notifier.settledMembership(target).future;
    final before = memberListReads();

    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    await tester.pumpAndSettle();
    expect(memberListReads(), before + 1, reason: 'exactly one retry');
    expect(await settled, Membership.joined);

    for (var i = 0; i < 600; i += 10) {
      await tester.pump(const Duration(seconds: 10));
    }
    expect(memberListReads(), before + 1, reason: 'no further retries');
  });

  testWidgets('a link to a channel joined whose row never arrives ends, after '
      'the one retry, in a retryable failure', (tester) async {
    const target = 'cccccccc-cccc-4ccc-8ccc-cccccccccccc';
    final (relay, links, _) = await pumpRelayApp(tester);
    relay.seed([
      relay.sign(
        kind: 39002,
        author: nostr.Keys.generate(),
        createdAt: 1700000001,
        tags: [
          ['d', target],
          ['p', relay.pubkey, '', 'member'],
        ],
      ),
    ]);
    links.add(Uri.parse('buzz://channel/$target'));
    await tester.pumpAndSettle();
    expect(find.text('Opening conversation…'), findsOneWidget);

    // Pump until the one retry answers; the failure shows for a few seconds.
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 500));
      if (find.text('Opening conversation…').evaluate().isEmpty) break;
    }
    await tester.pump();

    expect(find.text('Opening conversation…'), findsNothing);
    expect(find.text('Could not open the conversation'), findsOneWidget);
    expect(find.text('Conversation not found here'), findsNothing);
    expect(find.byType(_CapturedDestination), findsNothing);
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

  testWidgets('holds a link whose lookup ends while dispatch is off', (
    tester,
  ) async {
    const link = ChannelDeepLink(channelId: 'unjoined-channel');
    final pending = _RecordingPendingDeepLinkNotifier(link);
    final gate = Completer<void>();
    final session = _MetadataRelaySession([
      _channelMeta('unjoined-channel', 'agents', 'open'),
    ], gate: gate);
    final dispatch = ValueNotifier(true);
    addTearDown(dispatch.dispose);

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
          home: ValueListenableBuilder<bool>(
            valueListenable: dispatch,
            builder: (_, enabled, _) => DeepLinkDispatcher(
              dispatchMessageLinks: enabled,
              destinationBuilder: (channel, link) =>
                  _CapturedDestination(channel: channel, link: link),
              child: const Scaffold(body: SizedBox()),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(session.filters, hasLength(1));

    // Hosted setup appears while the lookup is still waiting on the relay.
    dispatch.value = false;
    await tester.pump();
    gate.complete();
    await tester.pumpAndSettle();

    expect(find.byType(_CapturedDestination), findsNothing);
    expect(pending.consumeCalls, 0);
    expect(find.text('Conversation not found here'), findsNothing);

    // Setup closes: the parked link opens without a new link or channel event.
    dispatch.value = true;
    await tester.pumpAndSettle();

    final destination = tester.widget<_CapturedDestination>(
      find.byType(_CapturedDestination),
    );
    expect(destination.channel.id, 'unjoined-channel');
    expect(destination.link, same(link));
    expect(pending.consumeCalls, 1);
  });

  testWidgets('parks an unlisted channel link until the session connects', (
    tester,
  ) async {
    const link = ChannelDeepLink(channelId: 'unjoined-channel');
    final pending = _RecordingPendingDeepLinkNotifier(link);
    final session = _MetadataRelaySession([
      _channelMeta('unjoined-channel', 'agents', 'open'),
    ], initialStatus: SessionStatus.reconnecting);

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

    // Cached channels are loaded, but no lookup goes to an unauthenticated
    // socket and the link stays parked.
    expect(session.filters, isEmpty);
    expect(pending.consumeCalls, 0);
    expect(find.byType(_CapturedDestination), findsNothing);
    expect(find.byType(SnackBar), findsNothing);

    session.setStatus(SessionStatus.connected);
    await tester.pumpAndSettle();

    expect(session.filters, hasLength(1));
    final destination = tester.widget<_CapturedDestination>(
      find.byType(_CapturedDestination),
    );
    expect(destination.channel.id, 'unjoined-channel');
    expect(destination.link, same(link));
    expect(pending.consumeCalls, 1);
  });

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

  for (final backBeforeLookupEnds in [false, true]) {
    testWidgets('retries a lookup cancelled by a session drop '
        '(back before it ends: $backBeforeLookupEnds)', (tester) async {
      const link = ChannelDeepLink(channelId: 'unjoined-channel');
      final pending = _RecordingPendingDeepLinkNotifier(link);
      final gate = Completer<void>();
      final session = _MetadataRelaySession([
        _channelMeta('unjoined-channel', 'agents', 'open'),
      ], gate: gate);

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
      await tester.pump();
      await tester.pump();
      expect(session.filters, hasLength(1));

      session.drop();
      if (backBeforeLookupEnds) {
        session.setStatus(SessionStatus.connected);
      } else {
        await tester.pumpAndSettle();
        expect(pending.consumeCalls, 0);
        expect(find.byType(_CapturedDestination), findsNothing);
        expect(find.byType(SnackBar), findsNothing);
        session.setStatus(SessionStatus.connected);
      }
      await tester.pump();
      gate.complete();
      await tester.pumpAndSettle();

      expect(session.filters, hasLength(2));
      expect(find.byType(SnackBar), findsNothing);
      final destination = tester.widget<_CapturedDestination>(
        find.byType(_CapturedDestination),
      );
      expect(destination.channel.id, 'unjoined-channel');
      expect(destination.link, same(link));
      expect(pending.consumeCalls, 1);
    });
  }

  testWidgets('dispatches a queued link after a slow lookup finishes', (
    tester,
  ) async {
    const slow = ChannelDeepLink(channelId: 'unjoined-channel');
    const next = ChannelDeepLink(channelId: 'channel-1');
    final pending = _QueuedPendingDeepLinkNotifier([slow, next]);
    final gate = Completer<void>();
    final session = _MetadataRelaySession([
      _channelMeta('unjoined-channel', 'agents', 'open'),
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
    expect(opened, isEmpty);
    expect(pending.consumeCalls, 0);

    gate.complete();
    await tester.pumpAndSettle();

    expect(opened, [slow, next]);
    expect(pending.consumeCalls, 2);
  });

  testWidgets('drops a lookup that ends after the dispatcher unmounts', (
    tester,
  ) async {
    const link = ChannelDeepLink(channelId: 'unjoined-channel');
    final pending = _RecordingPendingDeepLinkNotifier(link);
    final gate = Completer<void>();
    final session = _MetadataRelaySession([
      _channelMeta('unjoined-channel', 'agents', 'open'),
    ], gate: gate);
    final container = ProviderContainer(
      overrides: [
        pendingDeepLinkProvider.overrideWith(() => pending),
        relaySessionProvider.overrideWith(() => session),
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
    await tester.pump();
    await tester.pump();
    expect(session.filters, hasLength(1));

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: Text('Signed out'))),
      ),
    );
    gate.complete();
    await tester.pumpAndSettle();

    expect(find.byType(_CapturedDestination), findsNothing);
    expect(pending.consumeCalls, 0);
    expect(container.read(pendingDeepLinkProvider), same(link));
  });

  testWidgets('reports a failed relay lookup and drops the link', (
    tester,
  ) async {
    const link = ChannelDeepLink(channelId: 'unjoined-channel');
    final pending = _RecordingPendingDeepLinkNotifier(link);
    final session = _MetadataRelaySession(const [], fail: true);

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

    expect(pending.consumeCalls, 1);
    expect(find.byType(_CapturedDestination), findsNothing);
    expect(find.text('Could not open the conversation'), findsOneWidget);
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
            key: const ValueKey('before-community-switch'),
            destinationBuilder: (channel, link) =>
                _CapturedDestination(channel: channel, link: link),
            child: const Scaffold(body: SizedBox()),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(await storage.loadActiveId(), _notificationCommunity.id);
    expect(container.read(pendingDeepLinkProvider), link);

    // Production remounts the community-scoped app subtree after a switch.
    // The parked link is consumed by the replacement dispatcher.
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: DeepLinkDispatcher(
            key: const ValueKey('after-community-switch'),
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
    expect(destination.link, link);
  });

  testWidgets('retains invite and surfaces prepare failure', (tester) async {
    const link = InviteDeepLink(
      relayUrl: 'wss://relay.example.com',
      code: 'invite-code',
    );
    final container = ProviderContainer(
      overrides: [
        communityStorageProvider.overrideWithValue(_ThrowingCommunityStorage()),
        pendingDeepLinkProvider.overrideWith(
          () => _FakePendingDeepLinkNotifier(link),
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

    expect(container.read(pendingDeepLinkProvider), same(link));
    expect(container.read(inviteJoinProvider).status, InviteJoinStatus.idle);
    expect(find.text('Couldn’t open invite. Reopen the link.'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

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

      final messageContainer = ProviderContainer(
        overrides: [
          pendingDeepLinkProvider.overrideWith(
            () => _FakePendingDeepLinkNotifier(
              const MessageDeepLink(
                channelId: 'channel-1',
                messageId: 'message-1',
              ),
            ),
          ),
        ],
      );
      addTearDown(messageContainer.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: messageContainer,
          child: const MaterialApp(
            home: DeepLinkDispatcher(
              dispatchMessageLinks: false,
              child: Scaffold(body: Text('Pairing')),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(
        messageContainer.read(pendingDeepLinkProvider),
        isA<MessageDeepLink>(),
      );
      expect(find.text('Pairing'), findsOneWidget);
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
    this.fail = false,
    this.gate,
    this.initialStatus = SessionStatus.connected,
  });

  final List<NostrEvent> metas;
  final bool fail;

  /// When set, each lookup waits for it, so tests can act mid-lookup.
  final Completer<void>? gate;
  final SessionStatus initialStatus;
  final filters = <NostrFilter>[];
  final _running = <Completer<List<NostrEvent>>>[];

  @override
  SessionState build() => SessionState(status: initialStatus);

  void setStatus(SessionStatus status) => state = SessionState(status: status);

  /// A socket drop cancels every running lookup, then starts reconnecting.
  void drop() {
    for (final lookup in _running) {
      if (!lookup.isCompleted) lookup.completeError(Exception('Lost'));
    }
    _running.clear();
    setStatus(SessionStatus.reconnecting);
  }

  @override
  Future<List<NostrEvent>> fetchHistory(
    NostrFilter filter, {
    Duration timeout = const Duration(seconds: 8),
  }) {
    filters.add(filter);
    final lookup = Completer<List<NostrEvent>>();
    _running.add(lookup);
    Future<void> answer() async {
      if (gate case final gate?) await gate.future;
      if (lookup.isCompleted) return;
      if (fail) {
        lookup.completeError(StateError('relay unavailable'));
        return;
      }
      final ids = filter.tags['#d'] ?? const <String>[];
      lookup.complete([
        for (final event in metas)
          if (ids.contains(event.getTagValue('d'))) event,
      ]);
    }

    unawaited(answer());
    return lookup.future;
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
