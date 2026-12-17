import 'package:buzz/app.dart';
import 'package:buzz/features/activity/activity_page.dart';
import 'package:buzz/features/age_gate/age_signal_provider.dart';
import 'package:buzz/shared/auth/auth.dart';
import 'package:buzz/shared/theme/theme_provider.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'dart:async';
import 'package:clock/clock.dart';

import 'package:buzz/features/activity/activity_provider.dart';
import 'package:buzz/shared/activity/feed_item.dart';
import 'package:buzz/shared/agents/quiet_agent_messages.dart';
import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channel_management_provider.dart';
import 'package:buzz/features/channels/channel_mutes/channel_mutes_provider.dart';
import 'package:buzz/features/channels/channel_mutes/channel_mutes_storage.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/features/channels/thread_follows/thread_follows_provider.dart';
import 'package:buzz/shared/extensions/quiet_agent_scopes.dart';
import 'package:buzz/shared/mentions/agent_identity_provider.dart';
import 'package:buzz/shared/profile/user_cache_provider.dart';
import 'package:buzz/shared/profile/user_profile.dart';
import 'package:buzz/shared/read_state/read_state_provider.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz_extension_api/buzz_extension_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// Records subscriptions and DM history queries for Activity projection tests.
class _RecordingSessionNotifier extends RelaySessionNotifier {
  final List<List<String>> dmQueries = [];
  final List<int> queryFilterCounts = [];
  final List<NostrEvent> _history = [];
  final List<({NostrFilter filter, void Function(NostrEvent) onEvent})>
  _subscriptions = [];
  Completer<void>? mentionFetchGate;

  /// Holds each first-page [queryRelay] batch (no `until`), not the pages
  /// read past it.
  Completer<void>? batchGate;

  /// Holds each [queryRelay] page read past a window (with `until`), which
  /// then fails while [failPages] is set.
  Completer<void>? pageGate;
  bool failPages = false;

  /// Every filter [fetchHistory] was asked for, in order.
  final List<NostrFilter> histories = [];

  /// Every batch [queryRelay] was asked for, in order.
  final List<List<NostrFilter>> queries = [];

  /// Like a relay, a new subscription first delivers the stored events it
  /// matches from its `since` on.
  bool replayOnSubscribe = false;

  bool failNextMentionFetch = false;
  bool failNextQueryRelay = false;
  // Both history transports fail while set, as when the relay is unreachable.
  bool failHistory = false;

  /// Fails only DM (`#h`) reads, so a refresh loads everything else.
  bool failDmHistory = false;
  bool failDmPages = false;

  bool _failsDm(NostrFilter filter) =>
      filter.tags.containsKey('#h') &&
      (failDmHistory || (failDmPages && filter.until != null));
  int mentionFetchCount = 0;
  int activeMentionFetches = 0;
  int maxActiveMentionFetches = 0;
  Completer<void>? hiddenSubscribeGate;
  bool failNextHiddenSubscribe = false;
  int hiddenUnsubscribeCount = 0;
  // Per-batch gates keyed by hidden-subscribe call order (0-based), so a test
  // can park an individual batch's REQ while letting earlier ones settle.
  final Map<int, Completer<void>> hiddenSubscribeGatesByCall = {};
  int hiddenSubscribeCallCount = 0;

  @override
  SessionState build() => const SessionState(status: SessionStatus.connected);

  void setStatus(SessionState next) => state = next;

  @override
  Future<List<NostrEvent>> fetchHistory(
    NostrFilter filter, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    histories.add(filter);
    if (failHistory) throw StateError('relay unavailable');
    if (failPages && filter.until != null) {
      throw StateError('page read failed');
    }
    final h = filter.tags['#h'];
    if (_failsDm(filter)) throw StateError('DM read failed');
    if (h != null) dmQueries.add(h);
    final isMentionFetch =
        filter.tags.containsKey('#p') && filter.kinds.contains(40002);
    if (isMentionFetch) {
      mentionFetchCount += 1;
      activeMentionFetches += 1;
      if (activeMentionFetches > maxActiveMentionFetches) {
        maxActiveMentionFetches = activeMentionFetches;
      }
      try {
        final gate = mentionFetchGate;
        if (gate != null) await gate.future;
        if (failNextMentionFetch) {
          failNextMentionFetch = false;
          throw StateError('transient mention history failure');
        }
      } finally {
        activeMentionFetches -= 1;
      }
    }
    return _window(filter);
  }

  @override
  Future<List<NostrEvent>> queryRelay(
    List<NostrFilter> filters, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    queryFilterCounts.add(filters.length);
    queries.add(filters);
    final batch = batchGate;
    if (batch != null && filters.every((filter) => filter.until == null)) {
      await batch.future;
    }
    if (filters.any((filter) => filter.until != null)) {
      final page = pageGate;
      if (page != null) await page.future;
      if (failPages) throw StateError('page read failed');
    }
    if (failHistory) throw StateError('relay unavailable');
    if (filters.any(_failsDm)) {
      throw StateError('DM read failed');
    }
    if (failNextQueryRelay) {
      failNextQueryRelay = false;
      throw StateError('transient HTTP query failure');
    }
    for (final filter in filters) {
      final h = filter.tags['#h'];
      if (h != null) dmQueries.add(h);
    }
    final isMentionFetch = filters.any(
      (filter) => filter.tags.containsKey('#p') && filter.kinds.contains(40002),
    );
    if (isMentionFetch) {
      mentionFetchCount += 1;
      activeMentionFetches += 1;
      if (activeMentionFetches > maxActiveMentionFetches) {
        maxActiveMentionFetches = activeMentionFetches;
      }
      try {
        final gate = mentionFetchGate;
        if (gate != null) await gate.future;
        if (failNextMentionFetch) {
          failNextMentionFetch = false;
          throw StateError('transient mention history failure');
        }
      } finally {
        activeMentionFetches -= 1;
      }
    }
    // Like the production bridge: each filter's results, concatenated.
    return [for (final filter in filters) ..._window(filter)];
  }

  @override
  Future<void Function()> subscribe(
    NostrFilter filter,
    void Function(NostrEvent) onEvent, {
    void Function(String message)? onClosed,
  }) async {
    // A hidden-DM resurface subscription carries the full channel-message kind
    // set plus an `#h` tag; the visible-DM sub uses only kind 9. Batching and
    // teardown assertions look only at the hidden-DM subscriptions.
    final isHidden =
        filter.tags.containsKey('#h') &&
        filter.kinds.length == EventKind.channelMessageEventKinds.length;
    if (isHidden) {
      final callIndex = hiddenSubscribeCallCount++;
      final perCallGate = hiddenSubscribeGatesByCall[callIndex];
      if (perCallGate != null) await perCallGate.future;
      final gate = hiddenSubscribeGate;
      if (gate != null) await gate.future;
      if (failNextHiddenSubscribe) {
        failNextHiddenSubscribe = false;
        throw StateError('relay rejected hidden-DM subscription');
      }
    }
    final subscription = (filter: filter, onEvent: onEvent);
    _subscriptions.add(subscription);
    final since = filter.since;
    if (replayOnSubscribe && since != null) {
      for (final event in List.of(_history)) {
        if (event.createdAt >= since && _matches(filter, event)) {
          onEvent(event);
        }
      }
    }
    return () {
      if (isHidden) hiddenUnsubscribeCount += 1;
      _subscriptions.remove(subscription);
    };
  }

  /// The `#h` value lists of every registered hidden-DM subscription, in order.
  List<List<String>> get hiddenDmSubscriptionBatches => [
    for (final subscription in _subscriptions)
      if (subscription.filter.tags.containsKey('#h') &&
          subscription.filter.kinds.length ==
              EventKind.channelMessageEventKinds.length)
        subscription.filter.tags['#h']!,
  ];

  /// The `#h` value lists of every registered visible-DM subscription (kind 9
  /// only), in order.
  List<List<String>> get visibleDmSubscriptionBatches => [
    for (final subscription in _subscriptions)
      if (subscription.filter.tags.containsKey('#h') &&
          subscription.filter.kinds.length == 1 &&
          subscription.filter.kinds.single == 9)
        subscription.filter.tags['#h']!,
  ];

  void emit(NostrEvent event) {
    _history.add(event);
    for (final subscription in List.of(_subscriptions)) {
      if (_matches(subscription.filter, event)) {
        subscription.onEvent(event);
      }
    }
  }

  void seed(NostrEvent event) => _history.add(event);

  /// The relay stops returning [id], as after an approval is acted on.
  void unseed(String id) => _history.removeWhere((event) => event.id == id);

  /// The newest [NostrFilter.limit] matches, as a relay returns them.
  List<NostrEvent> _window(NostrFilter filter) =>
      (_history.where((event) => _matches(filter, event)).toList()
            ..sort((a, b) {
              final time = b.createdAt.compareTo(a.createdAt);
              return time != 0 ? time : a.id.compareTo(b.id);
            }))
          .take(filter.limit)
          .toList();

  bool _matches(NostrFilter filter, NostrEvent event) {
    if (!filter.kinds.contains(event.kind)) return false;
    final until = filter.until;
    if (until != null && event.createdAt > until) return false;
    final beforeId = filter.extensions['before_id'] as String?;
    if (beforeId != null &&
        event.createdAt == until &&
        event.id.compareTo(beforeId) <= 0) {
      return false;
    }
    // Like the relay, a workflow message's owner attribution matches no
    // `#p`.
    final workflow = event.tags.any(
      (tag) => tag.length == 2 && tag[0] == 'buzz:workflow' && tag[1] == 'true',
    );
    for (final entry in filter.tags.entries) {
      final tagName = entry.key.startsWith('#')
          ? entry.key.substring(1)
          : entry.key;
      final matchesTag = event.tags.any(
        (tag) =>
            tag.length > 1 &&
            tag[0] == tagName &&
            !(workflow &&
                tagName == 'p' &&
                tag.length > 3 &&
                tag[3] == 'owner') &&
            entry.value.contains(tag[1]),
      );
      if (!matchesTag) return false;
    }
    return true;
  }
}

/// Channels provider that starts loading and resolves on demand, modelling a
/// cold start where the channel list arrives after Activity's first fetch.
class _LateChannelsNotifier extends ChannelsNotifier {
  final Completer<List<Channel>> _completer = Completer<List<Channel>>();

  @override
  Future<List<Channel>> build() => _completer.future;

  void resolve(List<Channel> channels) => _completer.complete(channels);
}

class _FixedRelayConfigNotifier extends RelayConfigNotifier {
  @override
  RelayConfig build() =>
      const RelayConfig(baseUrl: 'https://relay.example', nsec: null);
}

const _hexMe =
    '1111111111111111111111111111111111111111111111111111111111111111';
const _hexAlice =
    '2222222222222222222222222222222222222222222222222222222222222222';

Channel _dmChannel(String id) => Channel(
  id: id,
  name: 'dm',
  channelType: 'dm',
  visibility: 'private',
  description: '',
  createdBy: 'x',
  createdAt: DateTime(2025),
  memberCount: 2,
  isMember: true,
);

NostrEvent _mentionEvent(String id, int createdAt) => NostrEvent(
  id: id,
  pubkey: 'other_pk',
  createdAt: createdAt,
  kind: 40002,
  tags: const [
    ['p', 'me_pk'],
    ['h', 'channel-1'],
  ],
  content: 'Hello from the live relay',
  sig: '',
);

