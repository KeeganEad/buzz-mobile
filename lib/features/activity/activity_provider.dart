import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/mentions/mention_tags.dart';
import '../../shared/relay/relay.dart';
import '../channels/channel.dart';
import '../channels/channel_management_provider.dart';
import '../channels/channel_mutes/channel_mutes_provider.dart';
import '../channels/channels_provider.dart';
import '../../shared/agents/is_quiet_agent_message.dart';
import '../../shared/agents/quiet_agent_messages.dart';
import 'dm_resurface.dart';
import '../../shared/activity/feed_item.dart';
import 'inbox_item.dart';

part 'activity_provider/activity_reads.dart';
part 'activity_provider/inbox_projection.dart';

typedef DmResurfaceAction = Future<String> Function(List<String> pubkeys);

final dmResurfaceActionProvider = Provider<DmResurfaceAction>(
  (ref) => (pubkeys) async {
    final channel = await ref
        .read(channelActionsProvider)
        .openDm(pubkeys: pubkeys);
    return channel.id;
  },
);

/// Builds the Activity inbox feed over the relay websocket.
///
/// Sources mirror desktop's Home inbox (`useHomeFeedQuery` + `get_feed`):
/// - mentions of me on user-visible channel kinds (also yields thread
///   replies, which the thread filter classifies from NIP-10 tags)
/// - workflow approvals / needs-action events addressed to me
/// - agent job lifecycle events addressed to me (kinds 43001-43006)
/// - recent DM messages from others (desktop surfaces DMs through p-tags;
///   mobile queries DM channels directly so untagged DM sends still appear)
class ActivityNotifier extends AsyncNotifier<HomeFeedResponse> {
  static const _addressedKinds = [
    1,
    9,
    40002,
    43001,
    43002,
    43003,
    43004,
    43005,
    43006,
    45001,
    45003,
    46010,
    46011,
    46012,
  ];

  /// How each source of a feed this notifier read went ([_keepFailed]).
  final _reads = Expando<_Reads>();

  /// A successful read may predate the first channel list and omit DMs.
  bool coversCurrentDms(HomeFeedResponse feed) {
    final filters = _reads[feed]?.filters;
    final queried = [
      for (final filter in filters ?? const <NostrFilter>[])
        ...?filter.tags['#h'],
    ]..sort();
    return queried.join(',') ==
        (_dmChannelKey(ref.read(channelsProvider)) ?? '');
  }

  /// For each partial feed, the newest page per source of rows that fell off
  /// the list, so a websocket read can still show how far it read.
  final _fellOff = Expando<List<FeedItem>>();

  /// For each partial feed, the rows main would show in each category, as
  /// main orders them, up to the limits of the reads that supply it. Only
  /// their ids and times are kept: a row shows only while still on screen.
  final _mainRows = Expando<Map<String, List<_Cursor>>>();

  /// The category main keeps when each source fails, by filter index.
  static const _sourceCategories = [
    'mention',
    'needs_action',
    'agent_activity',
    'activity',
  ];

  void Function()? _unsubscribeAddressed;
  final List<void Function()> _unsubscribeDms = [];
  final List<void Function()> _unsubscribeHiddenDms = [];
  Timer? _liveRefreshTimer;
  Future<void>? _refreshInFlight;
  int? _refreshGeneration;
  bool _refreshQueued = false;
  int _subscriptionGeneration = 0;
  // Per-hidden-channel resurface coalescing. Presence of a key means an attempt
  // is in flight; the entry records the owning subscription generation and
  // whether a follower event arrived while it was running, so a failed reopen
  // re-runs instead of dropping the follower. The entry is generation-owned so
  // a follower on a rebuilt subscription starts its own attempt instead of
  // coalescing into a suspended old-generation attempt that will never resume.
  final Map<String, _PendingResurface> _pendingDmResurfaceRetry = {};
  String? _dmResurfaceScope;

  @override
  Future<HomeFeedResponse> build() async {
    ref.watch(relayConfigProvider);
    final currentPubkey = ref.watch(myPubkeyProvider)?.toLowerCase();
    // A changed DM list refreshes this account's feed. Never turn a
    // pending account reload into a refresh of the previous account.
    void refreshFeed() => ref.invalidateSelf(asReload: state.asData == null);

    // Read again once per new connection, for what it missed and for live
    // subscriptions. The socket states on the way there (disconnected,
    // reconnecting) would each download the whole feed again.
    ref.listen(
      relaySessionProvider.select(
        (session) => session.status == SessionStatus.connected,
      ),
      (_, connected) {
        if (connected) refreshFeed();
      },
    );
    final sessionState = ref.read(relaySessionProvider);
    // React to the DM channel set (loading → data, membership changes) so a
    // cold start where channels resolve after the first fetch still surfaces
    // DMs without a manual refresh.
    ref.listen(channelsProvider.select(_dmChannelKey), (_, _) => refreshFeed());

    final generation = ++_subscriptionGeneration;
    final currentScope =
        '${ref.read(relayConfigProvider).baseUrl}\u0000$currentPubkey';
    if (_dmResurfaceScope != currentScope) {
      _dmResurfaceScope = currentScope;
      _pendingDmResurfaceRetry.clear();
    }
    _clearLiveSubscriptions();
    ref.onDispose(() {
      _subscriptionGeneration += 1;
      _clearLiveSubscriptions();
    });

    // Conversations named, agents found, or channel types learned after the
    // feed was read make some of its items quiet ([inboxItemsProvider] drops
    // them). Nothing pages past them; the profiles that decide are asked for.
    void requiet() => _requestUnknownSenders(
      state.asData?.value,
      ref.read(quietAgentMessagesProvider),
      generation,
    );

    ref.listen(quietAgentMessagesProvider, (_, _) => requiet());
    ref.listen(channelsProvider.select(_channelTypesKey), (_, _) => requiet());

    // The read can page, so live delivery replays from the start of the
    // read: nothing that arrives while it runs is missed.
    final liveSince = clock.now().millisecondsSinceEpoch ~/ 1000 - 5;
    final response = await _fetch();
    if (sessionState.status == SessionStatus.connected &&
        generation == _subscriptionGeneration) {
      unawaited(_subscribeLive(generation, liveSince));
    }
    return response;
  }

