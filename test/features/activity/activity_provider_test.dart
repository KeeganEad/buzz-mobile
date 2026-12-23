import 'package:buzz/app.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_thread_carry.dart';
import 'package:buzz/features/activity/activity_page.dart';
import 'package:buzz/features/age_gate/age_signal_provider.dart';
import 'package:buzz/shared/auth/auth.dart';
import 'package:buzz/shared/theme/theme_provider.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'dart:async';
import 'package:clock/clock.dart';

import 'package:buzz/features/activity/activity_provider.dart';
import 'package:buzz/features/activity/inbox_local_state_provider.dart';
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

part 'activity_carry_cases.dart';
part 'activity_provider_fallback.dart';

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

  /// Runs before each page read past a window, on both transports; a throw
  /// fails that read.
  void Function(NostrFilter filter)? onPage;

  /// What a first [fetchHistory] read (no `until`) delivers, given the
  /// stored rows it matched: live events can arrive among them before EOSE.
  List<NostrEvent> Function(NostrFilter filter, List<NostrEvent> stored)?
  deliverHistory;

  /// Runs before a [queryRelay] batch selects each filter's rows, as the
  /// bridge reads them one after another.
  void Function(NostrFilter filter)? beforeWindow;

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

  /// Fails, on both transports, every read asking for any of these kinds.
  Set<int> failKinds = {};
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
    if (filter.until != null) onPage?.call(filter);
    if (failHistory) throw StateError('relay unavailable');
    if (filter.kinds.any(failKinds.contains)) {
      throw StateError('read for these kinds failed');
    }
    if (failPages && filter.until != null) {
      throw StateError('page read failed');
    }
    final h = filter.tags['#h'];
    if (h != null && failDmHistory) throw StateError('DM read failed');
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
    final stored = _window(filter);
    final deliver = deliverHistory;
    return deliver == null || filter.until != null
        ? stored
        : deliver(filter, stored);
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
      for (final filter in filters) {
        if (filter.until != null) onPage?.call(filter);
      }
    }
    if (failHistory) throw StateError('relay unavailable');
    if (filters.any((f) => f.kinds.any(failKinds.contains))) {
      throw StateError('read for these kinds failed');
    }
    if (failDmHistory && filters.any((f) => f.tags.containsKey('#h'))) {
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
    final events = <NostrEvent>[];
    for (final filter in filters) {
      beforeWindow?.call(filter);
      events.addAll(_window(filter));
    }
    return events;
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

  /// The newest [NostrFilter.limit] matches, as a relay returns them: it
  /// selects them by channel UUID or by the mention index, both of which
  /// ignore case, and only then drops what its exact check refuses.
  List<NostrEvent> _window(NostrFilter filter) =>
      (_history.where((event) => _matches(filter, event, select: true)).toList()
            ..sort((a, b) {
              final time = b.createdAt.compareTo(a.createdAt);
              return time != 0 ? time : a.id.compareTo(b.id);
            }))
          .take(filter.limit)
          .where((event) => _matches(filter, event))
          .toList();

  /// Whether the relay delivers [event] for [filter], or with [select],
  /// whether its database counts [event] in the limit.
  bool _matches(NostrFilter filter, NostrEvent event, {bool select = false}) {
    if (!filter.kinds.contains(event.kind)) return false;
    final until = filter.until;
    if (until != null && event.createdAt > until) return false;
    final beforeId = filter.extensions['before_id'] as String?;
    if (beforeId != null &&
        event.createdAt == until &&
        event.id.compareTo(beforeId) <= 0) {
      return false;
    }
    for (final entry in filter.tags.entries) {
      final tagName = entry.key.startsWith('#')
          ? entry.key.substring(1)
          : entry.key;
      // As on the relay, a workflow's owner attribution addresses no one.
      final workflow = event.tags.any(
        (tag) =>
            tag.length == 2 && tag[0] == 'buzz:workflow' && tag[1] == 'true',
      );
      String fold(String value) => select && (tagName == 'p' || tagName == 'h')
          ? value.toLowerCase()
          : value;
      final values = entry.value.map(fold).toSet();
      final matchesTag = event.tags.any(
        (tag) =>
            tag.length > 1 &&
            tag[0] == tagName &&
            values.contains(fold(tag[1])) &&
            !(workflow &&
                tagName == 'p' &&
                tag.length > 3 &&
                tag[3] == 'owner'),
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

/// Starts on the fixed relay; [use] switches to another community.
class _SwitchableRelayConfig extends _FixedRelayConfigNotifier {
  void use(String baseUrl) => state = RelayConfig(baseUrl: baseUrl, nsec: null);
}

/// The signed-in account; [use] switches to another on the same relay.
class _Account extends Notifier<String?> {
  @override
  String? build() => 'me_pk';

  void use(String pubkey) => state = pubkey;
}

final _accountProvider = NotifierProvider<_Account, String?>(_Account.new);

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
  _activityCarryCases();
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'carryover waits for a reconnect replacing an incomplete Activity feed',
    () async {
      final session = _RecordingSessionNotifier()..failHistory = true;
      final c = ProviderContainer(
        overrides: [
          relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
          myPubkeyProvider.overrideWithValue('me_pk'),
          relaySessionProvider.overrideWith(() => session),
          channelsProvider.overrideWith(
            () => _FixedChannelsNotifier(const <Channel>[]),
          ),
        ],
      );
      addTearDown(c.dispose);
      await c.read(channelsProvider.future);
      c.listen(activityProvider, (_, _) {});
      expect((await c.read(activityProvider.future)).complete, false);
      session.failHistory = false;
      session.batchGate = Completer<void>();
      session.setStatus(const SessionState(status: SessionStatus.disconnected));
      session.setStatus(const SessionState(status: SessionStatus.connected));
      final f = c.read(activityProvider);
      expect(f.isLoading, true);
      expect(f.asData?.value.complete, false);
      final recovered = Completer<void>();
      final wait = CarryInboxWait();
      addTearDown(wait.reset);
      final ready = Provider((ref) => wait.ready(ref, recovered.complete));
      expect(c.read(ready), isFalse);
      session.batchGate!.complete();
      await recovered.future;
      c.invalidate(ready);
      expect(c.read(ready), isTrue);
      expect((await c.read(activityProvider.future)).complete, true);
    },
  );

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
    session.batchGate = Completer<void>();
    channels.resolve([_dmChannel('dm1')]);
    await container.read(channelsProvider.future);
    final wait = CarryInboxWait();
    addTearDown(wait.reset);
    final ready = Provider((ref) => wait.ready(ref, null));
    expect(container.read(activityProvider).asData?.value.complete, isTrue);
    expect(container.read(ready), isFalse);
    session.batchGate!.complete();
    await container.read(activityProvider.future);
    container.invalidate(ready);
    expect(container.read(ready), isTrue);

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

  _fallbackTests();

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

  test(
    'a conversation no longer named when the read finishes is judged by '
    'the scopes then, marked until the next read, and not remembered as quiet',
    () async {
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
        QuietAgentScopes.of(const [
          QuietAgentConversation.channel('channel-1'),
        ]),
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
      expect(inbox.read().single.item.unquieted, isTrue);

      // The next read finds the conversation unnamed from its start.
      await container.read(activityProvider.notifier).refresh();
      expect(inbox.read().map((item) => item.id), ['agent-mention']);
      expect(inbox.read().single.item.unquieted, isFalse);
    },
  );

  test('a conversation an extension names while the read runs is quiet once '
      'it finishes, so the feed drops it', () async {
    final agent = 'a' * 64;
    NostrEvent mention(String id, int at, String pubkey) => NostrEvent(
      id: id,
      pubkey: pubkey,
      createdAt: 1_700_000_000 + at,
      kind: 9,
      tags: const [
        ['p', 'me_pk'],
        ['h', 'channel-1'],
      ],
      content: id,
      sig: '',
    );
    final session = _RecordingSessionNotifier()
      ..seed(mention('agent-mention', 100, agent))
      ..seed(mention('person', 200, 'other_pk'));
    final container = _quietContainer(session, agent, const ['channel-1']);
    final gate = session.batchGate = Completer<void>();
    final inbox = container.listen(inboxItemsProvider, (_, _) {});
    addTearDown(inbox.close);
    await container.read(channelsProvider.future);
    final read = container.read(activityProvider.future);
    await _waitFor(() => session.queries.isNotEmpty);
    await pumpEventQueue();

    // The extension names the channel while the read is in flight.
    final scopes =
        container.read(quietAgentScopesProvider.notifier) as _QuietScopes;
    scopes.set(
      QuietAgentScopes.of(const [QuietAgentConversation.channel('channel-1')]),
    );
    session.batchGate = null;
    gate.complete();
    final feed = await read;

    expect(feed.mentions.map((item) => item.id), ['person']);
    expect(inbox.read().map((item) => item.id), ['person']);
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

  test('a retired read that finishes after the newer one remembers nothing '
      'as quiet for the newer community', () async {
    final agent = 'a' * 64;
    final mention = NostrEvent(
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
    );
    final session = _RecordingSessionNotifier()..seed(mention);
    final container = _quietContainer(session, agent, const ['channel-1']);
    final relay =
        container.read(relayConfigProvider.notifier) as _SwitchableRelayConfig;
    final scopes =
        container.read(quietAgentScopesProvider.notifier) as _QuietScopes;
    // The first community's read is held.
    final old = session.batchGate = Completer<void>();
    final inbox = container.listen(inboxItemsProvider, (_, _) {});
    addTearDown(inbox.close);
    await container.read(channelsProvider.future);
    await _waitFor(() => session.queries.isNotEmpty);
    await pumpEventQueue();

    // Another community loads, without the message, and publishes first.
    session.unseed(mention.id);
    final before = session.queries.length;
    final current = session.batchGate = Completer<void>();
    relay.use('https://other.example');
    final read = container.read(activityProvider.future);
    await _waitFor(() => session.queries.length > before);
    session.batchGate = null;
    current.complete();
    expect((await read).all, isEmpty);

    // The first community's read finishes, with the message, while an
    // extension names its channel.
    scopes.set(
      QuietAgentScopes.of(const [QuietAgentConversation.channel('channel-1')]),
    );
    session.seed(mention);
    old.complete();
    await pumpEventQueue();

    // Once the channel is no longer named, the newer community shows it.
    scopes.set(QuietAgentScopes.none);
    await container.read(activityProvider.notifier).refresh();
    await pumpEventQueue();
    expect(
      container
          .read(activityProvider)
          .requireValue
          .mentions
          .map((item) => item.id),
      [mention.id],
    );
    expect(inbox.read().map((item) => item.id), [mention.id]);
  });

  test('a mention the previous account read is not remembered as quiet for '
      'the next account while its read loads', () async {
    final agent = 'a' * 64;
    final mention = NostrEvent(
      id: 'agent-mention',
      pubkey: agent,
      createdAt: 1_700_000_100,
      kind: 9,
      tags: const [
        ['p', 'me_pk'],
        ['p', 'next_pk'],
        ['h', 'channel-1'],
      ],
      content: 'progress',
      sig: '',
    );
    final session = _RecordingSessionNotifier()..seed(mention);
    final container = _quietContainer(session, agent, const ['channel-1']);
    final scopes =
        container.read(quietAgentScopesProvider.notifier) as _QuietScopes;
    final inbox = container.listen(inboxItemsProvider, (_, _) {});
    addTearDown(inbox.close);
    await container.read(channelsProvider.future);
    await container.read(activityProvider.future);
    expect(inbox.read().map((item) => item.id), [mention.id]);

    // Another account on the same relay loads, held, while an extension
    // names the channel and then stops.
    final before = session.queries.length;
    final next = session.batchGate = Completer<void>();
    container.read(_accountProvider.notifier).use('next_pk');
    final read = container.read(activityProvider.future);
    await _waitFor(() => session.queries.length > before);
    scopes.set(
      QuietAgentScopes.of(const [QuietAgentConversation.channel('channel-1')]),
    );
    expect(inbox.read(), isEmpty);
    scopes.set(QuietAgentScopes.none);
    expect(inbox.read(), isEmpty);

    // The next account's own read shows the mention.
    session.batchGate = null;
    next.complete();
    expect((await read).all.map((item) => item.id), [mention.id]);
    await pumpEventQueue();
    expect(inbox.read().map((item) => item.id), [mention.id]);
  });

  test('an agent no longer named when a failed refill page finishes is kept, '
      'and the feed keeps what a complete read would show', () async {
    final agent = 'a' * 64;
    NostrEvent mention(
      String id,
      int at,
      String pubkey, {
      bool agentsOnly = false,
    }) => NostrEvent(
      id: id,
      pubkey: pubkey,
      createdAt: 1_700_000_000 + at,
      kind: 9,
      tags: [
        const ['p', 'me_pk'],
        const ['h', 'channel-1'],
        if (agentsOnly) const ['audience', 'agents'],
      ],
      content: id,
      sig: '',
    );
    String person(int i) => 'person-${i.toString().padLeft(2, '0')}';
    final session = _RecordingSessionNotifier();
    for (var i = 0; i < 50; i++) {
      session.seed(mention(person(i), 100 + i, 'other_pk'));
    }
    final container = _quietContainer(session, agent, const ['channel-1']);
    final inbox = container.listen(inboxItemsProvider, (_, _) {});
    addTearDown(inbox.close);
    final scopes =
        container.read(quietAgentScopesProvider.notifier) as _QuietScopes;
    scopes.set(
      QuietAgentScopes.of(const [QuietAgentConversation.channel('channel-1')]),
    );
    await container.read(channelsProvider.future);
    var feed = await container.read(activityProvider.future);
    expect(feed.mentions, hasLength(50));

    // A new agent's mention and an agents-only post push the two oldest
    // people out of the first window, so the read pages for one more
    // mention. The extension stops naming the channel while that page is
    // held, and the page read fails.
    session
      ..seed(mention('agent-new', 200, agent))
      ..seed(mention('agents-only', 201, 'other_pk', agentsOnly: true));
    final page = session.pageGate = Completer<void>();
    final refresh = container.read(activityProvider.notifier).refresh();
    await _waitFor(
      () => session.queries.any(
        (filters) => filters.any((filter) => filter.until != null),
      ),
    );
    scopes.set(QuietAgentScopes.none);
    session.failPages = true;
    page.complete();
    await refresh;
    await pumpEventQueue();
    feed = container.read(activityProvider).requireValue;

    // The agent is shown now, so it takes a slot of the mention read's
    // limit, as it would in a complete read: the oldest person drops.
    final expected = ['agent-new', for (var i = 49; i >= 1; i--) person(i)];
    expect(feed.complete, isFalse);
    expect(feed.mentions.map((item) => item.id), expected);

    session.failPages = false;
    await container.read(activityProvider.notifier).refresh();
    await pumpEventQueue();
    feed = container.read(activityProvider).requireValue;
    expect(feed.complete, isTrue);
    expect(feed.mentions.map((item) => item.id), expected);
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

  test('a source whose page keeps failing keeps no more rows than its own '
      'limit', () async {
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
      // The mention read's limit: as many as a page that loaded would show.
      expect(feed.mentions, hasLength(50), reason: 'round $round');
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

    /// A container whose feed was read once, and stays listened to.
    Future<ProviderContainer> start(
      _RecordingSessionNotifier session, {
      List<String> dms = const ['dm-1'],
    }) async {
      final container = ProviderContainer(
        overrides: [
          relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
          myPubkeyProvider.overrideWithValue('me_pk'),
          relaySessionProvider.overrideWith(() => session),
          channelsProvider.overrideWith(
            () =>
                _FixedChannelsNotifier([for (final dm in dms) _dmChannel(dm)]),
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

    test('a DM read that fails brings back no deleted mention the mention '
        'read reached', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('dm', 100, channel: 'dm-1'))
        ..seed(message('dm-plain', 90, channel: 'dm-1', mention: false));
      final container = await start(session);
      var feed = container.read(activityProvider).requireValue;
      expect(feed.mentions.map((item) => item.id), ['dm']);

      // The DM mention is deleted with no live deletion seen, and the DM
      // read fails: the mention read read to its end without it, so it's
      // gone, while the plain DM only the DM read supplies stays.
      session
        ..unseed('dm')
        ..failDmHistory = true;
      for (var i = 0; i < 2; i++) {
        await container.read(activityProvider.notifier).refresh();
        await pumpEventQueue();
        feed = container.read(activityProvider).requireValue;
        expect(feed.complete, isFalse);
        expect(feed.mentions, isEmpty);
        expect(feed.activity.map((item) => item.id), ['dm-plain']);
      }
    });

    test('a DM read that fails brings back no DM mention its own page read '
        'past, though the mention read returned it past its limit', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('dm-a', 100, channel: 'dm-a'));
      final container = await start(session, dms: ['dm-a', 'dm-b']);
      expect(
        container
            .read(activityProvider)
            .requireValue
            .mentions
            .map((item) => item.id),
        ['dm-a'],
      );

      // The mention read's first window holds 49 visible mentions and a
      // quiet one, so it pages on: only the channel mention fits, and the
      // page returns the DM mention past the limit.
      for (var i = 0; i < 49; i++) {
        session.seed(message('channel-$i', 500 + i, channel: 'channel-1'));
      }
      session
        ..seed(message('quiet', 400, channel: 'channel-1', quiet: true))
        ..seed(message('channel-old', 150, channel: 'channel-1'));
      // The DM read's first window holds 29 plain messages and a quiet one,
      // all newer than the DM mention; its next page holds quiet messages
      // spanning the mention's time.
      for (var i = 0; i < 29; i++) {
        session.seed(
          message('dm-b-$i', 300 + i, channel: 'dm-b', mention: false),
        );
      }
      session.seed(
        message(
          'dm-b-quiet',
          299,
          channel: 'dm-b',
          mention: false,
          quiet: true,
        ),
      );
      for (var i = 0; i < 40; i++) {
        session.seed(
          message(
            'dm-b-old-$i',
            75 + i,
            channel: 'dm-b',
            mention: false,
            quiet: true,
          ),
        );
      }
      // The DM mention is deleted after the mention read, before the DM
      // read's next page; the page after that fails.
      session.onPage = (filter) {
        if (!filter.tags.containsKey('#h')) return;
        if (filter.until == 1_700_000_299) {
          session.unseed('dm-a');
        } else {
          throw StateError('DM page read failed');
        }
      };
      final feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.mentions.map((item) => item.id), isNot(contains('dm-a')));
      expect(feed.mentions, hasLength(50));
      expect(feed.activity, hasLength(29));
    });

    test('a DM page that fails keeps no plain DM a short first DM page may '
        'have read past, as main does', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('dm-plain', 200, channel: 'dm-1', mention: false))
        ..seed(message('dm-mention', 100, channel: 'dm-1'));
      final container = await start(session);
      var feed = container.read(activityProvider).requireValue;
      expect(feed.activity.map((item) => item.id), ['dm-plain']);

      // The DM read's first page selects 30 newer rows by channel UUID and
      // drops the one whose `h` differs in case: 29 rows, which may end its
      // history, so they don't show whether dm-plain is live or deleted. The
      // mention read, in the same batch, returns the older DM mention, which
      // says nothing of how far the DM read reached. The DM read pages past
      // its quiet row, and that page fails.
      for (var i = 0; i < 30; i++) {
        session.seed(
          message(
            'dm-new-$i',
            300 + i,
            channel: i == 1 ? 'DM-1' : 'dm-1',
            mention: false,
            quiet: i == 0,
          ),
        );
      }
      session.failPages = true;
      feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.mentions.map((item) => item.id), ['dm-mention']);
      expect(feed.activity.map((item) => item.id), isNot(contains('dm-plain')));
    });

    test(
      'a DM read that fails brings back no deleted DM mention a full '
      'mention page read past, though its last row is a DM mention',
      () async {
        final session = _RecordingSessionNotifier()
          ..seed(message('dm-gone', 250, channel: 'dm-1'))
          ..seed(message('dm-keep', 200, channel: 'dm-1'));
        for (var i = 0; i < 49; i++) {
          session.seed(message('channel-$i', 300 + i, channel: 'channel-1'));
        }
        final container = await start(session);
        var feed = container.read(activityProvider).requireValue;
        expect(feed.mentions, hasLength(51));

        // The DM read fails, so the mention page's last row, a DM mention,
        // came from the mention read alone.
        session
          ..unseed('dm-gone')
          ..failDmHistory = true;
        feed = await refresh(container);
        expect(feed.complete, isFalse);
        expect(feed.mentions, hasLength(50));
        expect(feed.mentions.last.id, 'dm-keep');
        expect(
          feed.mentions.map((item) => item.id),
          isNot(contains('dm-gone')),
        );
      },
    );

    test(
      'a mention read that fails brings back no deleted DM mention its first '
      'page read past, though its last row is a DM mention the DM page left '
      'out',
      () async {
        final session = _RecordingSessionNotifier()
          ..seed(message('dm-gone', 200, channel: 'dm-1'));
        final container = await start(session);
        var feed = container.read(activityProvider).requireValue;
        expect(feed.mentions.map((item) => item.id), ['dm-gone']);

        // The mention read's first page ends on an older DM mention that the
        // DM read's 30 newer rows leave out, so only the mention read reached
        // past the deleted mention. Its quiet row sends it to a page that
        // fails.
        for (var i = 0; i < 49; i++) {
          session.seed(
            message('channel-$i', 300 + i, channel: 'channel-1', quiet: i == 0),
          );
        }
        session.seed(message('dm-last', 100, channel: 'dm-1'));
        for (var i = 0; i < 30; i++) {
          session.seed(
            message('dm-new-$i', 400 + i, channel: 'dm-1', mention: false),
          );
        }
        session
          ..unseed('dm-gone')
          ..failPages = true;
        feed = await refresh(container);
        expect(feed.complete, isFalse);
        expect(feed.mentions.map((item) => item.id), contains('dm-last'));
        expect(
          feed.mentions.map((item) => item.id),
          isNot(contains('dm-gone')),
        );
      },
    );

    for (final mention in [true, false]) {
      final row = mention ? 'DM mention' : 'plain DM';
      test('a DM page that fails brings back no deleted $row newer than the '
          'DM mention both first pages end on', () async {
        final session = _RecordingSessionNotifier()
          ..seed(message('dm-gone', 250, channel: 'dm-1', mention: mention))
          ..seed(message('dm-keep', 200, channel: 'dm-1'));
        for (var i = 0; i < 49; i++) {
          session.seed(message('channel-$i', 300 + i, channel: 'channel-1'));
        }
        final container = await start(session, dms: ['dm-1', 'dm-2']);
        var feed = container.read(activityProvider).requireValue;
        expect(feed.all.map((item) => item.id), contains('dm-gone'));

        // DM B's 29 newer rows fill the DM page up to dm-keep, which also
        // ends the full mention page: the batch holds a copy from each, so
        // both reads read past the deleted row. DM B's quiet row sends the
        // DM read to a page that fails.
        session.unseed('dm-gone');
        for (var i = 0; i < 29; i++) {
          session.seed(
            message(
              'dm-b-$i',
              300 + i,
              channel: 'dm-2',
              mention: false,
              quiet: i == 0,
            ),
          );
        }
        session.failPages = true;
        feed = await refresh(container);
        expect(feed.complete, isFalse);
        expect(feed.mentions.map((item) => item.id), contains('dm-keep'));
        expect(feed.all.map((item) => item.id), isNot(contains('dm-gone')));
      });
    }

    test('a mention page that fails brings back no deleted DM mention newer '
        'than the DM mention both first pages end on', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('dm-gone', 200, channel: 'dm-1'));
      final container = await start(session);
      var feed = container.read(activityProvider).requireValue;
      expect(feed.mentions.map((item) => item.id), ['dm-gone']);

      // The DM read returns only dm-last, which also ends the full mention
      // page: the batch holds a copy from each. The mention read's quiet row
      // sends it to a page that fails.
      for (var i = 0; i < 49; i++) {
        session.seed(
          message('channel-$i', 300 + i, channel: 'channel-1', quiet: i == 0),
        );
      }
      session
        ..seed(message('dm-last', 100, channel: 'dm-1'))
        ..unseed('dm-gone')
        ..failPages = true;
      feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.mentions.map((item) => item.id), contains('dm-last'));
      expect(feed.mentions.map((item) => item.id), isNot(contains('dm-gone')));
    });

    test('a DM page that fails brings back no deleted DM mention newer than '
        'a DM mention only one of the two first pages returned', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('dm-gone', 200, channel: 'dm-1'));
      final container = await start(session);
      var feed = container.read(activityProvider).requireValue;
      expect(feed.mentions.map((item) => item.id), ['dm-gone']);

      // The DM read selects 30 newer rows by channel UUID and drops the one
      // whose `h` differs in case, so only the full mention page returns
      // dm-shared, and the batch holds one copy. Either read that returned
      // it read past the deleted mention, which both would return. The DM
      // read's quiet row sends it to a page that fails.
      for (var i = 0; i < 49; i++) {
        session.seed(message('channel-$i', 300 + i, channel: 'channel-1'));
      }
      for (var i = 0; i < 30; i++) {
        session.seed(
          message(
            'dm-new-$i',
            300 + i,
            channel: i == 1 ? 'DM-1' : 'dm-1',
            mention: false,
            quiet: i == 0,
          ),
        );
      }
      session
        ..seed(message('dm-shared', 100, channel: 'dm-1'))
        ..unseed('dm-gone')
        ..failPages = true;
      feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.mentions.map((item) => item.id), contains('dm-shared'));
      expect(feed.mentions.map((item) => item.id), isNot(contains('dm-gone')));
    });

    NostrEvent approval(int at) => NostrEvent(
      id: 'approval',
      pubkey: 'other_pk',
      createdAt: 1_700_000_000 + at,
      kind: 46010,
      tags: const [
        ['p', 'me_pk'],
      ],
      content: 'approval',
      sig: '',
    );

    test('a mention page that fails after a short mention page keeps the '
        'oldest live mention', () async {
      final session = _RecordingSessionNotifier();
      for (var i = 0; i < 49; i++) {
        session.seed(message('channel-$i', 100 + i, channel: 'channel-1'));
      }
      final container = await start(session);
      var feed = container.read(activityProvider).requireValue;
      expect(feed.mentions, hasLength(49));

      // The mention index counts a post whose `p` differs in case, then
      // drops it: the mention page comes back short. A workflow DM that
      // only names the reader as owner fills the pager's window, and the
      // quiet mention sends it to a page that fails.
      session
        ..seed(message('quiet', 300, channel: 'channel-1', quiet: true))
        ..seed(
          NostrEvent(
            id: 'upper',
            pubkey: 'agent_pk',
            createdAt: 1_700_000_301,
            kind: 9,
            tags: const [
              ['p', 'ME_PK'],
              ['h', 'channel-1'],
            ],
            content: 'hi',
            sig: '',
          ),
        )
        ..seed(
          NostrEvent(
            id: 'dm-workflow',
            pubkey: 'agent_pk',
            createdAt: 1_700_000_302,
            kind: 9,
            tags: const [
              ['p', 'me_pk', '', 'owner'],
              ['buzz:workflow', 'true'],
              ['h', 'dm-1'],
            ],
            content: 'hi',
            sig: '',
          ),
        )
        ..failPages = true;
      feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.mentions.map((item) => item.id), contains('channel-0'));
    });

    for (final approved in [true, false]) {
      final rows = approved ? 'with an approval' : 'with no other rows';
      test(
        'a mention page that fails brings back no deleted channel mention '
        'newer than a DM mention only the mention read returned, $rows',
        () async {
          final session = _RecordingSessionNotifier()
            ..seed(message('channel-gone', 200, channel: 'channel-1'));
          final container = await start(session);
          var feed = container.read(activityProvider).requireValue;
          expect(feed.mentions.map((item) => item.id), ['channel-gone']);

          // The DM read counts a DM whose `h` differs in case, so it never
          // reaches the DM mention, and its 29 rows prove nothing past their
          // last. The mention read's 49 channel mentions don't fill its limit
          // either, so it may have read past the deleted mention. The quiet
          // mention sends the mention read to a page that fails.
          session.unseed('channel-gone');
          for (var i = 0; i < 49; i++) {
            session.seed(
              message(
                'channel-$i',
                300 + i,
                channel: 'channel-1',
                quiet: i == 0,
              ),
            );
          }
          for (var i = 0; i < 30; i++) {
            session.seed(
              message(
                'dm-new-$i',
                400 + i,
                channel: i == 1 ? 'DM-1' : 'dm-1',
                mention: false,
              ),
            );
          }
          session.seed(message('dm-mention', 100, channel: 'dm-1'));
          if (approved) session.seed(approval(150));
          session.failPages = true;
          feed = await refresh(container);
          expect(feed.complete, isFalse);
          expect(feed.mentions.map((item) => item.id), contains('dm-mention'));
          expect(
            feed.all.map((item) => item.id),
            isNot(contains('channel-gone')),
          );
        },
      );
    }

    test('a DM page that fails brings back no deleted plain DM older than a '
        'DM mention only the DM read returned', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('dm-gone', 200, channel: 'dm-1', mention: false));
      final container = await start(session);
      var feed = container.read(activityProvider).requireValue;
      expect(feed.activity.map((item) => item.id), ['dm-gone']);

      // The mention read counts a post whose `p` differs in case, so it
      // never reaches the DM mention, and its 49 rows prove nothing past
      // their last. The DM read may have read past the deleted plain DM.
      // The quiet DM sends the DM read to a page that fails.
      session.unseed('dm-gone');
      for (var i = 0; i < 50; i++) {
        session.seed(
          NostrEvent(
            id: 'channel-$i',
            pubkey: 'agent_pk',
            createdAt: 1_700_000_300 + i,
            kind: 9,
            tags: [
              ['p', i == 1 ? 'ME_PK' : 'me_pk'],
              ['h', 'channel-1'],
            ],
            content: 'hi',
            sig: '',
          ),
        );
      }
      for (var i = 0; i < 29; i++) {
        session.seed(
          message(
            'dm-new-$i',
            400 + i,
            channel: 'dm-1',
            mention: false,
            quiet: i == 0,
          ),
        );
      }
      session
        ..seed(message('dm-mention', 100, channel: 'dm-1'))
        ..seed(approval(150))
        ..failPages = true;
      feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.mentions.map((item) => item.id), contains('dm-mention'));
      expect(feed.all.map((item) => item.id), isNot(contains('dm-gone')));
    });

    /// 50 channel mentions from [from] on, of which the mention read, which
    /// selects them case-insensitively and then drops a `p` that differs in
    /// case, returns 49.
    void channelMentionsOneDropped(
      _RecordingSessionNotifier session,
      int from,
    ) {
      for (var i = 0; i < 50; i++) {
        session.seed(
          NostrEvent(
            id: 'channel-$i',
            pubkey: 'agent_pk',
            createdAt: 1_700_000_000 + from + i,
            kind: 9,
            tags: [
              ['p', i == 1 ? 'ME_PK' : 'me_pk'],
              ['h', 'channel-1'],
            ],
            content: 'hi',
            sig: '',
          ),
        );
      }
    }

    test('a DM page that fails brings back no deleted DM mention in another DM '
        'that a short mention page may have read past', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('dm-gone', 50, channel: 'dm-2'));
      final container = await start(session, dms: ['dm-1', 'dm-2']);
      var feed = container.read(activityProvider).requireValue;
      expect(feed.mentions.map((item) => item.id), ['dm-gone']);

      // The mention read's page holds 49 rows, so nothing shows where it
      // stopped. Only the DM read returned the DM mention at 100. The quiet
      // DM sends the DM read to a page that fails.
      session.unseed('dm-gone');
      channelMentionsOneDropped(session, 300);
      for (var i = 0; i < 29; i++) {
        session.seed(
          message(
            'dm-new-$i',
            400 + i,
            channel: 'dm-1',
            mention: false,
            quiet: i == 0,
          ),
        );
      }
      session
        ..seed(message('dm-mention', 100, channel: 'dm-1'))
        ..seed(approval(150))
        ..failPages = true;
      feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.mentions.map((item) => item.id), contains('dm-mention'));
      expect(feed.all.map((item) => item.id), isNot(contains('dm-gone')));
    });

    test('a DM page that fails brings back no deleted DM mention a full '
        'mention page read past, though a DM mention arrived between the '
        'reads', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('dm-gone', 200, channel: 'dm-1'));
      final container = await start(session);
      var feed = container.read(activityProvider).requireValue;
      expect(feed.mentions.map((item) => item.id), ['dm-gone']);

      // The mention read returns 49 channel mentions and a 50th at 100. A DM
      // mention arrives before the DM read, which returns it and 29 plain
      // DMs; the quiet one sends the DM read to a page that fails. The full
      // mention page read past the deleted DM mention.
      session.unseed('dm-gone');
      for (var i = 0; i < 49; i++) {
        session.seed(message('channel-$i', 300 + i, channel: 'channel-1'));
      }
      session
        ..seed(message('channel-last', 100, channel: 'channel-1'))
        ..seed(approval(150));
      for (var i = 0; i < 29; i++) {
        session.seed(
          message(
            'dm-new-$i',
            400 + i,
            channel: 'dm-1',
            mention: false,
            quiet: i == 0,
          ),
        );
      }
      var arrived = false;
      session
        ..beforeWindow = (filter) {
          if (arrived || !filter.tags.containsKey('#h')) return;
          arrived = true;
          session.seed(message('dm-arrived', 500, channel: 'dm-1'));
        }
        ..failPages = true;
      feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.mentions.map((item) => item.id), contains('dm-arrived'));
      expect(feed.all.map((item) => item.id), isNot(contains('dm-gone')));
    });

    test('a mention page that fails brings back no deleted DM mention that the '
        'DM read passed, though its one copy could have come from either '
        'read', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('dm-a-gone', 200, channel: 'dm-a'));
      final container = await start(session, dms: ['dm-a', 'dm-b']);
      var feed = container.read(activityProvider).requireValue;
      expect(feed.mentions.map((item) => item.id), ['dm-a-gone']);

      // 50 channel mentions, two quiet, fill the mention read's page, so the
      // one copy of DM B's mention came from the DM read, which read past
      // the deleted mention in DM A. The quiet rows send the mention read to
      // a page that fails.
      session.unseed('dm-a-gone');
      for (var i = 0; i < 50; i++) {
        session.seed(
          message('channel-$i', 300 + i, channel: 'channel-1', quiet: i < 2),
        );
      }
      session
        ..seed(message('dm-b', 100, channel: 'dm-b'))
        ..failPages = true;
      feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.mentions.map((item) => item.id), contains('dm-b'));
      expect(feed.all.map((item) => item.id), isNot(contains('dm-a-gone')));
    });

    test('over the websocket fallback, a DM page that fails brings back no '
        'deleted plain DM, though a newer DM arrived live', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('dm-gone', 200, channel: 'dm-1', mention: false));
      final container = await start(session);
      var feed = container.read(activityProvider).requireValue;
      expect(feed.activity.map((item) => item.id), ['dm-gone']);

      // The DM read returns 28 plain DMs, one quiet, then the DM mention at
      // 100, and a newer DM arrives live before EOSE. The quiet DM sends
      // the DM read to a page that fails.
      session.unseed('dm-gone');
      channelMentionsOneDropped(session, 300);
      for (var i = 0; i < 28; i++) {
        session.seed(
          message(
            'dm-new-$i',
            400 + i,
            channel: 'dm-1',
            mention: false,
            quiet: i == 0,
          ),
        );
      }
      session
        ..seed(message('dm-mention', 100, channel: 'dm-1'))
        ..seed(approval(150))
        ..deliverHistory = ((filter, stored) => [
          ...stored,
          if (filter.tags.containsKey('#h'))
            message('dm-live', 500, channel: 'dm-1', mention: false),
        ])
        ..failNextQueryRelay = true
        ..failPages = true;
      feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.mentions.map((item) => item.id), contains('dm-mention'));
      expect(feed.activity.map((item) => item.id), contains('dm-live'));
      expect(feed.all.map((item) => item.id), isNot(contains('dm-gone')));
    });

    test('over the websocket fallback, a mention page that fails brings back '
        'no deleted channel mention, though the DM read returned a DM mention '
        'the mention read did not', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('channel-gone', 200, channel: 'channel-1'));
      final container = await start(session);
      var feed = container.read(activityProvider).requireValue;
      expect(feed.mentions.map((item) => item.id), ['channel-gone']);

      // The mention read waits while the DM read returns a DM mention at
      // 150. Then 150 is deleted, a DM mention at 100 arrives, and the
      // mention read returns 48 channel mentions, one quiet, and 100. The
      // quiet one sends it to a page that fails.
      session
        ..unseed('channel-gone')
        ..seed(message('dm-150', 150, channel: 'dm-1'));
      final mentionGate = Completer<void>();
      final dmRead = Completer<void>();
      session
        ..mentionFetchGate = mentionGate
        ..deliverHistory = (filter, stored) {
          if (filter.tags.containsKey('#h') && !dmRead.isCompleted) {
            dmRead.complete();
          }
          return stored;
        }
        ..failNextQueryRelay = true
        ..failPages = true;
      final refreshing = refresh(container);
      await dmRead.future;
      session
        ..unseed('dm-150')
        ..seed(message('dm-100', 100, channel: 'dm-1'));
      for (var i = 0; i < 48; i++) {
        session.seed(
          message('channel-$i', 300 + i, channel: 'channel-1', quiet: i == 0),
        );
      }
      mentionGate.complete();
      feed = await refreshing;
      expect(feed.complete, isFalse);
      expect(feed.mentions.map((item) => item.id), contains('dm-100'));
      expect(feed.all.map((item) => item.id), isNot(contains('channel-gone')));
    });

    test('a mention read that fails keeps a live DM mention past the last row '
        'a short DM page returned', () async {
      // The relay selects the DM page's 30 rows by channel UUID, then drops
      // the one whose `h` differs in case: 29 rows that look the same
      // whether the older mention in DM A is live or deleted.
      final session = _RecordingSessionNotifier()
        ..seed(message('dm-a', 100, channel: 'dm-a'));
      for (var i = 0; i < 30; i++) {
        session.seed(
          message(
            'dm-b-$i',
            200 + i,
            channel: i == 0 ? 'DM-B' : 'dm-b',
            mention: false,
          ),
        );
      }
      final container = await start(session, dms: ['dm-a', 'dm-b']);
      var feed = container.read(activityProvider).requireValue;
      expect(feed.mentions.map((item) => item.id), ['dm-a']);

      session
        ..failNextQueryRelay = true
        ..failNextMentionFetch = true;
      feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.activity, hasLength(29));
      expect(feed.mentions.map((item) => item.id), ['dm-a']);
    });

    test('over the websocket fallback, a mention read that fails keeps a '
        'live DM mention, though an older DM arrived live before the DM '
        'rows', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('dm-a', 100, channel: 'dm-a'));
      for (var i = 0; i < 30; i++) {
        session.seed(
          message(
            'dm-b-$i',
            200 + i,
            channel: i == 0 ? 'DM-B' : 'dm-b',
            mention: false,
          ),
        );
      }
      final container = await start(session, dms: ['dm-a', 'dm-b']);
      var feed = container.read(activityProvider).requireValue;
      expect(feed.mentions.map((item) => item.id), ['dm-a']);

      // A delayed DM older than the mention arrives live before the DM
      // read's stored rows.
      session
        ..deliverHistory = ((filter, stored) => [
          if (filter.tags.containsKey('#h'))
            message('dm-b-late', 50, channel: 'dm-b', mention: false),
          ...stored,
        ])
        ..failNextQueryRelay = true
        ..failNextMentionFetch = true;
      feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.mentions.map((item) => item.id), ['dm-a']);
    });

    test('over the websocket fallback, a mention read that fails keeps no '
        'more mentions than main, though the DM read returned only a new DM '
        'mention', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('dm-a-gone', 200, channel: 'dm-a'));
      final container = await start(session, dms: ['dm-a', 'dm-b']);
      var feed = container.read(activityProvider).requireValue;
      expect(feed.mentions.map((item) => item.id), ['dm-a-gone']);

      // The deletion is missed. The DM read returns only the new mention,
      // which proves nothing about the deleted one: main shows the new
      // mention alone, by its count.
      session
        ..unseed('dm-a-gone')
        ..seed(message('dm-b-new', 300, channel: 'dm-b'))
        ..failNextQueryRelay = true
        ..failNextMentionFetch = true;
      feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.mentions.map((item) => item.id), ['dm-b-new']);
    });

    test('over the websocket fallback, a mention page that fails brings back '
        'no deleted channel mention past main\'s count, though the DM read '
        'returned a newer DM mention', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('channel-gone', 200, channel: 'channel-1'));
      final container = await start(session);
      var feed = container.read(activityProvider).requireValue;
      expect(feed.mentions.map((item) => item.id), ['channel-gone']);

      // As in the case above, but the DM read's mention is newer than every
      // row the mention read returns: 49 channel mentions, two quiet.
      session
        ..unseed('channel-gone')
        ..seed(message('dm-500', 500, channel: 'dm-1'));
      final mentionGate = Completer<void>();
      final dmRead = Completer<void>();
      session
        ..mentionFetchGate = mentionGate
        ..deliverHistory = (filter, stored) {
          if (filter.tags.containsKey('#h') && !dmRead.isCompleted) {
            dmRead.complete();
          }
          return stored;
        }
        ..failNextQueryRelay = true
        ..failPages = true;
      final refreshing = refresh(container);
      await dmRead.future;
      session
        ..unseed('dm-500')
        ..seed(message('dm-100', 100, channel: 'dm-1'));
      for (var i = 0; i < 49; i++) {
        session.seed(
          message('channel-$i', 300 + i, channel: 'channel-1', quiet: i < 2),
        );
      }
      mentionGate.complete();
      feed = await refreshing;
      expect(feed.complete, isFalse);
      expect(feed.all.map((item) => item.id), isNot(contains('channel-gone')));
    });

    test('a mention refill that fails brings back no deleted channel mention '
        'past main\'s count, though each DM mention came once', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('channel-gone', 200, channel: 'channel-1'));
      final container = await start(session, dms: ['dm-a', 'dm-b']);
      var feed = container.read(activityProvider).requireValue;
      expect(feed.mentions.map((item) => item.id), ['channel-gone']);

      // The mention read returns 49 newer channel mentions, one quiet, and
      // a DM mention at 100. A DM mention at 500 arrives before the DM read
      // returns it with 29 plain DMs. The quiet row sends the mention read
      // to a refill that fails.
      session.unseed('channel-gone');
      for (var i = 0; i < 49; i++) {
        session.seed(
          message('channel-$i', 300 + i, channel: 'channel-1', quiet: i == 0),
        );
      }
      session.seed(message('dm-a-100', 100, channel: 'dm-a'));
      for (var i = 0; i < 29; i++) {
        session.seed(
          message('dm-b-$i', 400 + i, channel: 'dm-b', mention: false),
        );
      }
      session
        ..beforeWindow = (filter) {
          if (filter.tags.containsKey('#h')) {
            session.seed(message('dm-b-500', 500, channel: 'dm-b'));
          }
        }
        ..failPages = true;
      feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.mentions, hasLength(50));
      expect(feed.all.map((item) => item.id), isNot(contains('channel-gone')));
    });

    for (final websocket in [false, true]) {
      test('a mention refill that fails brings back no deleted DM mention, '
          'though a new DM mention names the reader only in upper case '
          '(${websocket ? 'websocket' : 'HTTP'} first page)', () async {
        final session = _RecordingSessionNotifier()
          ..seed(message('dm-a-gone', 200, channel: 'dm-a'));
        final container = await start(session, dms: ['dm-a', 'dm-b']);
        var feed = container.read(activityProvider).requireValue;
        expect(feed.mentions.map((item) => item.id), ['dm-a-gone']);

        // The deletion is missed. The new DM shows as a mention, though the
        // mention read can't return it. The mention read's first page is 50
        // quiet channel mentions, and its refill fails.
        session
          ..unseed('dm-a-gone')
          ..seed(
            NostrEvent(
              id: 'dm-b-upper',
              pubkey: 'agent_pk',
              createdAt: 1_700_000_250,
              kind: 9,
              tags: const [
                ['p', 'ME_PK'],
                ['h', 'dm-b'],
              ],
              content: 'hi',
              sig: '',
            ),
          );
        for (var i = 0; i < 50; i++) {
          session.seed(
            message('channel-$i', 300 + i, channel: 'channel-1', quiet: true),
          );
        }
        session
          ..failNextQueryRelay = websocket
          ..failPages = true;
        feed = await refresh(container);
        expect(feed.complete, isFalse);
        expect(feed.mentions.map((item) => item.id), ['dm-b-upper']);
      });
    }

    test('over the websocket fallback, mention reads that fail twice bring '
        'back no deleted DM mention, though the first kept a channel mention '
        'past main\'s count', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('channel-read', 100, channel: 'channel-1'));
      final container = await start(session, dms: ['dm-a', 'dm-b']);
      var feed = container.read(activityProvider).requireValue;
      expect(feed.mentions.map((item) => item.id), ['channel-read']);

      session
        ..seed(message('dm-a-gone', 200, channel: 'dm-a'))
        ..failNextQueryRelay = true
        ..failNextMentionFetch = true;
      feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.mentions.map((item) => item.id), [
        'dm-a-gone',
        'channel-read',
      ]);

      // The deletion is missed, and the DM read returns only a newer
      // mention in another DM.
      session
        ..unseed('dm-a-gone')
        ..seed(message('dm-b-new', 300, channel: 'dm-b'))
        ..failNextQueryRelay = true
        ..failNextMentionFetch = true;
      feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.mentions.map((item) => item.id), [
        'dm-b-new',
        'channel-read',
      ]);
    });

    test('a mention read that fails keeps the mentions main keeps, though the '
        'DM read returned a DM the mention read cannot', () async {
      // The mention read matches `#p` exactly, so it never returns the DM
      // whose only recipient tag is uppercase: that DM takes no place in
      // its window.
      final session = _RecordingSessionNotifier()
        ..seed(message('quiet', 400, channel: 'channel-1', quiet: true))
        ..seed(message('channel-read', 100, channel: 'channel-1'))
        ..seed(
          NostrEvent(
            id: 'dm-upper',
            pubkey: 'agent_pk',
            createdAt: 1_700_000_200,
            kind: 9,
            tags: const [
              ['p', 'ME_PK'],
              ['h', 'dm-1'],
            ],
            content: 'hi',
            sig: '',
          ),
        );
      for (var i = 0; i < 49; i++) {
        session.seed(message('channel-$i', 300 + i, channel: 'channel-1'));
      }
      final container = await start(session);
      var feed = container.read(activityProvider).requireValue;
      expect(feed.mentions, hasLength(51));

      session
        ..failNextQueryRelay = true
        ..failNextMentionFetch = true;
      feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.mentions, hasLength(51));
      expect(feed.mentions.map((item) => item.id), contains('channel-read'));
    });

    test('a DM read that fails keeps a live DM whose only recipient tag '
        'differs in case', () async {
      // The Inbox shows the DM as a mention, but the mention read, matching
      // `#p` exactly, never returns it: only the DM read does.
      final session = _RecordingSessionNotifier()
        ..seed(
          NostrEvent(
            id: 'dm-upper',
            pubkey: 'agent_pk',
            createdAt: 1_700_000_100,
            kind: 9,
            tags: const [
              ['p', 'ME_PK'],
              ['h', 'dm-1'],
            ],
            content: 'hi',
            sig: '',
          ),
        )
        ..seed(message('note', 50, channel: 'channel-1'));
      final container = await start(session);
      var feed = container.read(activityProvider).requireValue;
      expect(feed.mentions.map((item) => item.id), ['dm-upper', 'note']);

      session.failDmHistory = true;
      feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.mentions.map((item) => item.id), ['dm-upper', 'note']);
    });

    test('a DM read that fails brings back no deleted mention the mention '
        'read loaded before a page read failed', () async {
      // Ten quiet mentions leave the first window short of the limit, so the
      // mention read pages on; the DM that mentions me is in the first window.
      final session = _RecordingSessionNotifier()
        ..seed(message('dm', 220, channel: 'dm-1'));
      for (var i = 0; i < 10; i++) {
        session.seed(
          message('quiet-$i', 300 + i, channel: 'channel-1', quiet: true),
        );
      }
      for (var i = 0; i < 39; i++) {
        session.seed(message('new-$i', 200 + i, channel: 'channel-1'));
      }
      for (var i = 0; i < 50; i++) {
        session.seed(message('old-$i', 100 + i, channel: 'channel-1'));
      }
      final container = await start(session);
      var feed = container.read(activityProvider).requireValue;
      expect(feed.mentions.map((item) => item.id), contains('dm'));

      // The DM mention is deleted; the DM read fails, and so does the
      // mention read's next page after its first loaded.
      session
        ..unseed('dm')
        ..failDmHistory = true
        ..failPages = true;
      await container.read(activityProvider.notifier).refresh();
      await pumpEventQueue();
      feed = container.read(activityProvider).requireValue;
      expect(feed.complete, isFalse);
      expect(feed.mentions.map((item) => item.id), isNot(contains('dm')));
    });

    test('a DM read that fails keeps its mentions past a mention page the '
        'limit cut short', () async {
      // Ten quiet mentions in the first window leave room for ten more from
      // the next page; the DM that mentions me lies past those ten, so only
      // the DM read brings it.
      final session = _RecordingSessionNotifier()
        ..seed(message('dm', 120, channel: 'dm-1'));
      for (var i = 0; i < 10; i++) {
        session.seed(
          message('quiet-$i', 300 + i, channel: 'channel-1', quiet: true),
        );
      }
      for (var i = 0; i < 40; i++) {
        session.seed(message('new-$i', 200 + i, channel: 'channel-1'));
      }
      for (var i = 0; i < 50; i++) {
        session.seed(message('old-$i', 100 + i, channel: 'channel-1'));
      }
      final container = await start(session);
      var feed = container.read(activityProvider).requireValue;
      expect(feed.mentions, hasLength(51));
      expect(feed.mentions.last.id, 'dm');
      expect(
        feed.mentions.map((item) => item.id),
        isNot(contains('old-39')),
        reason: 'the refill page was cut after old-40',
      );

      // Only the DM read fails, on both transports.
      session.failDmHistory = true;
      for (var round = 0; round < 2; round++) {
        await container.read(activityProvider.notifier).refresh();
        await pumpEventQueue();
        feed = container.read(activityProvider).requireValue;
        expect(feed.complete, isFalse);
        expect(feed.mentions, hasLength(51));
        expect(feed.mentions.last.id, 'dm');
      }
    });

    test('a DM read that fails brings back no DM mention a mention page the '
        'limit cut short read past', () async {
      // As above, but the DM mention is deleted: the mention read's refill
      // page reads past its place and doesn't return it, though only ten of
      // that page's rows fit.
      final session = _RecordingSessionNotifier()
        ..seed(message('dm', 120, channel: 'dm-1'));
      for (var i = 0; i < 10; i++) {
        session.seed(
          message('quiet-$i', 300 + i, channel: 'channel-1', quiet: true),
        );
      }
      for (var i = 0; i < 40; i++) {
        session.seed(message('new-$i', 200 + i, channel: 'channel-1'));
      }
      for (var i = 0; i < 50; i++) {
        session.seed(message('old-$i', 100 + i, channel: 'channel-1'));
      }
      final container = await start(session);
      expect(
        container.read(activityProvider).requireValue.mentions.last.id,
        'dm',
      );

      session
        ..unseed('dm')
        ..failDmHistory = true;
      for (var round = 0; round < 2; round++) {
        final feed = await refresh(container);
        expect(feed.complete, isFalse);
        expect(feed.mentions, hasLength(50));
        expect(feed.mentions.map((item) => item.id), isNot(contains('dm')));
      }
    });

    test('a workflow message that only names the reader as owner does not '
        'fill the mention window', () async {
      // The relay returns no owner attribution for `#p`, so the mention read
      // returns 49 rows and reads to the end. Counting the DM's workflow
      // message as a row it returned would make it look full and stop short
      // of the deleted DM mention, which the failed DM read then brought
      // back.
      final session = _RecordingSessionNotifier()
        ..seed(message('dm', 50, channel: 'dm-1'));
      for (var i = 0; i < 49; i++) {
        session.seed(message('channel-$i', 200 + i, channel: 'channel-1'));
      }
      for (var i = 0; i < 28; i++) {
        session.seed(
          message('dm-plain-$i', 100 + i, channel: 'dm-1', mention: false),
        );
      }
      session
        ..seed(
          message(
            'dm-quiet',
            130,
            channel: 'dm-1',
            mention: false,
            quiet: true,
          ),
        )
        ..seed(
          NostrEvent(
            id: 'dm-workflow',
            pubkey: 'agent_pk',
            createdAt: 1_700_000_131,
            kind: 9,
            tags: const [
              ['p', 'me_pk', '', 'owner'],
              ['buzz:workflow', 'true'],
              ['h', 'dm-1'],
            ],
            content: 'hi',
            sig: '',
          ),
        );
      final container = await start(session);
      var feed = container.read(activityProvider).requireValue;
      expect(feed.mentions, hasLength(50));
      expect(feed.mentions.last.id, 'dm');

      // The DM mention is deleted, and the DM read's refill page fails.
      session
        ..unseed('dm')
        ..failPages = true;
      feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.mentions, hasLength(49));
      expect(feed.mentions.map((item) => item.id), isNot(contains('dm')));
      expect(
        feed.activity.map((item) => item.id),
        contains('dm-workflow'),
        reason: 'the workflow message is DM traffic, not a mention',
      );
    });

    test(
      'a DM read that fails brings back no deleted DM mention the mention '
      'read reached, though a workflow DM took its 50th row in the window',
      () async {
        final session = _RecordingSessionNotifier()
          ..seed(message('dm-a', 175, channel: 'dm-1'));
        final container = await start(session, dms: ['dm-1', 'dm-2']);
        expect(
          container
              .read(activityProvider)
              .requireValue
              .mentions
              .map((item) => item.id),
          ['dm-a'],
        );

        // The mention read returns 49 mentions and a quiet 50th at 150. The
        // DM read brings a newer workflow DM that only names the reader as
        // owner, which takes the quiet one's place in the pager's window,
        // though the relay returned the quiet one past the deleted mention.
        for (var i = 0; i < 49; i++) {
          session.seed(message('channel-$i', 200 + i, channel: 'channel-1'));
        }
        session
          ..seed(message('quiet', 150, channel: 'channel-1', quiet: true))
          ..seed(
            message(
              'dm-2-quiet',
              299,
              channel: 'dm-2',
              mention: false,
              quiet: true,
            ),
          )
          ..seed(
            NostrEvent(
              id: 'dm-workflow',
              pubkey: 'agent_pk',
              createdAt: 1_700_000_300,
              kind: 9,
              tags: const [
                ['p', 'me_pk', '', 'owner'],
                ['buzz:workflow', 'true'],
                ['h', 'dm-2'],
              ],
              content: 'hi',
              sig: '',
            ),
          );
        for (var i = 0; i < 28; i++) {
          session.seed(
            message('dm-2-$i', 301 + i, channel: 'dm-2', mention: false),
          );
        }
        session
          ..unseed('dm-a')
          ..failPages = true;
        final feed = await refresh(container);
        expect(feed.complete, isFalse);
        expect(feed.mentions, hasLength(49));
        expect(feed.mentions.map((item) => item.id), isNot(contains('dm-a')));
        expect(feed.activity, hasLength(29));
      },
    );

    test('the mention pager counts a workflow DM that names the reader as '
        'owner, as before, and reads no extra page for it', () async {
      // The relay's mention page holds 49 mentions and a quiet 50th; a newer
      // workflow DM that only names the reader as owner comes with the DM
      // read. The pager's window takes it in place of the quiet one, as it
      // always has, so it reads no page past the window.
      final session = _RecordingSessionNotifier()
        ..seed(message('older', 100, channel: 'channel-1'))
        ..seed(message('quiet', 150, channel: 'channel-1', quiet: true))
        ..seed(
          NostrEvent(
            id: 'dm-workflow',
            pubkey: 'agent_pk',
            createdAt: 1_700_000_300,
            kind: 9,
            tags: const [
              ['p', 'me_pk', '', 'owner'],
              ['buzz:workflow', 'true'],
              ['h', 'dm-1'],
            ],
            content: 'hi',
            sig: '',
          ),
        );
      for (var i = 0; i < 49; i++) {
        session.seed(message('channel-$i', 200 + i, channel: 'channel-1'));
      }
      final feed = await load(session);
      expect(session.queries, hasLength(1));
      expect(session.histories, isEmpty);
      expect(feed.mentions, hasLength(49));
      expect(feed.activity.map((item) => item.id), ['dm-workflow']);
    });

    for (final arrives in [false, true]) {
      test(
        arrives
            ? 'a DM read that fails keeps none of its mentions past a mention '
                  'page holding a mention that arrived, as main does'
            : 'a DM read that fails keeps its mentions past what the mention '
                  'read loaded',
        () async {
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
          final container = await start(session);
          var feed = container.read(activityProvider).requireValue;
          expect(feed.mentions, hasLength(51));
          expect(feed.mentions.last.id, 'dm');
          expect(feed.activity.map((item) => item.id), ['dm-plain']);

          // Only the DM read fails, on both transports. Its mention stays
          // when the mention read returns a full page the feed already
          // showed. A mention that arrived may have come live, past the
          // stored rows, so that page no longer shows where the read
          // stopped.
          session.failDmHistory = true;
          if (arrives) {
            session.seed(message('newer', 300, channel: 'channel-1'));
          }
          feed = await refresh(container);
          expect(feed.complete, isFalse);
          expect(feed.mentions.first.id, arrives ? 'newer' : 'channel-49');
          expect(
            feed.mentions.map((item) => item.id),
            arrives ? isNot(contains('channel-00')) : contains('channel-00'),
          );
          expect(
            feed.mentions.map((item) => item.id),
            arrives ? isNot(contains('dm')) : contains('dm'),
          );
          expect(feed.activity.map((item) => item.id), ['dm-plain']);
        },
      );
    }

    test('a mention read that fails keeps every live mention, though the DM '
        'read brings a new one', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('person', 200, channel: 'channel-1'))
        ..seed(message('older', 100, channel: 'channel-1'));
      final container = await start(session);

      session
        ..seed(message('dm-new', 300, channel: 'dm-1'))
        ..failNextQueryRelay = true
        ..failNextMentionFetch = true;
      final feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.mentions.map((item) => item.id), [
        'dm-new',
        'person',
        'older',
      ]);
    });

    for (final newer in [true, false]) {
      test(
        'a mention read that fails brings back no DM mention the DM read '
        'loaded without${newer ? ', when a newer one arrives' : ''}',
        () async {
          final session = _RecordingSessionNotifier()
            ..seed(message('dm-old', 200, channel: 'dm-1'))
            ..seed(message('dm-plain', 150, channel: 'dm-1', mention: false))
            ..seed(message('person', 100, channel: 'channel-1'));
          final container = await start(session);
          expect(
            container
                .read(activityProvider)
                .requireValue
                .mentions
                .map((item) => item.id),
            ['dm-old', 'person'],
          );

          // The DM mention is deleted with no live deletion seen; the batch
          // and the mention read's fallback fail, and the DM read loads an
          // older row without it.
          session.unseed('dm-old');
          if (newer) session.seed(message('dm-new', 300, channel: 'dm-1'));
          session
            ..failNextQueryRelay = true
            ..failNextMentionFetch = true;
          final feed = await refresh(container);
          expect(feed.complete, isFalse);
          expect(feed.mentions.map((item) => item.id), [
            if (newer) 'dm-new',
            'person',
          ]);
          expect(feed.activity.map((item) => item.id), ['dm-plain']);
        },
      );
    }

    test('mention reads that keep failing keep main\'s count, so a DM that '
        'main keeps stays though a deleted one left the list', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('dm-2-read', 300, channel: 'dm-2'))
        ..seed(message('dm-old', 200, channel: 'dm-1'))
        ..seed(message('dm-plain', 150, channel: 'dm-1', mention: false));
      final container = await start(session, dms: ['dm-1', 'dm-2']);
      var feed = container.read(activityProvider).requireValue;
      expect(feed.mentions.map((item) => item.id), ['dm-2-read', 'dm-old']);

      session
        ..unseed('dm-old')
        ..failNextQueryRelay = true
        ..failNextMentionFetch = true;
      feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.mentions.map((item) => item.id), ['dm-2-read']);

      // Thirty newer DMs, one a mention: the DM read returns no row it
      // showed, so it can't show how far it read.
      for (var i = 0; i < 30; i++) {
        session.seed(
          message('dm-new-$i', 400 + i, channel: 'dm-1', mention: i == 29),
        );
      }
      session
        ..failNextQueryRelay = true
        ..failNextMentionFetch = true;
      feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.mentions.map((item) => item.id), ['dm-new-29', 'dm-2-read']);
    });

    // Star Lord's r4983874840: main's count is right, but the rows that fill
    // it must be the rows main kept.
    test('mention reads that keep failing keep the DM mention main kept, not '
        'a channel mention main dropped', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('channel-200', 200, channel: 'channel-1'))
        ..seed(message('dm2-100', 100, channel: 'dm-2'));
      final container = await start(session, dms: ['dm-1', 'dm-2']);
      final rounds = <List<String>>[
        [
          for (final item
              in container.read(activityProvider).requireValue.mentions)
            item.id,
        ],
      ];

      session
        ..seed(message('dm1-300', 300, channel: 'dm-1'))
        ..failNextQueryRelay = true
        ..failNextMentionFetch = true;
      var feed = await refresh(container);
      rounds.add([for (final item in feed.mentions) item.id]);

      // Newer plain DM 1 messages push DM 2's mention out of the DM read.
      for (var i = 0; i < 29; i++) {
        session.seed(
          message('dm1-plain-$i', 400 + i, channel: 'dm-1', mention: false),
        );
      }
      session
        ..failNextQueryRelay = true
        ..failNextMentionFetch = true;
      feed = await refresh(container);
      rounds.add([for (final item in feed.mentions) item.id]);
      printOnFailure('rounds: $rounds');
      expect(feed.complete, isFalse);
      expect(rounds.last, contains('dm2-100'));
    });

    test('mention reads that keep failing give a deleted DM mention no place '
        'that main gives a mention grouped in another DM', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('dm1-300', 300, channel: 'dm-1'))
        ..seed(message('dm2-200', 200, channel: 'dm-2'));
      final container = await start(session, dms: ['dm-1', 'dm-2']);
      final rounds = <List<String>>[
        [
          for (final item
              in container.read(activityProvider).requireValue.mentions)
            item.id,
        ],
      ];

      // 300 is deleted, and reloading 200 proves it gone.
      session
        ..unseed('dm1-300')
        ..failNextQueryRelay = true
        ..failNextMentionFetch = true;
      var feed = await refresh(container);
      rounds.add([for (final item in feed.mentions) item.id]);

      // 200's deletion is missed, and DM 1 gets a newer mention.
      session
        ..unseed('dm2-200')
        ..seed(message('dm1-400', 400, channel: 'dm-1'))
        ..failNextQueryRelay = true
        ..failNextMentionFetch = true;
      feed = await refresh(container);
      rounds.add([for (final item in feed.mentions) item.id]);
      printOnFailure('rounds: $rounds');
      expect(feed.complete, isFalse);
      expect(rounds.last, isNot(contains('dm2-200')));
    });

    test('mention reads that fail the same way twice keep main\'s count, so '
        'a DM that main keeps stays', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('dm-2-read', 300, channel: 'dm-2'))
        ..seed(message('dm-old', 200, channel: 'dm-1'))
        ..seed(message('dm-plain', 150, channel: 'dm-1', mention: false));
      final container = await start(session, dms: ['dm-1', 'dm-2']);
      final rounds = <List<String>>[
        [
          for (final item
              in container.read(activityProvider).requireValue.mentions)
            item.id,
        ],
      ];

      session.unseed('dm-old');
      for (var round = 0; round < 2; round++) {
        session
          ..failNextQueryRelay = true
          ..failNextMentionFetch = true;
        final feed = await refresh(container);
        rounds.add([for (final item in feed.mentions) item.id]);
      }

      for (var i = 0; i < 30; i++) {
        session.seed(
          message('dm-new-$i', 400 + i, channel: 'dm-1', mention: i == 29),
        );
      }
      session
        ..failNextQueryRelay = true
        ..failNextMentionFetch = true;
      final feed = await refresh(container);
      rounds.add([for (final item in feed.mentions) item.id]);
      printOnFailure('rounds: $rounds');
      expect(feed.complete, isFalse);
      expect(rounds.last, ['dm-new-29', 'dm-2-read']);
    });

    // Star Lord's r4984596849: the mention and DM reads together can supply
    // more mentions than either read's limit.
    test('mention reads that keep failing keep a DM mention that ranks past '
        'the mention read\'s limit among all mentions', () async {
      final session = _RecordingSessionNotifier()
        ..seed(message('dm1-300', 300, channel: 'dm-1'))
        ..seed(message('dm2-100', 100, channel: 'dm-2'));
      for (var i = 0; i < 49; i++) {
        session.seed(message('channel-$i', 400 + i, channel: 'channel-1'));
      }
      for (var i = 0; i < 28; i++) {
        session.seed(
          message('dm1-plain-$i', 150 + i, channel: 'dm-1', mention: false),
        );
      }
      final container = await start(session, dms: ['dm-1', 'dm-2']);
      final rounds = <List<String>>[
        [
          for (final item
              in container.read(activityProvider).requireValue.mentions)
            item.id,
        ],
      ];

      session.unseed('dm1-300');
      for (var round = 0; round < 2; round++) {
        session
          ..failNextQueryRelay = true
          ..failNextMentionFetch = true;
        final feed = await refresh(container);
        rounds.add([for (final item in feed.mentions) item.id]);
        // Two newer plain DM 1 messages arrive between the attempts.
        for (var i = 0; i < 2; i++) {
          session.seed(
            message(
              'dm1-new-$round-$i',
              178 + 2 * round + i,
              channel: 'dm-1',
              mention: false,
            ),
          );
        }
      }
      printOnFailure('rounds: $rounds');
      expect(rounds.first, contains('dm2-100'));
      expect(rounds.last, contains('dm2-100'));
      expect(rounds.last, isNot(contains('dm1-300')));
    });

    test('a DM read that fails keeps no more DM rows than its own limit, '
        'counting the DM mentions the mention read loads, and the rows that '
        'fell off return only with the DM read', () async {
      String plain(int i) => 'dm-plain-${i.toString().padLeft(2, '0')}';
      final session = _RecordingSessionNotifier();
      for (var i = 0; i < 30; i++) {
        session.seed(
          message(plain(i), 100 + i, channel: 'dm-1', mention: false),
        );
      }
      final container = await start(session);
      expect(
        container.read(activityProvider).requireValue.activity,
        hasLength(30),
      );

      // The DM read fails, and five newer DMs that mention me come through
      // the mention read: the DM read would have returned them and the 25
      // newest plain DMs.
      session.failDmHistory = true;
      for (var i = 0; i < 5; i++) {
        session.seed(message('dm-mention-$i', 200 + i, channel: 'dm-1'));
      }
      for (var round = 0; round < 2; round++) {
        final feed = await refresh(container);
        expect(feed.complete, isFalse);
        expect(feed.mentions, hasLength(5), reason: 'round $round');
        expect(feed.activity, hasLength(25), reason: 'round $round');
        expect(feed.activity.last.id, plain(5), reason: 'round $round');
      }

      // With the mentions deleted, the plain DMs that fell off stay off
      // while the DM read fails, and come back once it loads.
      for (var i = 0; i < 5; i++) {
        session.unseed('dm-mention-$i');
      }
      var feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.activity, hasLength(25));
      session.failDmHistory = false;
      feed = await refresh(container);
      expect(feed.complete, isTrue);
      expect(feed.mentions, isEmpty);
      expect(feed.activity, hasLength(30));
      expect(feed.activity.last.id, plain(0));
    });

    test('a DM read whose refill keeps failing keeps no more rows than main '
        'would as pages turn over', () async {
      final session = _RecordingSessionNotifier();
      for (var i = 0; i < 30; i++) {
        session.seed(
          message('old-$i', 100 + i, channel: 'dm-1', mention: false),
        );
      }
      final container = await start(session);

      // Each refresh brings 29 newer DMs and a quiet one, and the refill past
      // the quiet one fails. Main keeps one row of the page before.
      session.failPages = true;
      var previous = 'old-29';
      for (var round = 0; round < 3; round++) {
        final at = 200 + round * 100;
        session.seed(
          message('r$round-quiet', at, channel: 'dm-1', quiet: true),
        );
        for (var i = 0; i < 29; i++) {
          session.seed(
            message('r$round-$i', at + 1 + i, channel: 'dm-1', mention: false),
          );
        }
        final feed = await refresh(container);
        expect(feed.complete, isFalse, reason: 'round $round');
        expect(feed.activity.map((item) => item.id), [
          for (var i = 28; i >= 0; i--) 'r$round-$i',
          previous,
        ], reason: 'round $round');
        previous = 'r$round-28';
      }
    });

    test('a DM that fell off the list and that a websocket DM read returns '
        'proves the read passed an older missing one', () async {
      final session = _RecordingSessionNotifier();
      for (var i = 0; i < 47; i++) {
        session.seed(message('channel-$i', 200 + i, channel: 'channel-1'));
      }
      session
        ..seed(message('dm-a', 100, channel: 'dm-1'))
        ..seed(message('channel-c', 95, channel: 'channel-1'))
        ..seed(message('dm-d', 90, channel: 'dm-1', mention: false))
        ..seed(message('dm-e', 80, channel: 'dm-1'))
        ..seed(message('dm-f', 70, channel: 'dm-1'));
      final container = await start(session, dms: ['dm-1', 'dm-2']);

      // HTTP and the mention read's fallback fail; the DM read returns 30
      // newer DMs in another conversation, two of them mentions.
      for (var i = 0; i < 30; i++) {
        session.seed(
          message('dm-b-$i', 300 + i, channel: 'dm-2', mention: i >= 28),
        );
      }
      session
        ..failNextQueryRelay = true
        ..failNextMentionFetch = true;
      var feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.all.map((item) => item.id), isNot(contains('dm-d')));

      // D fell off the list. A and one plain B are deleted unseen. The DM
      // read now reaches D, which it returns past where A was.
      session
        ..unseed('dm-a')
        ..unseed('dm-b-0')
        ..failNextQueryRelay = true
        ..failNextMentionFetch = true;
      feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.mentions.map((item) => item.id), isNot(contains('dm-a')));
    });

    test('an approval or agent-activity read that fails keeps its own rows, '
        'and the one that loads drops what it no longer returns', () async {
      NostrEvent addressed(String id, int at, int kind) => NostrEvent(
        id: id,
        pubkey: 'other_pk',
        createdAt: 1_700_000_000 + at,
        kind: kind,
        tags: const [
          ['p', 'me_pk'],
        ],
        content: id,
        sig: '',
      );
      final session = _RecordingSessionNotifier()
        ..seed(addressed('approval-1', 100, 46010))
        ..seed(addressed('approval-2', 90, 46010))
        ..seed(addressed('job', 80, 43001));
      final container = await start(session);
      var feed = container.read(activityProvider).requireValue;
      expect(feed.needsAction.map((item) => item.id), [
        'approval-1',
        'approval-2',
      ]);
      expect(feed.agentActivity.map((item) => item.id), ['job']);

      // The agent-activity read fails; the approval read loads without the
      // approval acted on.
      session
        ..unseed('approval-2')
        ..failKinds = {43001};
      feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.needsAction.map((item) => item.id), ['approval-1']);
      expect(feed.agentActivity.map((item) => item.id), ['job']);

      // Now the approval read fails, and the agent-activity read loads
      // without the job.
      session
        ..unseed('job')
        ..failKinds = {46010};
      feed = await refresh(container);
      expect(feed.complete, isFalse);
      expect(feed.needsAction.map((item) => item.id), ['approval-1']);
      expect(feed.agentActivity, isEmpty);
    });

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

    // The first result is already published. A live event has queued a
    // second pass behind this held refresh, and neither blocks carryover.
    final wait = CarryInboxWait();
    addTearDown(wait.reset);
    final ready = Provider((ref) => wait.ready(ref, null));
    expect(container.read(ready), isTrue);
    session.mentionFetchGate!.complete();
    await manualRefresh;
    await _waitFor(() => session.mentionFetchCount >= 3);
    await _waitFor(
      () =>
          container.read(inboxItemsProvider).single.id == 'live-during-manual',
    );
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

  void publish(List<Channel> next) => state = AsyncData(next);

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
      relayConfigProvider.overrideWith(_SwitchableRelayConfig.new),
      myPubkeyProvider.overrideWith((ref) => ref.watch(_accountProvider)),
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