Future<void> _waitFor(bool Function() predicate) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    if (predicate()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('Condition was not reached before timeout');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('refetches and includes DMs when channels resolve after first '
      'fetch (cold start)', () async {
    final session = _RecordingSessionNotifier();
    final channels = _LateChannelsNotifier();
    final container = ProviderContainer(
      overrides: [
        relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
        myPubkeyProvider.overrideWithValue('me_pk'),
        relaySessionProvider.overrideWith(() => session),
        channelsProvider.overrideWith(() => channels),
      ],
    );
    addTearDown(container.dispose);

    // Cold start: channels still loading, so the first fetch has no DM ids.
    await container.read(activityProvider.future);
    expect(session.dmQueries, isEmpty);
    expect(session.queryFilterCounts, [3]);

    // Channel list resolves with a DM → Activity must rebuild and query it.
    channels.resolve([_dmChannel('dm1')]);
    await container.read(channelsProvider.future);
    await container.read(activityProvider.future);

    expect(session.dmQueries, hasLength(1));
    expect(session.dmQueries.single, ['dm1']);
    expect(session.queryFilterCounts, [3, 4]);
  });

  test('does not query DMs when the resolved channel list has none', () async {
    final session = _RecordingSessionNotifier();
    final channels = _LateChannelsNotifier();
    final container = ProviderContainer(
      overrides: [
        relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
        myPubkeyProvider.overrideWithValue('me_pk'),
        relaySessionProvider.overrideWith(() => session),
        channelsProvider.overrideWith(() => channels),
      ],
    );
    addTearDown(container.dispose);

    await container.read(activityProvider.future);
    channels.resolve(const []);
    await container.read(channelsProvider.future);
    await container.read(activityProvider.future);

    expect(session.dmQueries, isEmpty);
  });

  test(
    'reads the feed once per reconnect, not once per socket state',
    () async {
      final session = _RecordingSessionNotifier()
        ..seed(_mentionEvent('mention', 1_700_000_001));
      final container = ProviderContainer(
        overrides: [
          relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
          myPubkeyProvider.overrideWithValue('me_pk'),
          relaySessionProvider.overrideWith(() => session),
          channelsProvider.overrideWith(
            () => _FixedChannelsNotifier(const <Channel>[]),
          ),
        ],
      );
      addTearDown(container.dispose);
      final sub = container.listen(activityProvider, (_, _) {});
      addTearDown(sub.close);

      await container.read(channelsProvider.future);
      await container.read(activityProvider.future);
      await Future<void>.delayed(Duration.zero);
      await container.read(activityProvider.future);
      final settled = session.mentionFetchCount;

      // Like a resume after the background grace period.
      for (final next in const [
        SessionState(status: SessionStatus.disconnected),
        SessionState(status: SessionStatus.reconnecting),
        SessionState(status: SessionStatus.reconnecting, reconnectAttempt: 1),
        SessionState(status: SessionStatus.connected),
      ]) {
        session.setStatus(next);
        await Future<void>.delayed(Duration.zero);
      }
      final feed = await container.read(activityProvider.future);

      expect(session.mentionFetchCount, settled + 1);
      expect(feed.mentions.map((item) => item.id), ['mention']);
    },
  );

  test('falls back to websocket history when the HTTP batch fails', () async {
    final session = _RecordingSessionNotifier()
      ..seed(_mentionEvent('fallback-mention', 1_700_000_001))
      ..failNextQueryRelay = true;
    final container = ProviderContainer(
      overrides: [
        relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
        myPubkeyProvider.overrideWithValue('me_pk'),
        relaySessionProvider.overrideWith(() => session),
        channelsProvider.overrideWith(
          () => _FixedChannelsNotifier(const <Channel>[]),
        ),
      ],
    );
    addTearDown(container.dispose);

    await container.read(channelsProvider.future);
    final feed = await container.read(activityProvider.future);

    expect(session.queryFilterCounts, [3]);
    expect(session.mentionFetchCount, 1);
    expect(feed.mentions.map((item) => item.id), ['fallback-mention']);
  });

  test('a feed whose history reads fail is marked incomplete', () async {
    final session = _RecordingSessionNotifier()
      ..seed(_mentionEvent('mention', 1_700_000_001));
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
        myPubkeyProvider.overrideWithValue('me_pk'),
        relaySessionProvider.overrideWith(() => session),
        channelsProvider.overrideWith(
          () => _FixedChannelsNotifier(const <Channel>[]),
        ),
      ],
    );
    addTearDown(container.dispose);
    final sub = container.listen(activityProvider, (_, _) {});
    addTearDown(sub.close);

    await container.read(channelsProvider.future);
    final loaded = await container.read(activityProvider.future);
    expect(loaded.complete, isTrue);
    expect(loaded.mentions.map((item) => item.id), ['mention']);

    session.failHistory = true;
    container.invalidate(activityProvider);
    final failed = await container.read(activityProvider.future);

    expect(failed.complete, isFalse);
    expect(failed.isEmpty, isTrue);
  });

  test('a workflow owner attribution is not a mention of the owner', () async {
    NostrEvent workflowMessage(String id, List<List<String>> mentions) =>
        NostrEvent(
          id: id,
          pubkey: 'relay_pk',
          createdAt: 1_700_000_001,
          kind: 9,
          tags: [
            ['p', 'me_pk', '', 'owner'],
            ['h', 'channel-1'],
            ['buzz:workflow', 'true'],
            ['buzz:workflow-owner', 'me_pk'],
            ...mentions,
          ],
          content: 'workflow output',
          sig: '',
        );
    final session = _RecordingSessionNotifier()
      ..seed(
        workflowMessage('mentions-agent', [
          ['p', 'agent_pk'],
        ]),
      )
      ..seed(
        workflowMessage('mentions-owner', [
          ['p', 'me_pk'],
        ]),
      );
    final container = ProviderContainer(
      overrides: [
        relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
        myPubkeyProvider.overrideWithValue('me_pk'),
        relaySessionProvider.overrideWith(() => session),
        channelsProvider.overrideWith(
          () => _FixedChannelsNotifier(const <Channel>[]),
        ),
      ],
    );
    addTearDown(container.dispose);

    await container.read(channelsProvider.future);
    final feed = await container.read(activityProvider.future);

    expect(feed.mentions.map((item) => item.id), ['mentions-owner']);
  });

  test('quiet agent messages never become Activity items', () async {
    NostrEvent mention(String id, {bool quiet = false, int at = 0}) =>
        NostrEvent(
          id: id,
          pubkey: 'agent_pk',
          createdAt: 1_700_000_001 + at,
          kind: 9,
          tags: [
            ['p', 'me_pk'],
            ['h', 'channel-1'],
            if (quiet) ['audience', 'agents'],
          ],
          content: 'progress',
          sig: '',
        );
    // A full mention window of quiet messages hides the older real one.
    // The real mention shares the boundary second with quiet ones that sort
    // before it, so a one-second-back cursor would skip it.
    final session = _RecordingSessionNotifier()..seed(mention('z-mention'));
    for (var i = 0; i < 50; i++) {
      session.seed(
        mention(
          'quiet-${i.toString().padLeft(2, '0')}',
          quiet: true,
          at: i < 5 ? 0 : i,
        ),
      );
    }
    final container = ProviderContainer(
      overrides: [
        relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
        myPubkeyProvider.overrideWithValue('me_pk'),
        relaySessionProvider.overrideWith(() => session),
        channelsProvider.overrideWith(
          () => _FixedChannelsNotifier(const <Channel>[]),
        ),
      ],
    );
    addTearDown(container.dispose);

    await container.read(channelsProvider.future);
    final feed = await container.read(activityProvider.future);

    expect(feed.all.map((item) => item.id), ['z-mention']);
    expect(container.read(inboxItemsProvider).map((item) => item.id), [
      'z-mention',
    ]);
  });

  // How the window's agent mentions turn quiet: the extension names the
  // channel before the feed is read, after it, or the channel was named but
  // only listed (its type known) after the read.
  for (final when in ['named before', 'named after', 'listed after']) {
    test('a full mention window that turns quiet, $when the read, hides them, '
        'pages nothing and stays complete', () async {
      final agent = 'a' * 64;
      final person = 'b' * 64;
      NostrEvent mention(String id, String author, int at) => NostrEvent(
        id: id,
        pubkey: author,
        createdAt: 1_700_000_000 + at,
        kind: 9,
        tags: const [
          ['p', 'me_pk'],
          ['h', 'channel-1'],
        ],
        content: 'progress',
        sig: '',
      );
      // The viewer's own mention fills the relay window but isn't an Activity
      // item, so the window is full though only 49 mentions show.
      final session = _RecordingSessionNotifier()
        ..seed(mention('older-person', person, 0))
        ..seed(mention('mine', 'me_pk', 50));
      for (var i = 1; i < 50; i++) {
        session.seed(
          mention('agent-${i.toString().padLeft(2, '0')}', agent, i),
        );
      }
      final channel = Channel(
        id: 'channel-1',
        name: 'general',
        channelType: 'stream',
        visibility: 'open',
        description: '',
        createdBy: 'x',
        createdAt: DateTime(2025),
        memberCount: 2,
        isMember: true,
      );
      final channels = _ListedChannelsNotifier([
        if (when != 'listed after') channel,
      ]);
      final container = ProviderContainer(
        overrides: [
          relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
          myPubkeyProvider.overrideWithValue('me_pk'),
          relaySessionProvider.overrideWith(() => session),
          channelsProvider.overrideWith(() => channels),
          quietAgentScopesProvider.overrideWith(_QuietScopes.new),
          knownAgentPubkeysProvider.overrideWithValue({agent}),
          userCacheProvider.overrideWith(_NoProfiles.new),
        ],
      );
      addTearDown(container.dispose);
      final inbox = container.listen(inboxItemsProvider, (_, _) {});
      addTearDown(inbox.close);
      void name() =>
          (container.read(quietAgentScopesProvider.notifier) as _QuietScopes)
              .set(
                QuietAgentScopes.of(const [
                  QuietAgentConversation.channel('channel-1'),
                ]),
              );

      await container.read(channelsProvider.future);
      if (when != 'named after') name();
      var feed = await container.read(activityProvider.future);
      final reads = session.queries.length;
      if (when == 'named before') {
        expect(feed.mentions, isEmpty);
        expect(feed.complete, isTrue);
      } else {
        expect(feed.mentions, hasLength(49));
        expect(feed.complete, isTrue);
        if (when == 'named after') {
          name();
          container.read(quietAgentMessagesProvider);
        } else {
          channels.list([channel]);
        }
        await Future<void>.value();
        feed = await container.read(activityProvider.future);
        expect(feed.complete, isTrue);
      }
      // A known limit, as main has for full windows: the older person's
      // mention stays hidden until newer mentions push the quiet ones out.
      expect(inbox.read(), isEmpty);
      expect(
        feed.mentions.map((item) => item.id),
        isNot(contains('older-person')),
      );
      await pumpEventQueue();
      expect(session.queries.length, reads, reason: 'no page past them');
    });
  }

  test('a conversation no longer named when the read finishes is judged by '
      'the scopes then, and nothing in it is remembered as quiet', () async {
    final agent = 'a' * 64;
    final session = _RecordingSessionNotifier()
      ..seed(
        NostrEvent(
          id: 'agent-mention',
          pubkey: agent,
          createdAt: 1_700_000_100,
          kind: 9,
          tags: const [
            ['p', 'me_pk'],
            ['h', 'channel-1'],
          ],
          content: 'progress',
          sig: '',
        ),
      );
    final container = _quietContainer(session, agent, const ['channel-1']);
    // Every read is held from the start, so whichever read is current is
    // still on the relay when the scopes change.
    final gate = session.batchGate = Completer<void>();
    final inbox = container.listen(inboxItemsProvider, (_, _) {});
    addTearDown(inbox.close);
    final scopes =
        container.read(quietAgentScopesProvider.notifier) as _QuietScopes;
    scopes.set(
      QuietAgentScopes.of(const [QuietAgentConversation.channel('channel-1')]),
    );
    await container.read(channelsProvider.future);
    final read = container.read(activityProvider.future);
    await _waitFor(() => session.queries.isNotEmpty);
    await pumpEventQueue();

    // The extension stops naming the channel while the read is in flight.
    scopes.set(QuietAgentScopes.none);
    gate.complete();
    final feed = await read;

    expect(feed.mentions.map((item) => item.id), ['agent-mention']);
    expect(inbox.read().map((item) => item.id), ['agent-mention']);
  });

  test('a read retired by a newer read judges nothing, so the newer read is '
      'judged by the scopes it finishes with', () async {
    final agent = 'a' * 64;
    final session = _RecordingSessionNotifier()
      ..seed(
        NostrEvent(
          id: 'agent-mention',
          pubkey: agent,
          createdAt: 1_700_000_100,
          kind: 9,
          tags: const [
            ['p', 'me_pk'],
            ['h', 'channel-1'],
          ],
          content: 'progress',
          sig: '',
        ),
      );
    final container = _quietContainer(session, agent, const ['channel-1']);
    // The first reads are held, then a newer read replaces them and is held
    // too.
    final old = session.batchGate = Completer<void>();
    final inbox = container.listen(inboxItemsProvider, (_, _) {});
    addTearDown(inbox.close);
    final scopes =
        container.read(quietAgentScopesProvider.notifier) as _QuietScopes;
    scopes.set(
      QuietAgentScopes.of(const [QuietAgentConversation.channel('channel-1')]),
    );
    await container.read(channelsProvider.future);
    await _waitFor(() => session.queries.isNotEmpty);
    await pumpEventQueue();
    final before = session.queries.length;
    final current = session.batchGate = Completer<void>();
    container.invalidate(activityProvider);
    final read = container.read(activityProvider.future);
    await _waitFor(() => session.queries.length > before);

    // The retired read finishes while the channel is still named, then the
    // extension stops naming it before the newer read finishes.
    old.complete();
    await pumpEventQueue();
    scopes.set(QuietAgentScopes.none);
    current.complete();
    final feed = await read;

    expect(feed.mentions.map((item) => item.id), ['agent-mention']);
    expect(inbox.read().map((item) => item.id), ['agent-mention']);
  });

  test('a pull to refresh that fails on both transports keeps the rows the '
      'feed showed', () async {
    final session = _RecordingSessionNotifier();
    for (var i = 0; i < 49; i++) {
      session.seed(
        _mentionEvent('person-${i.toString().padLeft(2, '0')}', 100 + i),
      );
    }
    final container = _quietContainer(session, 'a' * 64, const []);
    final inbox = container.listen(inboxItemsProvider, (_, _) {});
    addTearDown(inbox.close);
    await container.read(channelsProvider.future);
    await container.read(activityProvider.future);
    await pumpEventQueue();
    expect(inbox.read(), hasLength(49));

    session.failHistory = true;
    await container.read(activityProvider.notifier).refresh();
    await pumpEventQueue();
    expect(container.read(activityProvider).requireValue.complete, isFalse);
    expect(inbox.read(), hasLength(49));
  });

  test('a source whose page keeps failing keeps no more rows than one read '
      'shows', () async {
    NostrEvent agentsOnly(String id, int at) => NostrEvent(
      id: id,
      pubkey: 'agent_pk',
      createdAt: at,
      kind: 9,
      tags: const [
        ['p', 'me_pk'],
        ['h', 'channel-1'],
        ['audience', 'agents'],
      ],
      content: 'progress',
      sig: '',
    );
    final session = _RecordingSessionNotifier();
    for (var i = 0; i < 49; i++) {
      session.seed(
        _mentionEvent('old-${i.toString().padLeft(2, '0')}', 100 + i),
      );
    }
    // One agents-only mention keeps the window short, so each read pages.
    session.seed(agentsOnly('agents-only', 200));
    final container = _quietContainer(session, 'a' * 64, const []);
    final inbox = container.listen(inboxItemsProvider, (_, _) {});
    addTearDown(inbox.close);
    await container.read(channelsProvider.future);
    await container.read(activityProvider.future);
    await pumpEventQueue();
    expect(inbox.read(), hasLength(49));

    // Ten newer mentions arrive, and every page now fails on both transports.
    session.failPages = true;
    for (var round = 0; round < 2; round++) {
      for (var i = 0; i < 10; i++) {
        session.seed(_mentionEvent('new-$round-$i', 300 + round * 10 + i));
      }
      await container.read(activityProvider.notifier).refresh();
      await pumpEventQueue();
      final feed = container.read(activityProvider).requireValue;
      expect(feed.complete, isFalse, reason: 'round $round');
      expect(feed.mentions, hasLength(49), reason: 'round $round');
      expect(feed.mentions.first.id, 'new-$round-9');
    }
  });

  test('a source whose page fails keeps what its window loaded, and older '
      'rows only past it', () async {
    final session = _RecordingSessionNotifier();
    String id(int i) => 'm-${i.toString().padLeft(2, '0')}';
    // 51 mentions; the newest 50 show.
    for (var i = 0; i < 51; i++) {
      session.seed(_mentionEvent(id(i), 100 + i));
    }
    final container = _quietContainer(session, 'a' * 64, const []);
    final inbox = container.listen(inboxItemsProvider, (_, _) {});
    addTearDown(inbox.close);
    await container.read(channelsProvider.future);
    await container.read(activityProvider.future);
    await pumpEventQueue();
    expect(inbox.read(), hasLength(50));
    expect(inbox.read().map((item) => item.id), isNot(contains(id(0))));

    // Two shown mentions are deleted and an agents-only mention arrives, so
    // the window now reaches the oldest mention and pages, and the page fails.
    session._history.removeWhere(
      (event) => event.id == id(30) || event.id == id(40),
    );
    session.seed(
      NostrEvent(
        id: 'agents-only',
        pubkey: 'agent_pk',
        createdAt: 200,
        kind: 9,
        tags: const [
          ['p', 'me_pk'],
          ['h', 'channel-1'],
          ['audience', 'agents'],
        ],
        content: 'progress',
        sig: '',
      ),
    );
    session.failPages = true;
    await container.read(activityProvider.notifier).refresh();
    await pumpEventQueue();

    final feed = container.read(activityProvider).requireValue;
    expect(feed.complete, isFalse);
    final ids = feed.mentions.map((item) => item.id).toList();
    expect(ids, hasLength(49));
    expect(ids, contains(id(0)));
    expect(ids, isNot(contains(id(30))));
    expect(ids, isNot(contains(id(40))));
  });

  test('a source whose page fails keeps the rows it showed past its last '
      'loaded page', () async {
    final session = _RecordingSessionNotifier();
    String id(int i) => 'm-${i.toString().padLeft(2, '0')}';
    // 51 mentions; the newest 50 show.
    for (var i = 0; i < 51; i++) {
      session.seed(_mentionEvent(id(i), 100 + i));
    }
    final container = _quietContainer(session, 'a' * 64, const []);
    final inbox = container.listen(inboxItemsProvider, (_, _) {});
    addTearDown(inbox.close);
    await container.read(channelsProvider.future);
    await container.read(activityProvider.future);
    await pumpEventQueue();
    expect(inbox.read(), hasLength(50));

    // An agents-only mention pushes m-01 out of the window, and the page that
    // would read it fails.
    session.seed(
      NostrEvent(
        id: 'agents-only',
        pubkey: 'agent_pk',
        createdAt: 200,
        kind: 9,
        tags: const [
          ['p', 'me_pk'],
          ['h', 'channel-1'],
          ['audience', 'agents'],
        ],
        content: 'progress',
        sig: '',
      ),
    );
    session.failPages = true;
    await container.read(activityProvider.notifier).refresh();
    await pumpEventQueue();

    final feed = container.read(activityProvider).requireValue;
    expect(feed.complete, isFalse);
    final ids = feed.mentions.map((item) => item.id).toList();
    expect(ids, hasLength(50));
    expect(ids.last, id(1));
    expect(ids, isNot(contains(id(0))));
  });

  test('an approval that arrives while the first read pages past quiet '
      'messages reaches Activity', () async {
    const start = 1_800_000_000;
    var now = start;
    await withClock(
      Clock(() => DateTime.fromMillisecondsSinceEpoch(now * 1000)),
      () async {
        final session = _RecordingSessionNotifier()..replayOnSubscribe = true;
        // Enough quiet messages that the read pages past them.
        for (var i = 0; i < 150; i++) {
          session.seed(
            NostrEvent(
              id: 'quiet-${i.toString().padLeft(3, '0')}',
              pubkey: 'agent_pk',
              createdAt: 1_700_000_100 + i,
              kind: 9,
              tags: const [
                ['p', 'me_pk'],
                ['h', 'one'],
                ['audience', 'agents'],
              ],
              content: 'progress',
              sig: '',
            ),
          );
        }
        final container = ProviderContainer(
          overrides: [
            relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
            myPubkeyProvider.overrideWithValue('me_pk'),
            relaySessionProvider.overrideWith(() => session),
            channelsProvider.overrideWith(
              () => _FixedChannelsNotifier(const <Channel>[]),
            ),
          ],
        );
        addTearDown(container.dispose);
        await container.read(channelsProvider.future);
        final page = session.pageGate = Completer<void>();
        final sub = container.listen(activityProvider, (_, _) {});
        addTearDown(sub.close);
        await pumpEventQueue();
        expect(session.queries.last.single.until, isNotNull, reason: 'paging');

        // An approval lands a second into the read, which pages for seven.
        session.seed(
          NostrEvent(
            id: 'approval',
            pubkey: 'other_pk',
            createdAt: start + 1,
            kind: 46010,
            tags: const [
              ['p', 'me_pk'],
            ],
            content: 'approve?',
            sig: '',
          ),
        );
        now = start + 7;
        session.pageGate = null;
        page.complete();
        await container.read(activityProvider.future);

        // The approval's replay schedules a refresh, which publishes it.
        await _waitFor(
          () =>
              container
                  .read(activityProvider)
                  .value
                  ?.needsAction
                  .any((item) => item.id == 'approval') ??
              false,
        );
      },
    );
  });

  test('a feed read before the scope changed asks for no profiles through '
      'the new one', () async {
    final person = 'b' * 64;
    final session = _RecordingSessionNotifier();
    for (var i = 0; i < 49; i++) {
      session.seed(
        NostrEvent(
          id: 'person-${i.toString().padLeft(2, '0')}',
          pubkey: person,
          createdAt: 1_700_000_000 + i,
          kind: 9,
          tags: const [
            ['p', 'me_pk'],
            ['h', 'one'],
          ],
          content: 'hello',
          sig: '',
        ),
      );
    }
    // One agents-only mention keeps the window short, so the read pages.
    session.seed(
      NostrEvent(
        id: 'agents-only',
        pubkey: 'agent_pk',
        createdAt: 1_700_000_100,
        kind: 9,
        tags: const [
          ['p', 'me_pk'],
          ['h', 'one'],
          ['audience', 'agents'],
        ],
        content: 'progress',
        sig: '',
      ),
    );
    final container = ProviderContainer(
      overrides: [
        relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
        myPubkeyProvider.overrideWithValue('me_pk'),
        relaySessionProvider.overrideWith(() => session),
        channelsProvider.overrideWith(
          () => _FixedChannelsNotifier([
            Channel(
              id: 'one',
              name: 'one',
              channelType: 'stream',
              visibility: 'open',
              description: '',
              createdBy: 'x',
              createdAt: DateTime(2025),
              memberCount: 2,
              isMember: true,
            ),
          ]),
        ),
        quietAgentScopesProvider.overrideWith(_QuietScopes.new),
        knownAgentPubkeysProvider.overrideWithValue(const {}),
        userCacheProvider.overrideWith(_LinkedLookups.new),
      ],
    );
    addTearDown(container.dispose);
    final lookups =
        container.read(userCacheProvider.notifier) as _LinkedLookups;
    await container.read(channelsProvider.future);
    (container.read(quietAgentScopesProvider.notifier) as _QuietScopes).set(
      QuietAgentScopes.of(const [QuietAgentConversation.channel('one')]),
    );
    container.read(quietAgentMessagesProvider);
    final page = session.pageGate = Completer<void>();
    final sub = container.listen(activityProvider, (_, _) {});
    addTearDown(sub.close);
    await pumpEventQueue();
    expect(session.queries.last.single.until, isNotNull);

    // The scope is rebuilt while the page is on the relay, and the new read
    // is held; the old read then finishes with its first batch's senders.
    session.batchGate = Completer<void>();
    container.invalidate(activityProvider);
    await pumpEventQueue();
    session.pageGate = null;
    page.complete();
    await pumpEventQueue();
    expect(lookups.requested, isEmpty);

    session.batchGate!.complete();
    await container.read(activityProvider.future);
    await pumpEventQueue();
    expect(lookups.requested, [person]);
  });

  for (final fails in [true, false]) {
    test('a page that ${fails ? 'fails' : 'returns'} after the community '
        'changed sends nothing more to the new relay', () async {
      final session = _RecordingSessionNotifier();
      // Enough quiet messages that the refill would page again.
      for (var i = 0; i < 150; i++) {
        session.seed(
          NostrEvent(
            id: 'quiet-${i.toString().padLeft(3, '0')}',
            pubkey: 'agent_pk',
            createdAt: 1_700_000_100 + i,
            kind: 9,
            tags: const [
              ['p', 'me_pk'],
              ['h', 'one'],
              ['audience', 'agents'],
            ],
            content: 'progress',
            sig: '',
          ),
        );
      }
      final container = ProviderContainer(
        overrides: [
          relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
          myPubkeyProvider.overrideWithValue('me_pk'),
          relaySessionProvider.overrideWith(() => session),
          channelsProvider.overrideWith(
            () => _FixedChannelsNotifier(const <Channel>[]),
          ),
        ],
      );
      addTearDown(container.dispose);
      await container.read(channelsProvider.future);
      final page = session.pageGate = Completer<void>();
      final sub = container.listen(activityProvider, (_, _) {});
      addTearDown(sub.close);
      await pumpEventQueue();
      expect(session.queries.last.single.until, isNotNull);

      // The scope is rebuilt (as for a new community) while the page is on the
      // relay, and the new read is held.
      session.batchGate = Completer<void>();
      container.invalidate(activityProvider);
      await pumpEventQueue();
      final queries = session.queries.length;
      final histories = session.histories.length;
      session.failPages = fails;
      session.pageGate = null;
      page.complete();
      await pumpEventQueue();

      expect(session.histories.length, histories, reason: 'no fallback');
      expect(session.queries.length, queries, reason: 'no further page');
    });
  }

  test('a mention window that is not full stays complete, and is not read '
      'again, when its mentions turn quiet', () async {
    final agent = 'a' * 64;
    final session = _RecordingSessionNotifier();
    for (var i = 0; i < 10; i++) {
      session.seed(
        NostrEvent(
          id: 'agent-$i',
          pubkey: agent,
          createdAt: 1_700_000_000 + i,
          kind: 9,
          tags: const [
            ['p', 'me_pk'],
            ['h', 'channel-1'],
          ],
          content: 'progress',
          sig: '',
        ),
      );
    }
    final container = ProviderContainer(
      overrides: [
        relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
        myPubkeyProvider.overrideWithValue('me_pk'),
        relaySessionProvider.overrideWith(() => session),
        channelsProvider.overrideWith(
          () => _FixedChannelsNotifier([
            Channel(
              id: 'channel-1',
              name: 'general',
              channelType: 'stream',
              visibility: 'open',
              description: '',
              createdBy: 'x',
              createdAt: DateTime(2025),
              memberCount: 2,
              isMember: true,
            ),
          ]),
        ),
        quietAgentScopesProvider.overrideWith(_QuietScopes.new),
        knownAgentPubkeysProvider.overrideWithValue({agent}),
        userCacheProvider.overrideWith(_NoProfiles.new),
      ],
    );
    addTearDown(container.dispose);
    await container.read(channelsProvider.future);
    expect((await container.read(activityProvider.future)).complete, isTrue);
    final reads = session.queries.length;
    (container.read(quietAgentScopesProvider.notifier) as _QuietScopes).set(
      QuietAgentScopes.of(const [QuietAgentConversation.channel('channel-1')]),
    );
    container.read(quietAgentMessagesProvider);
    await pumpEventQueue();
    final feed = await container.read(activityProvider.future);
    expect(feed.complete, isTrue);
    expect(session.queries.length, reads, reason: 'history ended in it');
    expect(container.read(inboxItemsProvider), isEmpty);
  });

  for (final scopeFirst in [true, false]) {
    test(
      'Activity asks once for the profile of the agent a relayed mention '
      'names in a named channel, '
      '${scopeFirst ? 'named before' : 'named after'} the feed is read',
      () async {
        final tess = 'c' * 64;
        final helper = 'd' * 64;
        final session = _RecordingSessionNotifier()
          ..seed(
            NostrEvent(
              id: 'relayed',
              pubkey: tess,
              createdAt: 1_700_000_000,
              kind: 9,
              tags: [
                const ['p', 'me_pk'],
                const ['h', 'channel-1'],
                ['relayed-from', helper],
              ],
              content: 'step done',
              sig: '',
            ),
          );
        final container = ProviderContainer(
          overrides: [
            relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
            myPubkeyProvider.overrideWithValue('me_pk'),
            relaySessionProvider.overrideWith(() => session),
            channelsProvider.overrideWith(
              () => _FixedChannelsNotifier([
                Channel(
                  id: 'channel-1',
                  name: 'general',
                  channelType: 'stream',
                  visibility: 'open',
                  description: '',
                  createdBy: 'x',
                  createdAt: DateTime(2025),
                  memberCount: 2,
                  isMember: true,
                ),
              ]),
            ),
            quietAgentScopesProvider.overrideWith(_QuietScopes.new),
            knownAgentPubkeysProvider.overrideWithValue(const {}),
            userCacheProvider.overrideWith(_LinkedLookups.new),
          ],
        );
        addTearDown(container.dispose);
        final lookups =
            container.read(userCacheProvider.notifier) as _LinkedLookups;
        void name() =>
            (container.read(quietAgentScopesProvider.notifier) as _QuietScopes)
                .set(
                  QuietAgentScopes.of(const [
                    QuietAgentConversation.channel('channel-1'),
                  ]),
                );

        await container.read(channelsProvider.future);
        if (scopeFirst) name();
        final feed = await container.read(activityProvider.future);
        expect(feed.mentions.map((item) => item.id), ['relayed']);
        await Future<void>.value();
        if (!scopeFirst) {
          expect(lookups.requested, isEmpty, reason: 'nothing named yet');
          name();
          container.read(quietAgentMessagesProvider);
          await Future<void>.value();
        }
        expect(lookups.requested.where((key) => key == helper), [helper]);

        // Another change to the classifier asks for nothing again.
        name();
        container.read(quietAgentMessagesProvider);
        await Future<void>.value();
        expect(lookups.requested.where((key) => key == helper), [helper]);
      },
    );
  }

  test('paging past quiet mentions refills only up to the limit', () async {
    NostrEvent mention(String id, int at, {bool quiet = false}) => NostrEvent(
      id: id,
      pubkey: 'agent_pk',
      createdAt: 1_700_000_000 + at,
      kind: 9,
      tags: [
        ['p', 'me_pk'],
        ['h', 'channel-1'],
        if (quiet) ['audience', 'agents'],
      ],
      content: 'hi',
      sig: '',
    );
    // The newest window holds one quiet mention and 49 real ones; a full
    // window of older real mentions sits behind it.
    final session = _RecordingSessionNotifier()
      ..seed(mention('quiet', 1000, quiet: true));
    for (var i = 0; i < 49; i++) {
      session.seed(mention('new-$i', 900 + i));
    }
    for (var i = 0; i < 50; i++) {
      session.seed(mention('old-$i', 100 + i));
    }
    final container = ProviderContainer(
      overrides: [
        relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
        myPubkeyProvider.overrideWithValue('me_pk'),
        relaySessionProvider.overrideWith(() => session),
        channelsProvider.overrideWith(
          () => _FixedChannelsNotifier(const <Channel>[]),
        ),
      ],
    );
    addTearDown(container.dispose);

    await container.read(channelsProvider.future);
    final feed = await container.read(activityProvider.future);

    expect(feed.mentions, hasLength(50));
    // A window refilled past `audience: agents` messages lost nothing.
    expect(feed.complete, isTrue);
    expect(feed.mentions.map((item) => item.id), contains('old-49'));
    expect(feed.mentions.map((item) => item.id), isNot(contains('old-48')));
  });

  test(
    'an addressed DM mention counts once toward the mention window',
    () async {
      NostrEvent mention(String id, int at, {bool quiet = false}) => NostrEvent(
        id: id,
        pubkey: 'agent_pk',
        createdAt: 1_700_000_000 + at,
        kind: 9,
        tags: [
          ['p', 'me_pk'],
          ['h', 'dm-1'],
          if (quiet) ['audience', 'agents'],
        ],
        content: 'hi',
        sig: '',
      );
      // The DM filter returns the newest DM mentions a second time.
      final session = _RecordingSessionNotifier()
        ..seed(mention('quiet', 1000, quiet: true))
        ..seed(mention('older', 1));
      for (var i = 0; i < 49; i++) {
        session.seed(mention('new-$i', 900 + i));
      }
      final container = ProviderContainer(
        overrides: [
          relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
          myPubkeyProvider.overrideWithValue('me_pk'),
          relaySessionProvider.overrideWith(() => session),
          channelsProvider.overrideWith(
            () => _FixedChannelsNotifier([_dmChannel('dm-1')]),
          ),
        ],
      );
      addTearDown(container.dispose);

      await container.read(channelsProvider.future);
      final feed = await container.read(activityProvider.future);

      expect(feed.mentions, hasLength(50));
      expect(feed.mentions.map((item) => item.id), contains('older'));
    },
  );

  group('paging past quiet messages per source', () {
    NostrEvent message(
      String id,
      int at, {
      required String channel,
      bool mention = true,
      bool quiet = false,
    }) => NostrEvent(
      id: id,
      pubkey: 'agent_pk',
      createdAt: 1_700_000_000 + at,
      kind: 9,
      tags: [
        if (mention) ['p', 'me_pk'],
        ['h', channel],
        if (quiet) ['audience', 'agents'],
      ],
      content: 'hi',
      sig: '',
    );
    Future<HomeFeedResponse> load(_RecordingSessionNotifier session) async {
      final container = ProviderContainer(
        overrides: [
          relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
          myPubkeyProvider.overrideWithValue('me_pk'),
          relaySessionProvider.overrideWith(() => session),
          channelsProvider.overrideWith(
            () => _FixedChannelsNotifier([_dmChannel('dm-1')]),
          ),
        ],
      );
      addTearDown(container.dispose);
      await container.read(channelsProvider.future);
      return container.read(activityProvider.future);
    }

    test('a DM window full of quiet messages is refilled', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('dm-older', 1, channel: 'dm-1', mention: false));
      for (var i = 0; i < 30; i++) {
        session.seed(
          message('dm-quiet-$i', 100 + i, channel: 'dm-1', quiet: true),
        );
      }
      final feed = await load(session);
      expect(feed.activity.map((item) => item.id), ['dm-older']);
    });

    test('overlapping matches past a window stay on later pages', () async {
      // 50 quiet channel mentions fill the mention window. 30 older quiet DM
      // mentions match it too, through the DM filter, and fill its next page
      // with 20 more quiet channel mentions, so the real one is a page later.
      final session = _RecordingSessionNotifier()
        ..seed(message('real', 1, channel: 'channel-1'));
      for (var i = 0; i < 20; i++) {
        session.seed(
          message('older-quiet-$i', 20 + i, channel: 'channel-1', quiet: true),
        );
      }
      for (var i = 0; i < 50; i++) {
        session.seed(
          message('quiet-$i', 500 + i, channel: 'channel-1', quiet: true),
        );
      }
      for (var i = 0; i < 30; i++) {
        session.seed(
          message('dm-quiet-$i', 100 + i, channel: 'dm-1', quiet: true),
        );
      }
      final feed = await load(session);
      expect(feed.mentions.map((item) => item.id), ['real']);
    });

    test('a mention read that fails keeps its rows past what the DM read '
        'loaded', () async {
      // A channel-less mention and an older DM that mentions me: both show
      // as mentions, but only the DM comes through the DM read.
      final session = _RecordingSessionNotifier()
        ..seed(
          const NostrEvent(
            id: 'note',
            pubkey: 'other_pk',
            createdAt: 1_700_000_200,
            kind: 1,
            tags: [
              ['p', 'me_pk'],
            ],
            content: 'hi',
            sig: '',
          ),
        )
        ..seed(message('dm', 100, channel: 'dm-1'));
      final container = ProviderContainer(
        overrides: [
          relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
          myPubkeyProvider.overrideWithValue('me_pk'),
          relaySessionProvider.overrideWith(() => session),
          channelsProvider.overrideWith(
            () => _FixedChannelsNotifier([_dmChannel('dm-1')]),
          ),
        ],
      );
      addTearDown(container.dispose);
      final sub = container.listen(activityProvider, (_, _) {});
      addTearDown(sub.close);
      await container.read(channelsProvider.future);
      var feed = await container.read(activityProvider.future);
      expect(feed.mentions.map((item) => item.id), ['note', 'dm']);

      // The batch fails, and so does the mention read's fallback; the DM
      // read still loads.
      session
        ..failNextQueryRelay = true
        ..failNextMentionFetch = true;
      await container.read(activityProvider.notifier).refresh();
      await pumpEventQueue();
      feed = container.read(activityProvider).requireValue;
      expect(feed.complete, isFalse);
      expect(feed.mentions.map((item) => item.id), ['note', 'dm']);
    });

    test('a DM read that fails keeps its mentions past what the mention read '
        'loaded', () async {
      // 50 newer channel mentions fill the mention window, so the DM that
      // mentions me, shown as a mention, comes only through the DM read.
      final session = _RecordingSessionNotifier()
        ..seed(message('dm', 100, channel: 'dm-1'))
        ..seed(message('dm-plain', 90, channel: 'dm-1', mention: false));
      for (var i = 0; i < 50; i++) {
        session.seed(
          message(
            'channel-${i.toString().padLeft(2, '0')}',
            200 + i,
            channel: 'channel-1',
          ),
        );
      }
      final container = ProviderContainer(
        overrides: [
          relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
          myPubkeyProvider.overrideWithValue('me_pk'),
          relaySessionProvider.overrideWith(() => session),
          channelsProvider.overrideWith(
            () => _FixedChannelsNotifier([_dmChannel('dm-1')]),
          ),
        ],
      );
      addTearDown(container.dispose);
      final sub = container.listen(activityProvider, (_, _) {});
      addTearDown(sub.close);
      await container.read(channelsProvider.future);
      var feed = await container.read(activityProvider.future);
      expect(feed.mentions, hasLength(51));
      expect(feed.mentions.last.id, 'dm');
      expect(feed.activity.map((item) => item.id), ['dm-plain']);

      // Only the DM read fails, on both transports, and a newer mention
      // arrives: the mention read's rows replace its own, and the DM's stays.
      session
        ..failDmHistory = true
        ..seed(message('newer', 300, channel: 'channel-1'));
      await container.read(activityProvider.notifier).refresh();
      await pumpEventQueue();
      feed = container.read(activityProvider).requireValue;
      expect(feed.complete, isFalse);
      expect(feed.mentions, hasLength(51));
      expect(feed.mentions.first.id, 'newer');
      expect(
        feed.mentions.map((item) => item.id),
        isNot(contains('channel-00')),
      );
      expect(feed.mentions.last.id, 'dm');
      expect(feed.activity.map((item) => item.id), ['dm-plain']);
    });

    Future<ProviderContainer> watch(_RecordingSessionNotifier session) async {
      final container = ProviderContainer(
        overrides: [
          relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
          myPubkeyProvider.overrideWithValue('me_pk'),
          relaySessionProvider.overrideWith(() => session),
          channelsProvider.overrideWith(
            () => _FixedChannelsNotifier([
              _dmChannel('dm-1'),
              _dmChannel('dm-2'),
            ]),
          ),
        ],
      );
      addTearDown(container.dispose);
      final sub = container.listen(activityProvider, (_, _) {});
      addTearDown(sub.close);
      await container.read(channelsProvider.future);
      await container.read(activityProvider.future);
      return container;
    }

    Future<HomeFeedResponse> refresh(ProviderContainer container) async {
      await container.read(activityProvider.notifier).refresh();
      await pumpEventQueue();
      return container.read(activityProvider).requireValue;
    }

    test('a DM mention the loaded mention read covered and no longer returns '
        'is replaced, though the DM read fails on its first page', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('note', 200, channel: 'channel-1'))
        ..seed(message('dm-gone', 100, channel: 'dm-1'));
      final container = await watch(session);
      expect(
        container
            .read(activityProvider)
            .requireValue
            .mentions
            .map((item) => item.id),
        ['note', 'dm-gone'],
      );

      // The DM mention is deleted, and the DM read fails on both
      // transports. The mention read's short window reads all of history.
      session
        ..unseed('dm-gone')
        ..failDmHistory = true;
      for (var round = 0; round < 2; round++) {
        final feed = await refresh(container);
        expect(feed.complete, isFalse);
        expect(feed.mentions.map((item) => item.id), [
          'note',
        ], reason: 'round $round');
      }
    });

    test('a DM mention the loaded mention read covered and no longer returns '
        'is replaced, though the DM read fails on a later page', () async {
      // 30 newer agents-only DM messages fill the DM window, so the DM read
      // pages to reach the DM mention.
      final session = _RecordingSessionNotifier()
        ..seed(message('note', 300, channel: 'channel-1'))
        ..seed(message('dm-gone', 100, channel: 'dm-1'));
      for (var i = 0; i < 30; i++) {
        session.seed(
          message(
            'dm-quiet-$i',
            200 + i,
            channel: 'dm-1',
            mention: false,
            quiet: true,
          ),
        );
      }
      final container = await watch(session);
      expect(
        container
            .read(activityProvider)
            .requireValue
            .mentions
            .map((item) => item.id),
        ['note', 'dm-gone'],
      );

      // The DM mention is deleted. The first batch loads on HTTP, and only
      // the DM read's next page fails, on both transports.
      session
        ..unseed('dm-gone')
        ..failPages = true;
      for (var round = 0; round < 2; round++) {
        final feed = await refresh(container);
        expect(feed.complete, isFalse);
        expect(feed.mentions.map((item) => item.id), [
          'note',
        ], reason: 'round $round');
      }
    });

    test('a DM mention a mention page returned past its visible limit stays '
        'when the DM read fails', () async {
      // The mention window: one quiet and 49 real channel mentions, so the
      // mention read pages. That page returns an older channel mention and,
      // behind it, the DM mention, which the one visible slot left leaves out.
      final session = _RecordingSessionNotifier()
        ..seed(message('quiet', 1000, channel: 'channel-1', quiet: true))
        ..seed(message('gap', 500, channel: 'channel-1'))
        ..seed(message('dm', 100, channel: 'dm-1'));
      for (var i = 0; i < 49; i++) {
        session.seed(message('new-$i', 900 + i, channel: 'channel-1'));
      }
      final container = await watch(session);
      var feed = container.read(activityProvider).requireValue;
      expect(feed.mentions, hasLength(51));
      expect(feed.mentions.last.id, 'dm');

      // Only the DM read fails. The mention read's page still returns the
      // DM mention, past its visible limit, so it isn't gone.
      session.failDmHistory = true;
      feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.mentions, hasLength(51));
      expect(feed.mentions[49].id, 'gap');
      expect(feed.mentions.last.id, 'dm');
    });

    test('a DM mention stays when the mention read fails and the DM read '
        'loads without it', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('note', 200, channel: 'channel-1'))
        ..seed(message('dm-fresh', 100, channel: 'dm-1'));
      final container = await watch(session);
      expect(
        container
            .read(activityProvider)
            .requireValue
            .mentions
            .map((item) => item.id),
        ['note', 'dm-fresh'],
      );

      // The batch and the mention read's fallback fail, and the DM read
      // loads a page without the DM mention, as from a replica behind it.
      session
        ..unseed('dm-fresh')
        ..failNextQueryRelay = true
        ..failNextMentionFetch = true;
      final feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.mentions.map((item) => item.id), ['note', 'dm-fresh']);
    });

    NostrEvent workflowDm(String id, int at, {String channel = 'dm-1'}) =>
        NostrEvent(
          id: id,
          pubkey: 'relay_pk',
          createdAt: 1_700_000_000 + at,
          kind: 9,
          tags: [
            ['p', 'me_pk', '', 'owner'],
            ['buzz:workflow', 'true'],
            ['h', channel],
          ],
          content: 'workflow',
          sig: '',
        );

    test('a workflow DM is kept as activity when the DM read fails', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('note', 200, channel: 'channel-1'))
        ..seed(workflowDm('workflow', 100));
      final container = await watch(session);
      var feed = container.read(activityProvider).requireValue;
      expect(feed.mentions.map((item) => item.id), ['note']);
      expect(feed.activity.map((item) => item.id), ['workflow']);

      session.failDmHistory = true;
      feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.mentions.map((item) => item.id), ['note']);
      expect(feed.activity.map((item) => item.id), ['workflow']);
    });

    test('a failed mention refill owns the last cached slot when DM history '
        'also fails', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('live', 100, channel: 'channel-1'))
        ..seed(message('plain', 90, channel: 'dm-1', mention: false))
        ..seed(
          const NostrEvent(
            id: 'gone',
            pubkey: 'agent_pk',
            createdAt: 1_700_000_300,
            kind: 9,
            tags: [
              ['p', 'Me_pk'],
              ['h', 'dm-1'],
            ],
            content: 'hi',
            sig: '',
          ),
        );
      for (var i = 0; i < 48; i++) {
        session.seed(message('new-$i', 400 + i, channel: 'channel-1'));
      }
      final container = await watch(session);
      final before = container.read(activityProvider).requireValue;
      expect(before.mentions.skip(48).map((item) => item.id), ['gone', 'live']);

      // The mixed-case DM displayed as a mention but never matched the exact
      // recipient filter. Only the live channel row lies past the refill cursor.
      session
        ..unseed('gone')
        ..seed(message('new', 500, channel: 'channel-1'))
        ..seed(message('quiet', 200, channel: 'channel-1', quiet: true))
        ..failDmHistory = true
        ..failPages = true;
      final feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.mentions, hasLength(50));
      expect(feed.mentions.last.id, 'live');
      expect(feed.activity.single.id, 'plain');
    });

    test('a workflow DM leaves the healthy mention pager unchanged', () async {
      final session = _RecordingSessionNotifier()
        ..seed(workflowDm('workflow', 300))
        ..seed(message('quiet', 50, channel: 'channel-1', quiet: true));
      for (var i = 0; i < 49; i++) {
        session.seed(message('new-$i', 900 + i, channel: 'channel-1'));
      }
      final feed = await load(session);
      expect(feed.mentions, hasLength(49));
      expect(feed.activity.single.id, 'workflow');
      expect(session.queryFilterCounts, [4]);
    });

    test('a repeated 50th mention still fills its refill page', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('dm-live', 100, channel: 'dm-1'))
        ..seed(workflowDm('workflow', 800, channel: 'dm-2'))
        ..seed(message('quiet', 700, channel: 'channel-1', quiet: true))
        ..seed(message('repeated', 600, channel: 'channel-1', quiet: true));
      for (var i = 0; i < 48; i++) {
        session.seed(message('new-$i', 900 + i, channel: 'channel-1'));
      }
      for (var i = 0; i < 49; i++) {
        session.seed(message('old-$i', 500 + i, channel: 'channel-1'));
      }
      for (var i = 0; i < 29; i++) {
        session.seed(
          message(
            'dm-quiet-$i',
            200 + i,
            channel: 'dm-2',
            mention: false,
            quiet: true,
          ),
        );
      }
      final container = await watch(session);
      expect(
        container.read(activityProvider).requireValue.mentions.last.id,
        'dm-live',
      );

      // The pager stops at quiet, one hit before the exact mention window.
      // Its refill returns repeated plus 49 new hits, all newer than dm-live.
      session.queries.clear();
      session.failDmPages = true;
      final feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(session.queries, hasLength(3));
      expect(session.queries[1].single.extensions['before_id'], 'quiet');
      expect(feed.mentions.last.id, 'dm-live');
    });

    for (final displaced in [false, true]) {
      test('workflow DM leaves deletion covered by a '
          '${displaced ? "displaced 50th hit" : "short page"}', () async {
        // 49 channel mentions and an older DM mention, alone in its DM. The DM
        // window holds a workflow DM in another DM, whose owner attribution the
        // mention read never returns, and 29 agents-only DMs there, so the DM
        // read pages to the DM mention.
        final session = _RecordingSessionNotifier()
          ..seed(message('dm-gone', 100, channel: 'dm-1'))
          ..seed(workflowDm('workflow', 300, channel: 'dm-2'));
        for (var i = 0; i < 49; i++) {
          session.seed(message('new-$i', 900 + i, channel: 'channel-1'));
        }
        for (var i = 0; i < 29; i++) {
          session.seed(
            message(
              'dm-quiet-$i',
              200 + i,
              channel: 'dm-2',
              mention: false,
              quiet: true,
            ),
          );
        }
        final container = await watch(session);
        var feed = container.read(activityProvider).requireValue;
        expect(feed.mentions, hasLength(50));
        expect(feed.mentions.last.id, 'dm-gone');

        // The DM mention is deleted, and only the DM read's next page fails.
        // The pager ends at the workflow row (300). Even when the mention
        // page is full, its true last hit (50) covers the deletion (100).
        if (displaced) {
          session.seed(message('quiet', 50, channel: 'channel-1', quiet: true));
        }
        session.queries.clear();
        session
          ..unseed('dm-gone')
          ..failPages = true;
        feed = await refresh(container);
        expect(feed.complete, isFalse);
        expect(session.queries, hasLength(2));
        expect(session.queries.last.single.tags, contains('#h'));
        expect(feed.mentions, hasLength(49));
        expect(
          feed.mentions.map((item) => item.id),
          isNot(contains('dm-gone')),
        );
        expect(feed.activity.map((item) => item.id), ['workflow']);
      });
    }

    test('a DM-only event never moves the mention cursor', () async {
      // The mention window: one quiet and 49 real channel mentions. An
      // older addressed DM comes back only through the DM filter, and a
      // real channel mention sits between it and the window.
      final session = _RecordingSessionNotifier()
        ..seed(message('quiet', 1000, channel: 'channel-1', quiet: true))
        ..seed(message('gap', 500, channel: 'channel-1'))
        ..seed(message('dm-old', 100, channel: 'dm-1'));
      for (var i = 0; i < 49; i++) {
        session.seed(message('new-$i', 900 + i, channel: 'channel-1'));
      }
      final feed = await load(session);
      expect(feed.mentions.map((item) => item.id), contains('gap'));
    });
  });

  test(
    'refreshes the inbox projection when addressed activity arrives',
    () async {
      final session = _RecordingSessionNotifier();
      final container = ProviderContainer(
        overrides: [
          relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
          myPubkeyProvider.overrideWithValue('me_pk'),
          relaySessionProvider.overrideWith(() => session),
          channelsProvider.overrideWith(
            () => _FixedChannelsNotifier(const <Channel>[]),
          ),
        ],
      );
      addTearDown(container.dispose);

      await container.read(channelsProvider.future);
      await container.read(activityProvider.future);
      await _waitFor(
        () => session._subscriptions.any(
          (subscription) =>
              subscription.filter.tags['#p']?.contains('me_pk') == true,
        ),
      );
      expect(container.read(inboxItemsProvider), isEmpty);

      session.emit(
        const NostrEvent(
          id: 'live-mention',
          pubkey: 'other_pk',
          createdAt: 1_700_000_000,
          kind: 40002,
          tags: [
            ['p', 'me_pk'],
            ['h', 'channel-1'],
          ],
          content: 'Hello from the live relay',
          sig: '',
        ),
      );
      await _waitFor(
        () => container
            .read(inboxItemsProvider)
            .any((item) => item.id == 'live-mention'),
      );

      expect(container.read(inboxItemsProvider).single.id, 'live-mention');
    },
  );

  testWidgets(
    'authenticated shell resurfaces hidden DMs without opening Inbox',
    (tester) async {
      const self =
          '1111111111111111111111111111111111111111111111111111111111111111';
      const alice =
          '2222222222222222222222222222222222222222222222222222222222222222';
      const bob =
          '3333333333333333333333333333333333333333333333333333333333333333';
      final session = _RecordingSessionNotifier();
      final reopened = <List<String>>[];
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final container = ProviderContainer(
        overrides: [
          savedPrefsProvider.overrideWithValue(prefs),
          authProvider.overrideWith(_ShellAuth.new),
          ageSignalProvider.overrideWith(_ShellAge.new),
          relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
          myPubkeyProvider.overrideWithValue(self),
          relaySessionProvider.overrideWith(() => session),
          channelsProvider.overrideWith(
            () => _FixedChannelsNotifier(
              const <Channel>[],
              hiddenDmIds: const {'hidden-dm'},
            ),
          ),
          channelMembersProvider('hidden-dm').overrideWith(
            (ref) async => [
              ChannelMember(
                pubkey: self,
                role: 'member',
                joinedAt: DateTime(2026),
              ),
              ChannelMember(
                pubkey: alice,
                role: 'member',
                joinedAt: DateTime(2026),
              ),
              ChannelMember(
                pubkey: bob,
                role: 'member',
                joinedAt: DateTime(2026),
              ),
            ],
          ),
          dmResurfaceActionProvider.overrideWithValue((pubkeys) async {
            reopened.add(pubkeys);
            return 'hidden-dm';
          }),
        ],
      );
      addTearDown(container.dispose);

      await container.read(channelsProvider.future);
      await tester.pumpWidget(
        UncontrolledProviderScope(container: container, child: const App()),
      );
      for (var i = 0; i < 20; i++) {
        await tester.pump();
      }
      expect(find.byType(ActivityPage), findsNothing);
      expect(session.hiddenDmSubscriptionBatches, [
        ['hidden-dm'],
      ]);

      session.emit(
        const NostrEvent(
          id: 'hidden-dm-message',
          pubkey: alice,
          createdAt: 1_700_000_000,
          kind: EventKind.streamMessageV2,
          tags: [
            ['p', self],
            ['h', 'hidden-dm'],
          ],
          content: 'Hello again',
          sig: '',
        ),
      );

      for (var i = 0; i < 20 && reopened.isEmpty; i++) {
        await tester.pump();
      }
      expect(reopened, [
        [alice, bob],
      ]);
      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
    },
  );

  test(
    'queues a hidden DM message until channel discovery completes',
    () async {
      const self =
          '1111111111111111111111111111111111111111111111111111111111111111';
      const alice =
          '2222222222222222222222222222222222222222222222222222222222222222';
      final session = _RecordingSessionNotifier();
      late _DeferredChannelsNotifier channels;
      final reopened = <List<String>>[];
      final container = ProviderContainer(
        overrides: [
          relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
          myPubkeyProvider.overrideWithValue(self),
          relaySessionProvider.overrideWith(() => session),
          channelsProvider.overrideWith(
            () => channels = _DeferredChannelsNotifier(
              hiddenDmIds: const {'hidden-dm'},
            ),
          ),
          channelMembersProvider('hidden-dm').overrideWith(
            (ref) async => [
              ChannelMember(
                pubkey: self,
                role: 'member',
                joinedAt: DateTime(2026),
              ),
              ChannelMember(
                pubkey: alice,
                role: 'member',
                joinedAt: DateTime(2026),
              ),
            ],
          ),
          dmResurfaceActionProvider.overrideWithValue((pubkeys) async {
            reopened.add(pubkeys);
            return 'hidden-dm';
          }),
        ],
      );
      addTearDown(container.dispose);

      container.read(channelsProvider);
      await container.read(activityProvider.future);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      session.emit(
        const NostrEvent(
          id: 'hidden-dm-during-discovery',
          pubkey: alice,
          createdAt: 1_700_000_000,
          kind: EventKind.streamMessageV2,
          tags: [
            ['p', self],
            ['h', 'hidden-dm'],
          ],
          content: 'Hello during startup',
          sig: '',
        ),
      );
      expect(reopened, isEmpty);

      channels.complete(const <Channel>[]);
      await container.read(channelsProvider.future);
      await _waitFor(() => reopened.isNotEmpty);
      expect(reopened, [
        [alice],
      ]);
    },
  );

  test('a concurrent follower survives a failed in-flight reopen', () async {
    const self =
        '1111111111111111111111111111111111111111111111111111111111111111';
    const alice =
        '2222222222222222222222222222222222222222222222222222222222222222';
    final session = _RecordingSessionNotifier();
    final reopenAttempts = <List<String>>[];
    final firstReopenGate = Completer<void>();
    var reopenCalls = 0;
    final container = ProviderContainer(
      overrides: [
        relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
        myPubkeyProvider.overrideWithValue(self),
        relaySessionProvider.overrideWith(() => session),
        channelsProvider.overrideWith(
          () => _FixedChannelsNotifier(
            const <Channel>[],
            hiddenDmIds: const {'hidden-dm'},
          ),
        ),
        channelMembersProvider('hidden-dm').overrideWith(
          (ref) async => [
            ChannelMember(
              pubkey: self,
              role: 'member',
              joinedAt: DateTime(2026),
            ),
            ChannelMember(
              pubkey: alice,
              role: 'member',
              joinedAt: DateTime(2026),
            ),
          ],
        ),
        dmResurfaceActionProvider.overrideWithValue((pubkeys) async {
          reopenCalls += 1;
          reopenAttempts.add(pubkeys);
          if (reopenCalls == 1) {
            // Hold the first attempt open so the follower coalesces into it,
            // then fail it — the follower must not be silently dropped.
            await firstReopenGate.future;
            throw StateError('transient reopen failure');
          }
          return 'hidden-dm';
        }),
      ],
    );
    addTearDown(container.dispose);

    await container.read(channelsProvider.future);
    await container.read(activityProvider.future);
    await Future<void>.delayed(const Duration(milliseconds: 10));

    NostrEvent hiddenDmEvent(String id) => NostrEvent(
      id: id,
      pubkey: alice,
      createdAt: 1_700_000_000,
      kind: EventKind.streamMessageV2,
      tags: const [
        ['p', self],
        ['h', 'hidden-dm'],
      ],
      content: 'Hello again',
      sig: '',
    );

    session.emit(hiddenDmEvent('message-a'));
    await _waitFor(() => reopenCalls == 1);
    // Follower arrives while attempt A is in flight → coalesced for retry.
    session.emit(hiddenDmEvent('message-b'));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    firstReopenGate.complete();

    await _waitFor(() => reopenCalls >= 2);
    expect(reopenAttempts, [
      [alice],
      [alice],
    ]);
  });

  test(
    'a follower on a rebuilt subscription reopens after the old attempt retires',
    () async {
      const self =
          '1111111111111111111111111111111111111111111111111111111111111111';
      const alice =
          '2222222222222222222222222222222222222222222222222222222222222222';
      final session = _RecordingSessionNotifier();
      final reopenAttempts = <String>[];
      final gateA = Completer<void>();
      final gateB = Completer<void>();
      var reopenCalls = 0;
      final container = ProviderContainer(
        overrides: [
          relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
          myPubkeyProvider.overrideWithValue(self),
          relaySessionProvider.overrideWith(() => session),
          channelsProvider.overrideWith(
            () => _FixedChannelsNotifier(
              const <Channel>[],
              hiddenDmIds: const {'hidden-dm'},
            ),
          ),
          channelMembersProvider('hidden-dm').overrideWith(
            (ref) async => [
              ChannelMember(
                pubkey: self,
                role: 'member',
                joinedAt: DateTime(2026),
              ),
              ChannelMember(
                pubkey: alice,
                role: 'member',
                joinedAt: DateTime(2026),
              ),
            ],
          ),
          dmResurfaceActionProvider.overrideWithValue((pubkeys) async {
            final call = ++reopenCalls;
            reopenAttempts.add(pubkeys.single);
            // Suspend attempt A (call 1, old generation) and attempt B (call 2,
            // new generation) so both are in flight simultaneously: A must
            // retire while B's entry still occupies the pending map. B's first
            // attempt then fails so its retry loop drains the coalesced
            // follower C as call 3.
            if (call == 1) await gateA.future;
            if (call == 2) {
              await gateB.future;
              throw StateError('transient reopen failure');
            }
            return 'hidden-dm';
          }),
        ],
      );
      addTearDown(container.dispose);

      await container.read(channelsProvider.future);
      await container.read(activityProvider.future);
      await Future<void>.delayed(const Duration(milliseconds: 10));

      NostrEvent hiddenDmEvent(String id) => NostrEvent(
        id: id,
        pubkey: alice,
        createdAt: 1_700_000_000,
        kind: EventKind.streamMessageV2,
        tags: const [
          ['p', self],
          ['h', 'hidden-dm'],
        ],
        content: 'Hello again',
        sig: '',
      );

      // Attempt A starts on generation N and suspends inside the reopen.
      session.emit(hiddenDmEvent('message-a'));
      await _waitFor(() => reopenCalls == 1);

      // Activity rebuilds (generation N+1). Follower B lands on the replacement
      // subscription: A's entry belongs to the old generation, so B does not
      // coalesce — it installs its own entry and starts a second attempt, which
      // suspends. A and B are now both in flight.
      container.invalidate(activityProvider);
      await container.read(activityProvider.future);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      session.emit(hiddenDmEvent('message-b'));
      await _waitFor(() => reopenCalls == 2);

      // A retires while B is still pending. Its instance-checked cleanup must
      // leave B's entry in the map; unconditional removal would evict B's live
      // entry here.
      gateA.complete();
      await Future<void>.delayed(const Duration(milliseconds: 10));

      // Follower C arrives on the current generation. Because B's entry is still
      // present, C coalesces into it (no new attempt). With unconditional
      // cleanup, A would have evicted B's entry and C would wrongly start a
      // third overlapping attempt.
      session.emit(hiddenDmEvent('message-c'));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(reopenCalls, 2);

      // Releasing B fails its first attempt; the coalesced follower C drives one
      // retry, which succeeds as the third reopen.
      gateB.complete();
      await _waitFor(() => reopenCalls == 3);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(reopenAttempts, [alice, alice, alice]);
    },
  );

  test('a suspended membership read cannot mutate a rebuilt scope', () async {
    const self =
        '1111111111111111111111111111111111111111111111111111111111111111';
    const alice =
        '2222222222222222222222222222222222222222222222222222222222222222';
    final session = _RecordingSessionNotifier();
    final membersRequested = Completer<void>();
    final membersGate = Completer<List<ChannelMember>>();
    var reopenCount = 0;
    final container = ProviderContainer(
      overrides: [
        relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
        myPubkeyProvider.overrideWithValue(self),
        relaySessionProvider.overrideWith(() => session),
        channelsProvider.overrideWith(
          () => _FixedChannelsNotifier(
            const <Channel>[],
            hiddenDmIds: const {'hidden-dm'},
          ),
        ),
        channelMembersProvider('hidden-dm').overrideWith((ref) {
          if (!membersRequested.isCompleted) membersRequested.complete();
          return membersGate.future;
        }),
        dmResurfaceActionProvider.overrideWithValue((pubkeys) async {
          reopenCount += 1;
          return 'hidden-dm';
        }),
      ],
    );
    addTearDown(container.dispose);

    await container.read(channelsProvider.future);
    await container.read(activityProvider.future);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    session.emit(
      const NostrEvent(
        id: 'hidden-dm-stale-message',
        pubkey: alice,
        createdAt: 1_700_000_000,
        kind: EventKind.streamMessageV2,
        tags: [
          ['p', self],
          ['h', 'hidden-dm'],
        ],
        content: 'Hello again',
        sig: '',
      ),
    );
    await membersRequested.future;
    container.invalidate(activityProvider);
    await container.read(activityProvider.future);
    membersGate.complete([
      ChannelMember(pubkey: self, role: 'member', joinedAt: DateTime(2026)),
      ChannelMember(pubkey: alice, role: 'member', joinedAt: DateTime(2026)),
    ]);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(reopenCount, 0);
  });

  test(
    'serializes live refreshes and catches up events queued mid-fetch',
    () async {
      final session = _RecordingSessionNotifier();
      final container = ProviderContainer(
        overrides: [
          relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
          myPubkeyProvider.overrideWithValue('me_pk'),
          relaySessionProvider.overrideWith(() => session),
          channelsProvider.overrideWith(
            () => _FixedChannelsNotifier(const <Channel>[]),
          ),
        ],
      );
      addTearDown(container.dispose);

      await container.read(channelsProvider.future);
      await container.read(activityProvider.future);
      await Future<void>.delayed(const Duration(milliseconds: 10));

      session.mentionFetchGate = Completer<void>();
      session.emit(_mentionEvent('live-one', 1_700_000_001));
      await _waitFor(() => session.activeMentionFetches == 1);

      session.emit(_mentionEvent('live-two', 1_700_000_002));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(session.maxActiveMentionFetches, 1);

      session.mentionFetchGate!.complete();
      await _waitFor(() => session.mentionFetchCount >= 3);
      await _waitFor(() => container.read(inboxItemsProvider).length == 2);

      expect(session.maxActiveMentionFetches, 1);
      expect(
        container.read(inboxItemsProvider).map((item) => item.id),
        containsAll(['live-one', 'live-two']),
      );
    },
  );

  test('serializes manual and live inbox refreshes', () async {
    final session = _RecordingSessionNotifier();
    final container = ProviderContainer(
      overrides: [
        relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
        myPubkeyProvider.overrideWithValue('me_pk'),
        relaySessionProvider.overrideWith(() => session),
        channelsProvider.overrideWith(
          () => _FixedChannelsNotifier(const <Channel>[]),
        ),
      ],
    );
    addTearDown(container.dispose);

    await container.read(channelsProvider.future);
    await container.read(activityProvider.future);
    await Future<void>.delayed(const Duration(milliseconds: 10));

    session.mentionFetchGate = Completer<void>();
    final manualRefresh = container.read(activityProvider.notifier).refresh();
    await _waitFor(() => session.activeMentionFetches == 1);

    session.emit(_mentionEvent('live-during-manual', 1_700_000_003));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(session.maxActiveMentionFetches, 1);

    session.mentionFetchGate!.complete();
    await manualRefresh;
    await _waitFor(() => session.mentionFetchCount >= 3);
    await _waitFor(
      () =>
          container.read(inboxItemsProvider).single.id == 'live-during-manual',
    );

    expect(session.maxActiveMentionFetches, 1);
  });

  test('recovers a live refresh through websocket history fallback', () async {
    final session = _RecordingSessionNotifier()
      ..seed(_mentionEvent('existing', 1_700_000_001));
    final container = ProviderContainer(
      overrides: [
        relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
        myPubkeyProvider.overrideWithValue('me_pk'),
        relaySessionProvider.overrideWith(() => session),
        channelsProvider.overrideWith(
          () => _FixedChannelsNotifier(const <Channel>[]),
        ),
      ],
    );
    addTearDown(container.dispose);

    await container.read(channelsProvider.future);
    await container.read(activityProvider.future);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(container.read(inboxItemsProvider).single.id, 'existing');

    session.failNextMentionFetch = true;
    session.emit(_mentionEvent('newer', 1_700_000_002));
    await _waitFor(() => session.mentionFetchCount >= 2);
    await Future<void>.delayed(const Duration(milliseconds: 10));

    expect(
      container.read(inboxItemsProvider).map((item) => item.id),
      containsAll(['existing', 'newer']),
    );
  });

  test('a muted DM stays in the DM history read and live feeds', () async {
    final session = _RecordingSessionNotifier();
    final container = ProviderContainer(
      overrides: [
        relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
        myPubkeyProvider.overrideWithValue('me_pk'),
        relaySessionProvider.overrideWith(() => session),
        channelsProvider.overrideWith(
          () => _FixedChannelsNotifier(
            [_dmChannel('dm-open'), _dmChannel('dm-muted')],
            hiddenDmIds: const {'hidden-open', 'hidden-muted'},
          ),
        ),
        channelMutesProvider.overrideWith(
          () => _MutedDms(const {'dm-muted', 'hidden-muted'}),
        ),
      ],
    );
    addTearDown(container.dispose);

    await container.read(channelsProvider.future);
    await container.read(activityProvider.future);
    await _waitFor(() => session.hiddenDmSubscriptionBatches.isNotEmpty);

    // Muting is judged where Activity is read, so the feed keeps holding a
    // muted DM's messages and unmuting needs no new read.
    expect(session.dmQueries, [
      ['dm-open', 'dm-muted'],
    ]);
    expect(session.visibleDmSubscriptionBatches, [
      ['dm-open', 'dm-muted'],
    ]);
    // A muted hidden DM stays subscribed, so a mention can still resurface it
    // on a relay that sends no visibility snapshot for a new message.
    expect(session.hiddenDmSubscriptionBatches, [
      ['hidden-open', 'hidden-muted'],
    ]);
  });

  test(
    'a muted hidden DM resurfaces only for a message that tags you',
    () async {
      final session = _RecordingSessionNotifier();
      final reopened = <List<String>>[];
      final container = ProviderContainer(
        overrides: [
          relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
          myPubkeyProvider.overrideWithValue(_hexMe),
          relaySessionProvider.overrideWith(() => session),
          channelsProvider.overrideWith(
            () => _FixedChannelsNotifier(
              const <Channel>[],
              hiddenDmIds: const {'hidden-muted'},
            ),
          ),
          channelMutesProvider.overrideWith(
            () => _MutedDms(const {'hidden-muted'}),
          ),
          channelMembersProvider('hidden-muted').overrideWith(
            (ref) async => [
              ChannelMember(
                pubkey: _hexMe,
                role: 'member',
                joinedAt: DateTime(2026),
              ),
              ChannelMember(
                pubkey: _hexAlice,
                role: 'member',
                joinedAt: DateTime(2026),
              ),
            ],
          ),
          dmResurfaceActionProvider.overrideWithValue((pubkeys) async {
            reopened.add(pubkeys);
            return 'hidden-muted';
          }),
        ],
      );
      addTearDown(container.dispose);

      await container.read(channelsProvider.future);
      await container.read(activityProvider.future);
      await _waitFor(() => session.hiddenDmSubscriptionBatches.isNotEmpty);

      NostrEvent message(String id, {bool tagged = false}) => NostrEvent(
        id: id,
        pubkey: _hexAlice,
        createdAt: 1_700_000_000,
        kind: EventKind.streamMessageV2,
        tags: [
          if (tagged) ['p', _hexMe],
          ['h', 'hidden-muted'],
        ],
        content: 'hi',
        sig: '',
      );

      session.emit(message('plain'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(reopened, isEmpty);

      session.emit(message('mention', tagged: true));
      await _waitFor(() => reopened.isNotEmpty);
      expect(reopened.single, [_hexAlice]);
    },
  );

  test('an unmuted hidden DM resurfaces for a reply in a thread you '
      'unfollowed, as on main', () async {
    final root = 'f' * 64;
    final session = _RecordingSessionNotifier();
    final reopened = <List<String>>[];
    final container = ProviderContainer(
      overrides: [
        relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
        myPubkeyProvider.overrideWithValue(_hexMe),
        relaySessionProvider.overrideWith(() => session),
        channelsProvider.overrideWith(
          () => _FixedChannelsNotifier(
            const <Channel>[],
            hiddenDmIds: const {'hidden-open'},
          ),
        ),
        channelMutesProvider.overrideWith(() => _MutedDms(const {})),
        threadFollowsProvider.overrideWith(() => _UnfollowedRoots({root})),
        channelMembersProvider('hidden-open').overrideWith(
          (ref) async => [
            ChannelMember(
              pubkey: _hexMe,
              role: 'member',
              joinedAt: DateTime(2026),
            ),
            ChannelMember(
              pubkey: _hexAlice,
              role: 'member',
              joinedAt: DateTime(2026),
            ),
          ],
        ),
        dmResurfaceActionProvider.overrideWithValue((pubkeys) async {
          reopened.add(pubkeys);
          return 'hidden-open';
        }),
      ],
    );
    addTearDown(container.dispose);

    await container.read(channelsProvider.future);
    await container.read(activityProvider.future);
    await _waitFor(() => session.hiddenDmSubscriptionBatches.isNotEmpty);

    session.emit(
      NostrEvent(
        id: 'unfollowed-reply',
        pubkey: _hexAlice,
        createdAt: 1_700_000_000,
        kind: EventKind.streamMessageV2,
        tags: [
          ['h', 'hidden-open'],
          ['e', root, '', 'root'],
          ['e', root, '', 'reply'],
        ],
        content: 'hi',
        sig: '',
      ),
    );
    await _waitFor(() => reopened.isNotEmpty);
    expect(reopened.single, [_hexAlice]);
  });

  test('a mute quiets Activity without reading it again, and unmuting brings '
      'it back', () async {
    final session = _RecordingSessionNotifier();
    final mutes = _MutedDms(const {});
    final container = ProviderContainer(
      overrides: [
        relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
        myPubkeyProvider.overrideWithValue('me_pk'),
        relaySessionProvider.overrideWith(() => session),
        channelsProvider.overrideWith(
          () => _FixedChannelsNotifier([_dmChannel('dm-1')]),
        ),
        channelMutesProvider.overrideWith(() => mutes),
      ],
    );
    addTearDown(container.dispose);
    session
      ..seed(_mentionEvent('kept', 1_700_000_000))
      ..seed(
        NostrEvent(
          id: 'dm-plain',
          pubkey: 'other_pk',
          createdAt: 1_700_000_001,
          kind: 9,
          tags: const [
            ['h', 'dm-1'],
          ],
          content: 'plain DM',
          sig: '',
        ),
      );

    await container.read(channelsProvider.future);
    container.listen(activityProvider, (_, _) {});
    container.listen(inboxItemsProvider, (_, _) {});
    await container.read(activityProvider.future);
    Set<String> inbox() =>
        container.read(inboxItemsProvider).map((item) => item.id).toSet();
    expect(inbox(), {'kept', 'dm-plain'});
    final reads = session.mentionFetchCount;
    final dmReads = session.dmQueries.length;

    mutes.set(const {'dm-1'});
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(inbox(), {'kept'});

    mutes.set(const {});
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(inbox(), {'kept', 'dm-plain'});
    expect(session.mentionFetchCount, reads);
    expect(session.dmQueries, hasLength(dmReads));

    // A read that fails in part publishes what it returned, marked
    // incomplete, and keeps the latest rows of the sources that failed. An
    // approval you acted on (its source loaded without it) does not come
    // back, and nothing accumulates.
    session.seed(
      NostrEvent(
        id: 'approval',
        pubkey: 'other_pk',
        createdAt: 1_700_000_002,
        kind: 46010,
        tags: const [
          ['p', 'me_pk'],
        ],
        content: 'approve?',
        sig: '',
      ),
    );
    await container.read(activityProvider.notifier).refresh();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(inbox(), {'approval', 'kept', 'dm-plain'});

    session
      ..unseed('approval')
      ..failDmHistory = true;
    for (var i = 0; i < 3; i++) {
      await container.read(activityProvider.notifier).refresh();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(inbox(), {'kept', 'dm-plain'});
      final feed = container.read(activityProvider).requireValue;
      expect(feed.complete, isFalse);
      expect(feed.needsAction, isEmpty);
      expect(feed.mentions, hasLength(1));
      expect(feed.activity, hasLength(1));
    }

    // The next full read is complete again.
    session.failDmHistory = false;
    await container.read(activityProvider.notifier).refresh();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(inbox(), {'kept', 'dm-plain'});
    expect(container.read(activityProvider).value?.complete, isTrue);
  });

  test(
    'following a thread in a muted DM lets its reply into Activity',
    () async {
      final root = 'f' * 64;
      final session = _RecordingSessionNotifier();
      final follows = _SettableFollows();
      final container = ProviderContainer(
        overrides: [
          relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
          myPubkeyProvider.overrideWithValue('me_pk'),
          relaySessionProvider.overrideWith(() => session),
          channelsProvider.overrideWith(
            () => _FixedChannelsNotifier([_dmChannel('dm-1')]),
          ),
          channelMutesProvider.overrideWith(() => _MutedDms(const {'dm-1'})),
          threadFollowsProvider.overrideWith(() => follows),
        ],
      );
      addTearDown(container.dispose);
      session.seed(
        NostrEvent(
          id: 'thread-reply',
          pubkey: 'other_pk',
          createdAt: 1_700_000_001,
          kind: 9,
          tags: [
            ['h', 'dm-1'],
            ['e', root, '', 'root'],
            ['e', root, '', 'reply'],
          ],
          content: 'reply',
          sig: '',
        ),
      );

      await container.read(channelsProvider.future);
      container.listen(activityProvider, (_, _) {});
      container.listen(inboxItemsProvider, (_, _) {});
      await container.read(activityProvider.future);
      Set<String> inbox() =>
          container.read(inboxItemsProvider).map((item) => item.id).toSet();
      expect(inbox(), isEmpty);

      // The real channel list republishes on a follow change (see
      // channels_provider_follow_cases); this fixed list does it by hand.
      follows.follow(root);
      (container.read(channelsProvider.notifier) as _FixedChannelsNotifier)
          .republish();
      await Future<void>.delayed(Duration.zero);
      expect(inbox(), {'thread-reply'});
    },
  );

  group('hidden-DM subscription batching', () {
    const self =
        '1111111111111111111111111111111111111111111111111111111111111111';

    Set<String> hiddenIds(int count) => {
      for (var i = 0; i < count; i++) 'dm-${i.toString().padLeft(4, '0')}',
    };

    ProviderContainer containerFor(
      _RecordingSessionNotifier session,
      Set<String> hidden,
    ) => ProviderContainer(
      overrides: [
        relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
        myPubkeyProvider.overrideWithValue(self),
        relaySessionProvider.overrideWith(() => session),
        channelsProvider.overrideWith(
          () => _FixedChannelsNotifier(const <Channel>[], hiddenDmIds: hidden),
        ),
      ],
    );

    test(
      '128 hidden DMs register a single subscription within the cap',
      () async {
        final session = _RecordingSessionNotifier();
        final container = containerFor(session, hiddenIds(128));
        addTearDown(container.dispose);

        await container.read(channelsProvider.future);
        await container.read(activityProvider.future);
        await _waitFor(() => session.hiddenDmSubscriptionBatches.isNotEmpty);

        final batches = session.hiddenDmSubscriptionBatches;
        expect(batches, hasLength(1));
        expect(batches.single, hasLength(128));
      },
    );

    test(
      '129 hidden DMs split into two subscriptions, both within the cap',
      () async {
        final session = _RecordingSessionNotifier();
        final container = containerFor(session, hiddenIds(129));
        addTearDown(container.dispose);

        await container.read(channelsProvider.future);
        await container.read(activityProvider.future);
        await _waitFor(() => session.hiddenDmSubscriptionBatches.length == 2);

        final batches = session.hiddenDmSubscriptionBatches;
        expect(batches.map((batch) => batch.length), [128, 1]);
        final all = batches.expand((batch) => batch).toSet();
        expect(all, hasLength(129));
        for (final batch in batches) {
          expect(batch.length, lessThanOrEqualTo(128));
        }
      },
    );

    test('activity on the final batch resurfaces its DM', () async {
      const alice =
          '2222222222222222222222222222222222222222222222222222222222222222';
      final hidden = hiddenIds(129);
      final target = 'dm-0128';
      final session = _RecordingSessionNotifier();
      final reopened = <List<String>>[];
      final container = ProviderContainer(
        overrides: [
          relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
          myPubkeyProvider.overrideWithValue(self),
          relaySessionProvider.overrideWith(() => session),
          channelsProvider.overrideWith(
            () =>
                _FixedChannelsNotifier(const <Channel>[], hiddenDmIds: hidden),
          ),
          channelMembersProvider(target).overrideWith(
            (ref) async => [
              ChannelMember(
                pubkey: self,
                role: 'member',
                joinedAt: DateTime(2026),
              ),
              ChannelMember(
                pubkey: alice,
                role: 'member',
                joinedAt: DateTime(2026),
              ),
            ],
          ),
          dmResurfaceActionProvider.overrideWithValue((pubkeys) async {
            reopened.add(pubkeys);
            return target;
          }),
        ],
      );
      addTearDown(container.dispose);

      await container.read(channelsProvider.future);
      await container.read(activityProvider.future);
      await _waitFor(() => session.hiddenDmSubscriptionBatches.length == 2);

      // The target lives only in the second batch; delivering it exercises
      // that batch's live subscription.
      session.emit(
        NostrEvent(
          id: 'final-batch-message',
          pubkey: alice,
          createdAt: 1_700_000_000,
          kind: EventKind.streamMessageV2,
          tags: [
            ['p', self],
            ['h', target],
          ],
          content: 'Hello again',
          sig: '',
        ),
      );

      await _waitFor(() => reopened.isNotEmpty);
      expect(reopened.single, [alice]);
    });

    test('a batch subscription failure does not abort later batches', () async {
      final session = _RecordingSessionNotifier()
        ..failNextHiddenSubscribe = true;
      final container = containerFor(session, hiddenIds(129));
      addTearDown(container.dispose);

      await container.read(channelsProvider.future);
      await container.read(activityProvider.future);
      // The first batch throws; the loop continues and registers the second.
      await _waitFor(() => session.hiddenDmSubscriptionBatches.isNotEmpty);

      final batches = session.hiddenDmSubscriptionBatches;
      expect(batches, hasLength(1));
      expect(batches.single, hasLength(1));
    });

    test('teardown during batch-1 setup self-disposes batch 1 and never starts '
        'batch 2', () async {
      final session = _RecordingSessionNotifier()
        ..hiddenSubscribeGatesByCall[0] = Completer<void>();
      final container = containerFor(session, hiddenIds(129));

      await container.read(channelsProvider.future);
      await container.read(activityProvider.future);
      // Batch 1's REQ is parked in flight; batch 2 has not been requested.
      await _waitFor(() => session.hiddenSubscribeCallCount == 1);

      // Supersede this generation mid-setup, then let batch 1's REQ resolve.
      container.dispose();
      session.hiddenSubscribeGatesByCall[0]!.complete();

      // Batch 1 resolves stale and self-disposes; batch 2 is never requested.
      await _waitFor(() => session.hiddenUnsubscribeCount == 1);
      expect(session.hiddenUnsubscribeCount, 1);
      expect(session.hiddenSubscribeCallCount, 1);
      expect(session.hiddenDmSubscriptionBatches, isEmpty);
    });

    test(
      'teardown after batch 1 settles while batch 2 is pending tears down both',
      () async {
        final session = _RecordingSessionNotifier()
          ..hiddenSubscribeGatesByCall[1] = Completer<void>();
        final container = containerFor(session, hiddenIds(129));

        await container.read(channelsProvider.future);
        await container.read(activityProvider.future);
        // Batch 1 has settled and registered; batch 2's REQ is parked in flight.
        await _waitFor(() => session.hiddenSubscribeCallCount == 2);
        expect(session.hiddenDmSubscriptionBatches, hasLength(1));

        // Supersede this generation with batch 2 pending, then let it resolve.
        container.dispose();
        session.hiddenSubscribeGatesByCall[1]!.complete();

        // Batch 2 resolves stale and disposes itself plus the settled batch 1.
        await _waitFor(() => session.hiddenUnsubscribeCount == 2);
        expect(session.hiddenUnsubscribeCount, 2);
        expect(session.hiddenDmSubscriptionBatches, isEmpty);
      },
    );

    test(
      '129 visible DMs batch under the cap and hidden activity still resurfaces',
      () async {
        // An over-cap visible-DM set previously rejected as one REQ, aborting
        // the whole live setup — so the hidden batches never registered and
        // resurfacing silently died. Batching the visible set keeps every REQ
        // within the cap and leaves the hidden subscription intact.
        const alice =
            '2222222222222222222222222222222222222222222222222222222222222222';
        final visibleChannels = [
          for (var i = 0; i < 129; i++)
            _dmChannel('visible-${i.toString().padLeft(4, '0')}'),
        ];
        const hiddenTarget = 'hidden-dm';
        final session = _RecordingSessionNotifier();
        final reopened = <List<String>>[];
        final container = ProviderContainer(
          overrides: [
            relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
            myPubkeyProvider.overrideWithValue(self),
            relaySessionProvider.overrideWith(() => session),
            channelsProvider.overrideWith(
              () => _FixedChannelsNotifier(
                visibleChannels,
                hiddenDmIds: const {hiddenTarget},
              ),
            ),
            channelMembersProvider(hiddenTarget).overrideWith(
              (ref) async => [
                ChannelMember(
                  pubkey: self,
                  role: 'member',
                  joinedAt: DateTime(2026),
                ),
                ChannelMember(
                  pubkey: alice,
                  role: 'member',
                  joinedAt: DateTime(2026),
                ),
              ],
            ),
            dmResurfaceActionProvider.overrideWithValue((pubkeys) async {
              reopened.add(pubkeys);
              return hiddenTarget;
            }),
          ],
        );
        addTearDown(container.dispose);

        await container.read(channelsProvider.future);
        await container.read(activityProvider.future);
        await _waitFor(() => session.hiddenDmSubscriptionBatches.isNotEmpty);

        // Every visible-DM REQ stays within the cap, split 128 + 1.
        final visibleBatches = session.visibleDmSubscriptionBatches;
        expect(visibleBatches.map((batch) => batch.length), [128, 1]);
        expect(visibleBatches.expand((batch) => batch).toSet(), hasLength(129));
        // The hidden subscription registered despite the over-cap visible set.
        expect(session.hiddenDmSubscriptionBatches, hasLength(1));

        // Hidden activity still resurfaces its DM.
        session.emit(
          NostrEvent(
            id: 'hidden-message',
            pubkey: alice,
            createdAt: 1_700_000_000,
            kind: EventKind.streamMessageV2,
            tags: [
              ['p', self],
              ['h', hiddenTarget],
            ],
            content: 'Hello again',
            sig: '',
          ),
        );

        await _waitFor(() => reopened.isNotEmpty);
        expect(reopened.single, [alice]);
      },
    );
  });
}

class _FixedChannelsNotifier extends ChannelsNotifier {
  final List<Channel> channels;
  final Set<String> _hiddenDmIds;

  _FixedChannelsNotifier(this.channels, {Set<String> hiddenDmIds = const {}})
    : _hiddenDmIds = hiddenDmIds;

  @override
  bool get hasLoaded => true;

  @override
  Set<String> get hiddenDmIds => _hiddenDmIds;

  @override
  Future<List<Channel>> build() async => channels;

  /// Publishes the same list again, as a follow change does.
  void republish() => state = state.whenData(List<Channel>.of);
}

class _DeferredChannelsNotifier extends ChannelsNotifier {
  _DeferredChannelsNotifier({required Set<String> hiddenDmIds})
    : _hiddenDmIds = hiddenDmIds;

  final Set<String> _hiddenDmIds;
  final _gate = Completer<List<Channel>>();
  bool _hasLoaded = false;

  @override
  bool get hasLoaded => _hasLoaded;

  @override
  Set<String> get hiddenDmIds => _hiddenDmIds;

  @override
  Future<List<Channel>> build() => _gate.future;

  void complete(List<Channel> channels) {
    _hasLoaded = true;
    _gate.complete(channels);
  }
}

class _ShellAuth extends AuthNotifier {
  @override
  Future<AuthState> build() async =>
      const AuthState(status: AuthStatus.authenticated);
}

class _ShellAge extends AgeSignalNotifier {
  @override
  AgeSignalState build() => AgeSignalState.allowed;
  @override
  Future<void> request() async {}
}

class _MutedDms extends ChannelMutesNotifier {
  _MutedDms(this.muted);
  final Set<String> muted;

  @override
  ChannelMutesState build() => _state(muted);

  void set(Set<String> next) => state = _state(next);

  static ChannelMutesState _state(Set<String> muted) => ChannelMutesState(
    isReady: true,
    store: ChannelMuteStore(
      channels: {
        for (final id in muted) id: ChannelMuteEntry(muted: true, updatedAt: 1),
      },
    ),
  );
}

class _SettableFollows extends ThreadFollowsNotifier {
  @override
  ThreadFollowsState build() => const ThreadFollowsState(incomplete: false);

  void follow(String root) =>
      state = ThreadFollowsState(followedRootIds: {root}, incomplete: false);
}

class _UnfollowedRoots extends ThreadFollowsNotifier {
  _UnfollowedRoots(this.rootIds);
  final Set<String> rootIds;

  @override
  ThreadFollowsState build() =>
      ThreadFollowsState(unfollowedRootIds: rootIds, incomplete: false);
}

/// A channel list a test can replace after the first read.
ProviderContainer _quietContainer(
  _RecordingSessionNotifier session,
  String agent,
  List<String> channelIds, {
  bool readReady = false,
}) {
  final container = ProviderContainer(
    overrides: [
      if (readReady) readStateProvider.overrideWith(_ReadyReads.new),
      relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
      myPubkeyProvider.overrideWithValue('me_pk'),
      relaySessionProvider.overrideWith(() => session),
      channelsProvider.overrideWith(
        () => _CaughtUpChannels([
          for (final id in channelIds)
            Channel(
              id: id,
              name: id,
              channelType: 'stream',
              visibility: 'open',
              description: '',
              createdBy: 'x',
              createdAt: DateTime(2025),
              memberCount: 2,
              isMember: true,
            ),
        ]),
      ),
      quietAgentScopesProvider.overrideWith(_QuietScopes.new),
      knownAgentPubkeysProvider.overrideWithValue({agent}),
      userCacheProvider.overrideWith(_NoProfiles.new),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

class _CaughtUpChannels extends _FixedChannelsNotifier {
  _CaughtUpChannels(super.channels);

  @override
  Future<void> waitForUnreadCatchUp() async {}
}

class _ReadyReads extends ReadStateNotifier {
  @override
  ReadStateState build() => const ReadStateState(
    isReady: true,
    pubkey: 'me_pk',
    contexts: {},
    version: 1,
  );
}

class _ListedChannelsNotifier extends _FixedChannelsNotifier {
  _ListedChannelsNotifier(super.channels);

  void list(List<Channel> channels) => state = AsyncData(channels);
}

class _QuietScopes extends QuietAgentScopesNotifier {
  @override
  QuietAgentScopes build() => QuietAgentScopes.none;

  void set(QuietAgentScopes scopes) => state = scopes;
}

class _NoProfiles extends UserCacheNotifier {
  @override
  Map<String, UserProfile> build() => const {};
}

class _LinkedLookups extends _NoProfiles {
  final requested = <String>[];

  @override
  void requestInBackground(Iterable<String> pubkeys) =>
      requested.addAll(pubkeys);
}