  Future<void> _subscribeLive(int generation, int since) async {
    final myPk = ref.read(myPubkeyProvider);
    if (myPk == null || generation != _subscriptionGeneration) return;

    final session = ref.read(relaySessionProvider.notifier);
    try {
      final unsubscribeAddressed = await session.subscribe(
        NostrFilter(
          kinds: _addressedKinds,
          tags: {
            '#p': [myPk],
          },
          since: since,
          limit: 100,
        ),
        (event) => _handleAddressedLiveEvent(event, generation),
      );
      if (generation != _subscriptionGeneration) {
        unsubscribeAddressed();
        return;
      }
      _unsubscribeAddressed = unsubscribeAddressed;

      final channels =
          ref.read(channelsProvider).asData?.value ?? const <Channel>[];
      final dmChannelIds = [
        for (final channel in channels)
          if (channel.isDm && channel.isMember) channel.id,
      ];
      // The relay rejects a REQ whose explicit `#h` values exceed
      // [kMaxExplicitChannelValues]. A single over-cap visible-DM REQ would be
      // rejected and, hitting the outer catch, abort the whole live setup —
      // including the hidden batches below — so more than that many visible DMs
      // used to silently disable resurfacing. Batch it under the same cap so no
      // single REQ can be rejected for size and a per-batch rejection stays
      // isolated to that batch.
      final visibleUnsubscribers = await _subscribeChannelBatches(
        session,
        generation,
        channelIds: dmChannelIds,
        kinds: const [9],
        since: since,
        onEvent: (_) => _scheduleLiveRefresh(generation),
      );
      if (visibleUnsubscribers == null) return;
      _unsubscribeDms.addAll(visibleUnsubscribers);

      // Resurface trigger: hidden DMs are dropped from the visible-DM sub above,
      // so subscribe to them separately. Channel messages carry a channel_id and
      // the relay only fans channel-scoped events to channel-scoped subs, so an
      // `#h` filter (never `#p`, which the relay treats as global) is required.
      // Hiding never drops membership, so `#h` authorization holds. The hidden
      // set is batched under the same cap and owned by this generation, so an
      // over-limit hidden set no longer silently disables resurfacing.
      // Muted hidden DMs stay subscribed: a relay that sends no visibility
      // snapshot for a new message resurfaces them only from here, and the
      // handler acts on a muted one only for an event the unread rule admits.
      final hiddenDmIds = ref
          .read(channelsProvider.notifier)
          .hiddenDmIds
          .toList();
      final hiddenUnsubscribers = await _subscribeChannelBatches(
        session,
        generation,
        channelIds: hiddenDmIds,
        kinds: EventKind.channelMessageEventKinds,
        since: since,
        onEvent: (event) => _handleHiddenDmLiveEvent(event, generation),
      );
      if (hiddenUnsubscribers == null) return;
      _unsubscribeHiddenDms.addAll(hiddenUnsubscribers);
    } catch (error) {
      if (generation == _subscriptionGeneration) {
        debugPrint('[ActivityNotifier] live subscription failed: $error');
      }
    }
  }

  /// Subscribes to a channel-scoped live feed split into batches that never
  /// exceed [kMaxExplicitChannelValues] explicit `#h` values, since the relay
  /// rejects a REQ that does. Each batch is its own subscription owned by
  /// [generation]. The generation is checked before every `subscribe` and
  /// immediately after each await, so teardown mid-setup disposes everything
  /// this call already opened and stops issuing REQs. A single batch's
  /// rejection is isolated so later batches still register.
  ///
  /// Returns the accumulated unsubscribers for the caller to retain, or `null`
  /// if a newer generation superseded this call — in which case it has already
  /// torn down everything it opened and the caller must return without
  /// publishing into a field the successor already cleared.
  Future<List<void Function()>?> _subscribeChannelBatches(
    RelaySessionNotifier session,
    int generation, {
    required List<String> channelIds,
    required List<int> kinds,
    required int since,
    required void Function(NostrEvent) onEvent,
  }) async {
    final unsubscribers = <void Function()>[];
    for (
      var start = 0;
      start < channelIds.length;
      start += kMaxExplicitChannelValues
    ) {
      // Never open a batch REQ for a superseded generation: check before each
      // subscribe so teardown mid-setup stops issuing new REQs, and tear down
      // everything this call already opened.
      if (generation != _subscriptionGeneration) {
        for (final unsubscribe in unsubscribers) {
          unsubscribe();
        }
        return null;
      }
      final end = start + kMaxExplicitChannelValues < channelIds.length
          ? start + kMaxExplicitChannelValues
          : channelIds.length;
      final batch = channelIds.sublist(start, end);
      try {
        final unsubscribe = await session.subscribe(
          NostrFilter(
            kinds: kinds,
            tags: {'#h': batch},
            since: since,
            limit: 100,
          ),
          onEvent,
        );
        // A newer generation may have superseded us while this batch's REQ was
        // in flight. Dispose the just-resolved subscription plus every batch
        // this call already opened, and stop without initiating another REQ.
        if (generation != _subscriptionGeneration) {
          unsubscribe();
          for (final accumulated in unsubscribers) {
            accumulated();
          }
          return null;
        }
        unsubscribers.add(unsubscribe);
      } catch (error) {
        // Superseded while this batch's REQ was rejected: tear down what we
        // opened and stop rather than initiating another REQ.
        if (generation != _subscriptionGeneration) {
          for (final accumulated in unsubscribers) {
            accumulated();
          }
          return null;
        }
        // One batch's REQ was rejected; keep subscribing the rest so a
        // partially-rejected set still covers every other batch.
        debugPrint(
          '[ActivityNotifier] channel batch subscription failed: $error',
        );
      }
    }
    // A newer generation may have superseded us after the final batch settled;
    // tear down every batch this call opened so none leak past the generation
    // that owns them.
    if (generation != _subscriptionGeneration) {
      for (final unsubscribe in unsubscribers) {
        unsubscribe();
      }
      return null;
    }
    return unsubscribers;
  }

  void _handleAddressedLiveEvent(NostrEvent event, int generation) {
    _scheduleLiveRefresh(generation);
  }

  void _handleHiddenDmLiveEvent(NostrEvent event, int generation) {
    if (generation != _subscriptionGeneration) return;
    final myPk = ref.read(myPubkeyProvider);
    if (myPk == null || !isIncomingChannelMessageFromOther(event, myPk)) return;
    // Hidden DMs are off the channel list, so the classifier is told this
    // one is a DM: only `audience: agents` quiets it.
    if (ref
        .read(quietAgentMessagesProvider)
        .isQuiet(event, channelType: 'dm')) {
      return;
    }
    final channelId = event.channelId;
    // Only a mute quiets a hidden DM: any message in an unmuted one
    // resurfaces it, as on main. Hidden DMs are off the channel list, so the
    // rule is told this one is a DM.
    if (channelId != null &&
        mutedChannelIdsOf(ref.read(channelMutesProvider)).contains(channelId) &&
        !ref
            .read(channelsProvider.notifier)
            .admitsUnread(event, channelId, isDm: true)) {
      return;
    }
    _scheduleLiveRefresh(generation);
    if (!ref.read(channelsProvider.notifier).hasLoaded) {
      unawaited(
        _resurfaceAfterChannelDiscovery(event, myPk, _dmResurfaceScope),
      );
      return;
    }
    unawaited(_resurfaceHiddenDm(event, myPk, generation));
  }

  Future<void> _resurfaceAfterChannelDiscovery(
    NostrEvent event,
    String myPk,
    String? expectedScope,
  ) async {
    try {
      await ref.read(channelsProvider.future);
    } catch (error) {
      if (expectedScope == _dmResurfaceScope) {
        debugPrint(
          '[ActivityNotifier] channel discovery failed before DM resurface: $error',
        );
      }
      return;
    }
    if (expectedScope != _dmResurfaceScope) return;
    await _resurfaceHiddenDm(event, myPk, _subscriptionGeneration);
  }

  Future<void> _resurfaceHiddenDm(
    NostrEvent event,
    String myPk,
    int generation,
  ) async {
    final channelId = event.channelId;
    if (channelId == null || generation != _subscriptionGeneration) return;
    final channelsNotifier = ref.read(channelsProvider.notifier);
    if (!channelsNotifier.hasLoaded ||
        !channelsNotifier.hiddenDmIds.contains(channelId)) {
      return;
    }
    // Coalesce per channel within a generation: a concurrent follower for the
    // same DM marks the in-flight attempt for retry rather than being dropped,
    // so a failed reopen re-runs instead of leaving the row hidden. A follower
    // whose attempt was started by a superseded generation does not coalesce —
    // that attempt can never resume, so this generation starts a fresh one.
    final existing = _pendingDmResurfaceRetry[channelId];
    if (existing != null && existing.generation == generation) {
      existing.retry = true;
      return;
    }
    final pending = _PendingResurface(generation);
    _pendingDmResurfaceRetry[channelId] = pending;

    try {
      do {
        pending.retry = false;
        try {
          final members = await ref.read(
            channelMembersProvider(channelId).future,
          );
          if (generation != _subscriptionGeneration) return;
          final peers = dmPeerPubkeysFromMembers(
            members.map((member) => member.pubkey),
            myPk,
          );
          if (peers.isEmpty) return;
          final openedChannelId = await ref.read(dmResurfaceActionProvider)(
            peers.toList(),
          );
          if (generation != _subscriptionGeneration) return;
          if (openedChannelId != channelId) {
            throw StateError('Relay reopened a different DM conversation.');
          }
          return;
        } catch (error) {
          if (generation == _subscriptionGeneration) {
            debugPrint(
              '[ActivityNotifier] failed to resurface hidden DM $channelId: $error',
            );
          }
        }
      } while (pending.retry && generation == _subscriptionGeneration);
    } finally {
      // Only clear the entry if it is still the one this attempt installed; a
      // newer generation may have replaced it, and stomping that entry would
      // let its follower be dropped.
      if (identical(_pendingDmResurfaceRetry[channelId], pending)) {
        _pendingDmResurfaceRetry.remove(channelId);
      }
    }
  }

  void _scheduleLiveRefresh(int generation) {
    if (generation != _subscriptionGeneration) return;
    _liveRefreshTimer?.cancel();
    _liveRefreshTimer = Timer(
      const Duration(milliseconds: 50),
      () => unawaited(_queueRefresh(generation)),
    );
  }

  Future<void> _queueRefresh(int generation) {
    if (generation != _subscriptionGeneration) return Future.value();
    _refreshQueued = true;
    final inFlight = _refreshInFlight;
    if (_refreshGeneration == generation && inFlight != null) {
      return inFlight;
    }

    _refreshGeneration = generation;
    final future = _drainRefreshQueue(generation);
    _refreshInFlight = future;
    return future;
  }

  Future<void> _drainRefreshQueue(int generation) async {
    try {
      do {
        _refreshQueued = false;
        try {
          final next = await _fetch();
          if (generation != _subscriptionGeneration) return;
          final shown = state.asData?.value;
          state = AsyncData(shown == null ? next : _keepFailed(shown, next));
        } catch (error) {
          if (generation != _subscriptionGeneration) return;
          debugPrint(
            '[ActivityNotifier] inbox refresh failed; retaining feed: $error',
          );
        }
      } while (_refreshQueued && generation == _subscriptionGeneration);
    } finally {
      if (_refreshGeneration == generation) {
        _refreshInFlight = null;
        _refreshGeneration = null;
        _refreshQueued = false;
      }
    }
  }

  void _clearLiveSubscriptions() {
    _liveRefreshTimer?.cancel();
    _liveRefreshTimer = null;
    _refreshInFlight = null;
    _refreshGeneration = null;
    _refreshQueued = false;
    _unsubscribeAddressed?.call();
    _unsubscribeAddressed = null;
    for (final unsubscribe in _unsubscribeDms) {
      unsubscribe();
    }
    _unsubscribeDms.clear();
    for (final unsubscribe in _unsubscribeHiddenDms) {
      unsubscribe();
    }
    _unsubscribeHiddenDms.clear();
  }

  /// Stable identity for the muted set.
  static String _mutedKey(ChannelMutesState mutes) =>
      (mutedChannelIdsOf(mutes).toList()..sort()).join(',');

  /// Changes when a listed channel's type does, or a channel is listed or
  /// dropped: the quiet classifier's view of the channel list.
  static String? _channelTypesKey(AsyncValue<List<Channel>> channels) =>
      channels.asData?.value
          .map((channel) => '${channel.id}:${channel.channelType}')
          .join(',');

  Future<HomeFeedResponse> _fetch() async {
    final myPk = ref.read(myPubkeyProvider);
    if (myPk == null) {
      return HomeFeedResponse(
        mentions: const [],
        needsAction: const [],
        activity: const [],
        agentActivity: const [],
      );
    }

    final session = ref.read(relaySessionProvider.notifier);

    // DM channels come from the channel list; while it is still loading the
    // DM source is skipped, and build() rebuilds when it resolves (see the
    // channelsProvider listener above).
    // Muted DMs are read too, so a mute or unmute costs no request; their
    // ordinary traffic is quieted where it is read (see [inboxItemsProvider]).
    final dmChannelIds = [
      for (final channel
          in ref.read(channelsProvider).asData?.value ?? const <Channel>[])
        if (channel.isDm && channel.isMember) channel.id,
    ];

    final filters = <NostrFilter>[
      // Mentions of me on user-visible channel content.
      NostrFilter(
        kinds: const [9, 40002, 1, 45001, 45003],
        tags: {
          '#p': [myPk],
        },
        limit: 50,
      ),
      // Workflow approvals addressed to me.
      NostrFilter(
        kinds: const [46010, 46011, 46012],
        tags: {
          '#p': [myPk],
        },
        limit: 20,
      ),
      // Agent job lifecycle events addressed to me.
      NostrFilter(
        kinds: const [43001, 43002, 43003, 43004, 43005, 43006],
        tags: {
          '#p': [myPk],
        },
        limit: 20,
      ),
      // Recent DM traffic (filtered to other senders below).
      if (dmChannelIds.isNotEmpty)
        NostrFilter(kinds: const [9], tags: {'#h': dmChannelIds}, limit: 30),
    ];

    // The HTTP bridge keeps each NIP-01 filter's independent limit while
    // executing the batch with bounded server-side concurrency. One request
    // here replaces the four simultaneous websocket history subscriptions that
    // otherwise compete with channel and preference startup sync.
    // Quiet agent messages (`audience: agents`) are coordination between
    // agents and never become Activity items, even when they tag the reader.
    // Agents' messages an extension made quiet are dropped too, with no
    // paging past them; [inboxItemsProvider] applies the rule again as
    // agents become known.
    final generation = _subscriptionGeneration;
    // What the feed showed, or let fall off ([_fellOff]), before this
    // read began, from earlier reads only.
    final feed = state.asData?.value;
    final known = <String>{
      for (final item in [...?feed?.all, if (feed != null) ...?_fellOff[feed]])
        item.id,
    };
    final fetched = await _queryWithWebSocketFallback(
      session,
      filters,
      generation,
    );
    final refill = await _refillPastQuiet(
      session,
      filters,
      fetched,
      known,
      generation,
    );
    // Judged by the quiet settings as the reads finish, not as they started:
    // a conversation an extension stopped naming meanwhile drops nothing,
    // and nothing in it is remembered as quiet. A read retired by a newer
    // one (after a restart, or for another account, community or relay) is
    // never shown, so it judges nothing and remembers nothing.
    final quiet = generation == _subscriptionGeneration
        ? _quietTest()
        : (NostrEvent _) => false;
    final events = [
      for (final event in [...fetched.events, ...refill.events])
        if (!isQuietAgentMessage(event.tags) && !quiet(event)) event,
    ];

    bool isFromOther(NostrEvent e) =>
        e.pubkey.toLowerCase() != myPk.toLowerCase();
    bool isAddressedToMe(NostrEvent event) => tagsAddress(event.tags, myPk);

    const mentionKinds = {9, 40002, 1, 45001, 45003};
    const needsActionKinds = {46010, 46011, 46012};
    const agentActivityKinds = {43001, 43002, 43003, 43004, 43005, 43006};
    final dmChannelIdSet = dmChannelIds.toSet();

    // Dedupe across sources by event id, keeping the higher-priority
    // category (needs_action > mention > agent_activity > activity).
    final byId = <String, FeedItem>{};
    void add(Iterable<NostrEvent> events, String category) {
      for (final event in events) {
        final existing = byId[event.id];
        if (existing != null &&
            categoryPriority(existing.category) <= categoryPriority(category)) {
          continue;
        }
        byId[event.id] = _feedItem(event, category: category);
      }
    }

    add(
      events.where(
        (event) =>
            needsActionKinds.contains(event.kind) && isAddressedToMe(event),
      ),
      'needs_action',
    );
    add(
      events.where(
        (event) =>
            mentionKinds.contains(event.kind) &&
            isAddressedToMe(event) &&
            isFromOther(event),
      ),
      'mention',
    );
    add(
      events.where(
        (event) =>
            agentActivityKinds.contains(event.kind) && isAddressedToMe(event),
      ),
      'agent_activity',
    );
    add(
      events.where(
        (event) =>
            event.kind == 9 &&
            dmChannelIdSet.contains(event.channelId) &&
            isFromOther(event),
      ),
      'activity',
    );

    final items = byId.values.toList()
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));

    final response = HomeFeedResponse(
      mentions: [
        for (final i in items)
          if (i.category == 'mention') i,
      ],
      needsAction: [
        for (final i in items)
          if (i.category == 'needs_action') i,
      ],
      activity: [
        for (final i in items)
          if (i.category == 'activity') i,
      ],
      agentActivity: [
        for (final i in items)
          if (i.category == 'agent_activity') i,
      ],
      complete: fetched.failed.isEmpty && refill.failed.isEmpty,
    );
    _reads[response] = (
      failed: <int, _Cursor?>{
        for (final index in fetched.failed) index: null,
        ...refill.failed,
      },
      sure: refill.sure,
      far: refill.far,
      pastLimit: refill.pastLimit,
      filters: filters,
    );
    _requestUnknownSenders(
      response,
      ref.read(quietAgentMessagesProvider),
      generation,
    );
    return response;
  }

  /// Whether an event is quiet now, by the current classifier.
  bool Function(NostrEvent event) _quietTest() {
    final classifier = ref.read(quietAgentMessagesProvider);
    final channelTypes = _channelTypes(ref.read(channelsProvider));
    return (event) =>
        classifier.isQuiet(event, channelType: channelTypes[event.channelId]);
  }

  /// [next], with the rows [shown] still has on screen that a source which
  /// failed in [next] would still return. Main's rule decides first: a failed
  /// source's category keeps the rows main would keep past its failed page's
  /// cursor ([_mainRows]), those still on screen. Proof corrects it both
  /// ways, and rows past a page's limit are live: a main row is gone when a
  /// read that returns it surely read past it ([_Reads.sure]); another is
  /// kept when a failed source returns it and no read that returns it could
  /// have read that far ([_Reads.far]). A failed source keeps no more rows
  /// than its limit, counting [next]'s; a deleted row fills no place. It is
  /// incomplete.
  HomeFeedResponse _keepFailed(HomeFeedResponse shown, HomeFeedResponse next) {
    final reads = _reads[next];
    if (next.complete || reads == null) return next;
    final loadedIds = {for (final item in next.all) item.id};
    bool supplies(int source, FeedItem item) =>
        _supplies(reads.filters[source], item);
    // Whether [source], read to [cursor] (its end when null), skipped [item].
    bool passed(int source, _Cursor? cursor, FeedItem item) =>
        supplies(source, item) &&
        !(cursor?.precedes(item.createdAt, item.id) ?? false) &&
        !(reads.pastLimit[source]?.contains(item.id) ?? false);
    final mainIds = <String>{};
    final mainRows = <String, List<_Cursor>>{};
    for (final (source, category) in _sourceCategories.indexed) {
      List<_Cursor> rowsOf(HomeFeedResponse feed) => [
        for (final item in feed.all)
          if (item.category == category)
            (createdAt: item.createdAt, id: item.id),
      ]..sort(_cursorOrder);
      final loaded = rowsOf(next);
      // A feed without DM channels reads no DMs; the DM read adds mentions.
      final dms = source == 0 && reads.filters.length > 3;
      final limit = source >= reads.filters.length
          ? loaded.length
          : reads.filters[source].limit + (dms ? reads.filters[3].limit : 0);
      if (!reads.failed.containsKey(source)) {
        mainRows[category] = loaded.take(limit).toList();
        continue;
      }
      // Main keeps what its read loaded, then the rows it showed before past
      // the failed page's cursor, no more than the larger of the two.
      final cursor = reads.failed[source];
      final before = _mainRows[shown]?[category] ?? rowsOf(shown);
      final kept = [
        ...loaded,
        for (final row in before)
          if (!loadedIds.contains(row.id) &&
              (cursor?.precedes(row.createdAt, row.id) ?? true))
            row,
      ].take(before.length > loaded.length ? before.length : loaded.length);
      mainRows[category] = ([...kept]..sort(_cursorOrder)).take(limit).toList();
      mainIds.addAll([
        for (final row in mainRows[category]!)
          if (!loadedIds.contains(row.id)) row.id,
      ]);
    }
    bool failedSupplies(FeedItem item) =>
        reads.failed.keys.any((source) => supplies(source, item));
    bool keeps(FeedItem item) {
      if (mainIds.contains(item.id)) {
        return !reads.sure.entries.any((r) => passed(r.key, r.value, item));
      }
      return failedSupplies(item) &&
          !reads.far.entries.any((r) => passed(r.key, r.value, item));
    }

    final missed = [
      for (final item in shown.all)
        if (!loadedIds.contains(item.id) && keeps(item)) item,
    ];
    final channels = ref.read(channelsProvider.notifier);
    bool deleted(FeedItem item) =>
        channels.isUnreadDeleted(item.id, channelId: item.channelId);
    final keptIds = <String>{};
    for (final source in reads.failed.keys) {
      final window = [
        for (final item in [...next.all, ...missed])
          if (supplies(source, item) && !deleted(item)) item,
      ]..sort(_feedOrder);
      final limit = reads.filters[source].limit;
      keptIds.addAll(window.take(limit).map((item) => item.id));
    }
    final rows = [
      ...next.all,
      for (final item in missed)
        if (keptIds.contains(item.id) || !failedSupplies(item)) item,
    ]..sort(_feedOrder);
    List<FeedItem> of(String category) => [
      for (final item in rows)
        if (item.category == category) item,
    ];

    final kept = HomeFeedResponse(
      mentions: of('mention'),
      needsAction: of('needs_action'),
      activity: of('activity'),
      agentActivity: of('agent_activity'),
      complete: false,
    );
    _reads[kept] = reads;
    _mainRows[kept] = mainRows;
    final gone = {
      for (final item in [...shown.all, ...?_fellOff[shown]])
        if (!kept.all.any((row) => row.id == item.id)) item.id: item,
    }.values.toList()..sort(_feedOrder);
    _fellOff[kept] = {
      for (final filter in reads.filters)
        ...gone.where((item) => _supplies(filter, item)).take(filter.limit),
    }.toList();
    return kept;
  }

  /// Whether the source read with [filter] would return [item], by the
  /// relay's exact check ([_relayReturns]). The mention, approval and
  /// agent-activity reads ask for their own kinds; the DM read returns chat
  /// messages in its DM channels. A row the Inbox counts as a mention only
  /// by a recipient in another case is not one the mention read returns.
  static bool _supplies(NostrFilter filter, FeedItem item) =>
      _relayReturns(filter, item.kind, item.tags);

  /// Newest first, ties by ascending id, as the relay pages.
  static int _feedOrder(FeedItem a, FeedItem b) {
    final time = b.createdAt.compareTo(a.createdAt);
    return time != 0 ? time : a.id.compareTo(b.id);
  }

  /// [_feedOrder] for rows kept by id and time.
  static int _cursorOrder(_Cursor a, _Cursor b) {
    final time = b.createdAt.compareTo(a.createdAt);
    return time != 0 ? time : a.id.compareTo(b.id);
  }

  /// Asks for the profiles that would say whether [feed]'s items in named
  /// conversations are agents': their senders, and the agents relayed
  /// messages name. Activity history skips channel catch-up for messages
  /// already read, so nothing else asks for a relayed agent only its
  /// `relayed-from` tag names. Called when the feed is read and when the
  /// classifier changes, since a conversation may be named after the feed
  /// was read; [QuietAgentMessages.unknownSenders] returns each key once.
  /// A feed read for an earlier scope (another account, community or relay)
  /// asks for nothing, so its senders are never looked up through the new
  /// one.
  void _requestUnknownSenders(
    HomeFeedResponse? feed,
    QuietAgentMessages quiet,
    int generation,
  ) {
    if (feed == null || generation != _subscriptionGeneration) return;
    final channelTypes = _channelTypes(ref.read(channelsProvider));
    final senders = <String>{
      for (final item in feed.all)
        if (item.channelId case final channelId?)
          ...quiet.unknownSenders(
            _itemEvent(item),
            channelType: channelTypes[channelId],
            channelId: channelId,
          ),
    };
    if (senders.isEmpty) return;
    scheduleMicrotask(() {
      if (ref.mounted && generation == _subscriptionGeneration) {
        requestSenderProfiles(ref, senders);
      }
    });
  }

  /// Quiet agent messages still count against each filter's relay limit, so a
  /// window full of them can hide older items. For each filter that loaded,
  /// rebuilds its window from the batched result (the bridge concatenates
  /// each filter's newest `limit` matches), then pages past quiet rows, a few
  /// pages at most, up to the limit. Returns the non-quiet events found and,
  /// by source, what [_Reads] records.
  Future<
    ({
      List<NostrEvent> events,
      Map<int, _Cursor> failed,
      Map<int, _Cursor> sure,
      Map<int, _Cursor?> far,
      Map<int, Set<String>> pastLimit,
    })
  >
  _refillPastQuiet(
    RelaySessionNotifier session,
    List<NostrFilter> filters,
    _Fetched fetched,
    Set<String> known,
    int generation,
  ) async {
    const maxPages = 3;
    final found = <NostrEvent>[];
    final failed = <int, _Cursor>{};
    final sure = <int, _Cursor>{};
    final far = <int, _Cursor?>{};
    final pastLimit = <int, Set<String>>{};
    // Over the websocket fallback, live events mix with each read's own:
    // only rows shown, or let fall off, before it began show how far it read.
    List<NostrEvent> proof(List<NostrEvent> read) => _relayOrder([
      for (final event in read)
        if (known.contains(event.id)) event,
    ]);
    // The batch holds a copy of a row for each filter that returned it.
    // Batch order isn't used.
    final copies = <String, int>{};
    final rows = <String, NostrEvent>{};
    for (final event in fetched.events) {
      copies[event.id] = (copies[event.id] ?? 0) + 1;
      rows[event.id] = event;
    }
    // A filter whose proven rows fill its limit returned no other row.
    bool returnedByAll(NostrEvent event, [Set<int> full = const {}]) =>
        copies[event.id]! >=
        [
          for (final (index, filter) in filters.indexed)
            if (!fetched.failed.contains(index) &&
                !full.contains(index) &&
                _relayReturns(filter, event.kind, event.tags))
              index,
        ].length;
    List<NostrEvent> returnedBy(int index, [Set<int> full = const {}]) =>
        _relayOrder([
          for (final event in rows.values)
            if (_relayReturns(filters[index], event.kind, event.tags) &&
                returnedByAll(event, full))
              event,
        ]);
    final full = {
      for (final (index, filter) in filters.indexed)
        if (!fetched.failed.contains(index) &&
            returnedBy(index).length >= filter.limit)
          index,
    };
    for (final (index, filter) in filters.indexed) {
      if (fetched.failed.contains(index)) continue;
      final seen = <String>{};
      // Only the retained window is marked seen: matches past the cap came
      // from overlapping sources and may still belong on a later page.
      List<NostrEvent> window(Iterable<NostrEvent> events) {
        final ids = <String>{};
        final kept = _relayOrder([
          for (final event in events)
            if (_matchesFilter(filter, event) &&
                !seen.contains(event.id) &&
                ids.add(event.id))
              event,
        ]).take(filter.limit).toList();
        seen.addAll(kept.map((event) => event.id));
        return kept;
      }

      // A read went at least to the oldest row it surely returned, when its
      // earlier pages reached the row it started from, and no further than
      // its last row only when it surely returned a full page: a shorter one
      // may end the history, or the relay dropped rows by its case check.
      void reached(List<NostrEvent> page, {_Cursor? from}) {
        final start = sure[index];
        final last = page.isEmpty
            ? null
            : (createdAt: page.last.createdAt, id: page.last.id);
        if (last != null &&
            (from == null ||
                (start != null && !start.precedes(from.createdAt, from.id)))) {
          sure[index] = last;
        }
        far[index] = page.length >= filter.limit ? last : null;
      }

      reached(
        fetched.reads == null
            ? returnedBy(index, full.contains(index) ? const {} : full)
            : proof(fetched.reads![index]),
      );
      var page = window(fetched.events);
      var visible = page.where((e) => !isQuietAgentMessage(e.tags)).length;
      for (var i = 0; i < maxPages; i++) {
        if (page.length < filter.limit || visible >= filter.limit) break;
        // The relay's composite cursor, so events sharing the boundary
        // second are not skipped.
        final last = (createdAt: page.last.createdAt, id: page.last.id);
        final next = await _queryWithWebSocketFallback(session, [
          NostrFilter(
            kinds: filter.kinds,
            tags: filter.tags,
            limit: filter.limit,
            until: last.createdAt,
            extensions: {'before_id': last.id},
          ),
        ], generation);
        if (next.failed.isNotEmpty) {
          failed[index] = last;
          break;
        }
        page = window(next.events);
        reached(
          next.reads == null
              ? _relayOrder([
                  for (final event in {
                    for (final e in next.events) e.id: e,
                  }.values)
                    if (_relayReturns(filter, event.kind, event.tags)) event,
                ])
              : proof(next.reads!.single),
          from: last,
        );
        final shown = page.where((e) => !isQuietAgentMessage(e.tags)).toList();
        final kept = shown.take(filter.limit - visible).toList();
        (pastLimit[index] ??= {}).addAll(
          shown.skip(kept.length).map((event) => event.id),
        );
        found.addAll(kept);
        visible += kept.length;
      }
    }
    return (
      events: found,
      failed: failed,
      sure: sure,
      far: far,
      pastLimit: pastLimit,
    );
  }

  static List<NostrEvent> _relayOrder(List<NostrEvent> events) =>
      events..sort(_eventOrder);

  /// Newest first, ties by ascending id: the relay's history order.
  static int _eventOrder(NostrEvent a, NostrEvent b) {
    final time = b.createdAt.compareTo(a.createdAt);
    return time != 0 ? time : a.id.compareTo(b.id);
  }

  /// Whether the pager counts [event] in [filter]'s window: its kinds and
  /// exact tag values. What a read proves comes from [_relayReturns].
  static bool _matchesFilter(NostrFilter filter, NostrEvent event) {
    if (!filter.kinds.contains(event.kind)) return false;
    for (final MapEntry(:key, :value) in filter.tags.entries) {
      final name = key.startsWith('#') ? key.substring(1) : key;
      if (!event.tags.any(
        (tag) => tag.length > 1 && tag[0] == name && value.contains(tag[1]),
      )) {
        return false;
      }
    }
    return true;
  }

  /// Whether the relay delivers an event of [kind] with [tags] for [filter]:
  /// an exact, case-sensitive match of each tag value, where a workflow
  /// message's owner attribution, `["p", <owner>, "", "owner"]` beside
  /// `["buzz:workflow", "true"]`, matches no `#p`, as the relay's
  /// `filters_match` decides.
  static bool _relayReturns(
    NostrFilter filter,
    int kind,
    List<List<String>> tags,
  ) {
    if (!filter.kinds.contains(kind)) return false;
    final workflow = tags.any(
      (tag) => tag.length == 2 && tag[0] == 'buzz:workflow' && tag[1] == 'true',
    );
    for (final MapEntry(:key, :value) in filter.tags.entries) {
      final name = key.startsWith('#') ? key.substring(1) : key;
      if (!tags.any(
        (tag) =>
            tag.length > 1 &&
            tag[0] == name &&
            value.contains(tag[1]) &&
            !(workflow && name == 'p' && tag.length > 3 && tag[3] == 'owner'),
      )) {
        return false;
      }
    }
    return true;
  }

  /// The events for [filters], the indexes of those that weren't read, and,
  /// over the websocket fallback, each filter's own events, live ones mixed
  /// in ([_Fetched.reads]). A filter both reads fail for adds no events.
  Future<_Fetched> _queryWithWebSocketFallback(
    RelaySessionNotifier session,
    List<NostrFilter> filters,
    int generation,
  ) async {
    // The session notifier survives community changes. A refill or fallback
    // must never submit the old member and DM filters to its new relay.
    final retired = (
      events: <NostrEvent>[],
      failed: {for (var i = 0; i < filters.length; i++) i},
      reads: null,
    );
    if (generation != _subscriptionGeneration) return retired;
    try {
      final events = await session.queryRelay(filters);
      return (events: events, failed: <int>{}, reads: null);
    } catch (error) {
      if (generation != _subscriptionGeneration) return retired;
      debugPrint(
        '[ActivityNotifier] batched history query failed; '
        'using bounded websocket fallback: $error',
      );
    }

    const fallbackConcurrency = 4;
    final reads = <List<NostrEvent>>[];
    final failed = <int>{};
    for (var start = 0; start < filters.length; start += fallbackConcurrency) {
      if (generation != _subscriptionGeneration) return retired;
      final end = start + fallbackConcurrency < filters.length
          ? start + fallbackConcurrency
          : filters.length;
      final results = await Future.wait([
        for (var index = start; index < end; index++)
          () async {
            try {
              return await session.fetchHistoryWithRetry(
                filters[index],
                isCurrent: () =>
                    ref.mounted && generation == _subscriptionGeneration,
              );
            } catch (_) {
              failed.add(index);
              return const <NostrEvent>[];
            }
          }(),
      ]);
      reads.addAll(results);
    }
    return (
      events: reads.expand((read) => read).toList(),
      failed: failed,
      reads: reads,
    );
  }

  FeedItem _feedItem(NostrEvent event, {required String category}) {
    return FeedItem(
      id: event.id,
      kind: event.kind,
      pubkey: event.pubkey,
      content: event.content,
      createdAt: event.createdAt,
      channelId: event.channelId,
      channelName: '',
      tags: event.tags,
      category: category,
    );
  }

  Future<void> refresh() async {
    await _queueRefresh(_subscriptionGeneration);
  }
}

/// A generation-owned, in-flight hidden-DM resurface attempt. `generation` ties
/// the entry to the subscription that started it so a follower on a rebuilt
/// subscription never coalesces into a suspended attempt that will never
/// resume; `retry` records that a follower arrived mid-attempt.
class _PendingResurface {
  _PendingResurface(this.generation);

  final int generation;
  bool retry = false;
}

final activityProvider =
    AsyncNotifierProvider<ActivityNotifier, HomeFeedResponse>(
      ActivityNotifier.new,
    );
