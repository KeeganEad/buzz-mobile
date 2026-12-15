import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/mentions/mention_tags.dart';
import '../../shared/relay/relay.dart';
import '../channels/channel.dart';
import '../channels/channel_management_provider.dart';
import '../channels/channel_mutes/channel_mutes_provider.dart';
import '../channels/channels_provider.dart';
import '../../shared/channels/edit_authority.dart';
import '../../shared/channels/message_edits.dart';
import '../../shared/channels/saved_message_store.dart'
    show savedRelayAuthorProvider;
import '../../shared/profile/verified_profile_owner.dart';
import '../../shared/agents/is_quiet_agent_message.dart';
import 'dm_resurface.dart';
import '../../shared/activity/feed_item.dart';
import 'inbox_item.dart';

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
  // The last fetch's messages, and each one's latest edit confirmed so far.
  Map<String, NostrEvent> _originals = const {};
  Map<String, String> _editedContent = const {};
  // The edits (and their deletions) last read for them; a failed read keeps
  // these, so confirmed edits stay shown.
  List<NostrEvent> _editEvents = const [];
  // One edit read at a time; triggers during it run one more read after it,
  // for the newest feed.
  bool _editReading = false;
  bool _editReadAgain = false;
  HomeFeedResponse? _editFeed;
  int _editFeedGeneration = 0;
  // Whether the next read covers every row, not only those not yet read.
  bool _editReadAll = false;
  // Rows a complete edit read has covered since the last full read.
  Set<String> _editsReadFor = const {};
  bool _refreshReadsAllEdits = false;
  // Live edits and deletions applied while the current read runs, kept when
  // its result replaces [_editEvents].
  List<NostrEvent> _liveSinceRead = [];
  // The evidence cross-signer edits need, listened to so evidence that
  // arrives later shows those edits.
  String? _authorityKey;
  final List<ProviderSubscription<Object?>> _authority = [];

  @override
  Future<HomeFeedResponse> build() async {
    ref.watch(relayConfigProvider);
    // Read again once per new connection, for what it missed and for live
    // subscriptions. The socket states on the way there (disconnected,
    // reconnecting) would each download the whole feed again.
    ref.listen(
      relaySessionProvider.select(
        (session) => session.status == SessionStatus.connected,
      ),
      (_, connected) {
        if (connected) ref.invalidateSelf();
      },
    );
    final sessionState = ref.read(relaySessionProvider);
    // React to the DM channel set (loading → data, membership changes) so a
    // cold start where channels resolve after the first fetch still surfaces
    // DMs without a manual refresh.
    ref.watch(channelsProvider.select(_dmChannelKey));

    final generation = ++_subscriptionGeneration;
    // A rebuild drops listeners made outside build.
    _authorityKey = null;
    _authority.clear();
    // Edits carry no `p` tag, so the addressed subscription never sees them;
    // the channel list hands over the edits and deletions it receives.
    ref.listen(liveEditsProvider, (_, events) {
      final editIds = {for (final edit in _editEvents) edit.id};
      bool targets(NostrEvent event, bool Function(String) known) => event.tags
          .any((tag) => tag.length >= 2 && tag[0] == 'e' && known(tag[1]));
      final applied = <NostrEvent>[];
      // In flush order, so a deletion may withdraw an edit of the same flush.
      for (final event in events) {
        if (event.kind == EventKind.streamMessageEdit) {
          if (!targets(event, _originals.containsKey)) continue;
          editIds.add(event.id);
        } else if (!targets(event, editIds.contains)) {
          continue;
        }
        applied.add(event);
      }
      if (applied.isEmpty) return;
      _liveSinceRead.addAll(applied);
      _editEvents = _dedupe([..._editEvents, ...applied]);
      _applyEdits();
    });
    final currentPubkey = ref.read(myPubkeyProvider)?.toLowerCase();
    final currentScope =
        '${ref.read(relayConfigProvider).baseUrl}\u0000$currentPubkey';
    if (_dmResurfaceScope != currentScope) {
      _dmResurfaceScope = currentScope;
      _pendingDmResurfaceRetry.clear();
      _editedContent = const {};
      _editEvents = const [];
      _editsReadFor = const {};
      _originals = const {};
      _editFeed = null;
    }
    _clearLiveSubscriptions();
    ref.onDispose(() {
      _subscriptionGeneration += 1;
      _clearLiveSubscriptions();
    });

    final response = await _fetch();
    if (generation != _subscriptionGeneration) return response;
    if (sessionState.status == SessionStatus.connected) {
      unawaited(_subscribeLive(generation));
    }
    _readEdits(response, all: true);
    return response;
  }

  Future<void> _subscribeLive(int generation) async {
    final myPk = ref.read(myPubkeyProvider);
    if (myPk == null || generation != _subscriptionGeneration) return;

    final session = ref.read(relaySessionProvider.notifier);
    final since = DateTime.now().millisecondsSinceEpoch ~/ 1000 - 5;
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
          state = AsyncData(next);
          _readEdits(next, all: _refreshReadsAllEdits);
          _refreshReadsAllEdits = false;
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

  /// Stable identity for the joined DM channel set: null while channels are
  /// loading, otherwise the sorted member-DM ids. Keeps unrelated channel
  /// updates from refetching the feed.
  static String? _dmChannelKey(AsyncValue<List<Channel>> channels) {
    final value = channels.asData?.value;
    if (value == null) return null;
    final ids = [
      for (final channel in value)
        if (channel.isDm && channel.isMember) channel.id,
    ]..sort();
    return ids.join(',');
  }

  Future<HomeFeedResponse> _fetch() async {
    final generation = _subscriptionGeneration;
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
    // channelsProvider watch above).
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
    final fetched = await _queryWithWebSocketFallback(session, filters);
    final refill = await _refillPastQuiet(session, filters, fetched.events);
    final events = [
      for (final event in fetched.events)
        if (!isQuietAgentMessage(event.tags)) event,
      ...refill.events,
    ];

    // A newer build owns the lookup once this one is superseded.
    if (generation == _subscriptionGeneration) {
      _originals = {
        for (final event in events)
          if (EventKind.channelMessageEventKinds.contains(event.kind))
            event.id: event,
      };
    }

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

    return HomeFeedResponse(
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
      complete: fetched.complete && refill.complete,
    );
  }

  /// Quiet agent messages still count against each filter's relay limit, so a
  /// window full of them can hide older items. For each filter, rebuilds its
  /// own window from the batched result (the bridge concatenates every
  /// filter's newest `limit` matches), then pages past a window that lost
  /// items to the quiet filter, a few pages at most, refilling only up to the
  /// original limit. Returns the non-quiet events found on those pages, and
  /// whether every page read succeeded.
  Future<({List<NostrEvent> events, bool complete})> _refillPastQuiet(
    RelaySessionNotifier session,
    List<NostrFilter> filters,
    List<NostrEvent> fetched,
  ) async {
    const maxPages = 3;
    final found = <NostrEvent>[];
    var complete = true;
    for (final filter in filters) {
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

      var page = window(fetched);
      var visible = page.where((e) => !isQuietAgentMessage(e.tags)).length;
      for (var i = 0; i < maxPages; i++) {
        if (page.length < filter.limit || visible >= filter.limit) break;
        // The relay's composite cursor, so events sharing the boundary
        // second are not skipped.
        final last = page.last;
        final next = await _queryWithWebSocketFallback(session, [
          NostrFilter(
            kinds: filter.kinds,
            tags: filter.tags,
            limit: filter.limit,
            until: last.createdAt,
            extensions: {'before_id': last.id},
          ),
        ]);
        complete = complete && next.complete;
        page = window(next.events);
        final kept = page
            .where((e) => !isQuietAgentMessage(e.tags))
            .take(filter.limit - visible)
            .toList();
        found.addAll(kept);
        visible += kept.length;
      }
    }
    return (events: found, complete: complete);
  }

  /// Newest first, ties by ascending id: the relay's history order.
  static List<NostrEvent> _relayOrder(List<NostrEvent> events) =>
      events..sort((a, b) {
        final time = b.createdAt.compareTo(a.createdAt);
        return time != 0 ? time : a.id.compareTo(b.id);
      });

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

  /// The events for [filters], and whether every filter was read. A filter
  /// whose HTTP and websocket reads both fail contributes no events.
  Future<({List<NostrEvent> events, bool complete})>
  _queryWithWebSocketFallback(
    RelaySessionNotifier session,
    List<NostrFilter> filters, {
    bool Function()? current,
  }) async {
    try {
      return (events: await session.queryRelay(filters), complete: true);
    } catch (error) {
      debugPrint(
        '[ActivityNotifier] batched history query failed; '
        'using bounded websocket fallback: $error',
      );
    }
    // A superseded caller skips the fallback reads.
    if (current?.call() == false) {
      return (events: const <NostrEvent>[], complete: false);
    }

    const fallbackConcurrency = 4;
    final events = <NostrEvent>[];
    var complete = true;
    for (var start = 0; start < filters.length; start += fallbackConcurrency) {
      final end = start + fallbackConcurrency < filters.length
          ? start + fallbackConcurrency
          : filters.length;
      final results = await Future.wait(
        filters.sublist(start, end).map((filter) async {
          try {
            return await session.fetchHistory(filter);
          } catch (_) {
            complete = false;
            return const <NostrEvent>[];
          }
        }),
      );
      for (final result in results) {
        events.addAll(result);
      }
    }
    return (events: events, complete: complete);
  }

  /// Rows show the text the thread shows: the author's latest edit. Read
  /// after the rows publish, so a slow read never holds the feed; a failed
  /// read keeps the edits already confirmed.
  ///
  /// Open, reconnect and pull-to-refresh ([all]) read every row; a refresh
  /// for a live event reads only rows no earlier read covered. Live edits and deletions are applied without a
  /// read (see the [liveEditsProvider] listener).
  void _readEdits(HomeFeedResponse feed, {bool all = false}) {
    _editFeed = feed;
    _editFeedGeneration = _subscriptionGeneration;
    _editReadAll |= all;
    if (_editReading) {
      _editReadAgain = true;
      return;
    }
    _editReading = true;
    unawaited(() async {
      try {
        do {
          _editReadAgain = false;
          final all = _editReadAll;
          _editReadAll = false;
          final feed = _editFeed;
          if (feed == null) continue;
          await _foldEdits(_editFeedGeneration, feed, all: all);
        } while (_editReadAgain);
      } finally {
        _editReading = false;
      }
    }());
  }

  static const _editReadLimit = 500;

  Future<void> _foldEdits(
    int generation,
    HomeFeedResponse feed, {
    required bool all,
  }) async {
    final originals = [
      for (final item in feed.all)
        if (all || !_editsReadFor.contains(item.id)) ?_originals[item.id],
    ];
    if (originals.isEmpty) return;
    bool current() => generation == _subscriptionGeneration;
    // A feed queued before a rebuild belongs to the previous scope.
    if (!current()) return;
    _liveSinceRead = [];
    final session = ref.read(relaySessionProvider.notifier);
    final edits = await _queryWithWebSocketFallback(session, current: current, [
      NostrFilter(
        kinds: const [EventKind.streamMessageEdit],
        tags: {
          '#e': [for (final event in originals) event.id],
        },
        limit: _editReadLimit,
      ),
    ]);
    if (!current()) return;
    final removed = edits.events.isEmpty
        ? (events: const <NostrEvent>[], complete: true)
        : await _queryWithWebSocketFallback(session, current: current, [
            NostrFilter(
              kinds: const [EventKind.deletion, EventKind.nip29DeleteEvent],
              tags: {
                '#e': [for (final edit in edits.events) edit.id],
              },
              limit: _editReadLimit,
            ),
          ]);
    if (!current()) return;
    final read = [...edits.events, ...removed.events];
    // A full page may have left out some row's edits: keep those known.
    final whole =
        edits.complete &&
        removed.complete &&
        edits.events.length < _editReadLimit &&
        removed.events.length < _editReadLimit;
    final ids = {for (final event in originals) event.id};
    if (whole) _editsReadFor = all ? ids : {..._editsReadFor, ...ids};
    _editEvents = _dedupe(
      whole && all ? [...read, ..._liveSinceRead] : [..._editEvents, ...read],
    );
    _applyEdits();
  }

  static List<NostrEvent> _dedupe(List<NostrEvent> events) =>
      {for (final event in events) event.id: event}.values.toList();

  /// Folds [_editEvents] into the rows with the evidence held now.
  void _applyEdits() {
    if (_editEvents.isEmpty && _editedContent.isEmpty) return;
    final events = [..._originals.values, ..._editEvents];
    final authority = _watchAuthority(events);
    _editedContent = {
      for (final MapEntry(:key, :value) in latestMessageEdits(
        events,
        deletedEventIds(events),
        agentOwners: authority.owners,
        relayPubkey: authority.relayKey,
      ).entries)
        key: value.content,
    };
    // A fetch in flight applies [_editedContent] itself.
    final current = state.value;
    if (current == null || state.isLoading) return;
    // Untouched rows keep their identity.
    var changed = false;
    FeedItem refold(FeedItem item) {
      final event = _originals[item.id];
      final content = _editedContent[item.id] ?? event?.content;
      if (event == null || content == item.content) return item;
      changed = true;
      return _feedItem(event, category: item.category);
    }

    List<FeedItem> apply(List<FeedItem> items) => [
      for (final item in items) refold(item),
    ];
    final next = HomeFeedResponse(
      mentions: apply(current.mentions),
      needsAction: apply(current.needsAction),
      activity: apply(current.activity),
      agentActivity: apply(current.agentActivity),
      complete: current.complete,
    );
    if (changed) state = AsyncData(next);
  }

  /// The evidence cross-signer edits in [events] need, read as notifiers
  /// read it ([readEditAuthority]: no relay key lookup). Listens to the
  /// owners' verified profiles and the saved relay key, so evidence that
  /// arrives later folds again.
  EditAuthority _watchAuthority(List<NostrEvent> events) {
    final needs = editAuthorityNeeds(events);
    final owners = needs.owners;
    final key = '${needs.relayKey}:${owners.join(',')}';
    if (key != _authorityKey) {
      _authorityKey = key;
      for (final subscription in _authority) {
        subscription.close();
      }
      _authority.clear();
      for (final author in owners) {
        _authority.add(
          ref.listen(
            verifiedProfileOwnerProvider(author),
            (_, _) => _applyEdits(),
          ),
        );
      }
      // The saved relay key loads from disk; no live lookup is started.
      if (needs.relayKey) {
        _authority.add(
          ref.listen(savedRelayAuthorProvider, (_, _) => _applyEdits()),
        );
      }
    }
    return readEditAuthority(ref.read, events);
  }

  FeedItem _feedItem(NostrEvent event, {required String category}) {
    return FeedItem(
      id: event.id,
      kind: event.kind,
      pubkey: event.pubkey,
      content: _editedContent[event.id] ?? event.content,
      createdAt: event.createdAt,
      channelId: event.channelId,
      channelName: '',
      tags: event.tags,
      category: category,
    );
  }

  Future<void> refresh() async {
    // A pull-to-refresh also retries every row's edits.
    _refreshReadsAllEdits = true;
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

/// Activity items for the DM messages, mentions and eligible thread replies
/// the channel list received. Channel discovery already catches up and
/// subscribes to joined channels, so Activity, the bell and the icon have
/// these even when a history read fails, lags or misses them, and no extra
/// subscription or read is needed. They always belong to the current
/// community: the channel list resets when it changes.
final observedActivityItemsProvider = Provider<List<FeedItem>>((ref) {
  final channels =
      ref.watch(channelsProvider).asData?.value ?? const <Channel>[];
  final myPk = ref.watch(myPubkeyProvider);
  return [
    for (final event
        in ref.read(channelsProvider.notifier).observedActivityEvents(channels))
      FeedItem(
        id: event.id,
        kind: event.kind,
        pubkey: event.pubkey,
        content: event.content,
        createdAt: event.createdAt,
        channelId: event.channelId,
        channelName: '',
        tags: event.tags,
        category: myPk != null && tagsAddress(event.tags, myPk)
            ? 'mention'
            : 'activity',
      ),
  ];
});

/// Conversation-grouped inbox rows derived from the raw feed. DM messages
/// group by DM channel so one conversation renders as one row.
final inboxItemsProvider = Provider<List<InboxItem>>((ref) {
  final feed = ref.watch(activityProvider).value;
  final channelsNotifier = ref.read(channelsProvider.notifier);
  // A mute applies to DM traffic the feed already read, as the channel list
  // applies it to what it received; follows count only while it's muted, and
  // a follow change rebuilds this through the channel list. Mentions still
  // count.
  ref.watch(channelMutesProvider.select(ActivityNotifier._mutedKey));
  final muted = mutedChannelIdsOf(ref.read(channelMutesProvider));
  bool quieted(FeedItem item) {
    final channelId = item.channelId;
    if (item.category != 'activity' || channelId == null) return false;
    // Plain activity is DM traffic, and an unmuted DM is never filtered.
    if (!muted.contains(channelId)) return false;
    return !channelsNotifier.admitsUnread(
      NostrEvent(
        id: item.id,
        pubkey: item.pubkey,
        createdAt: item.createdAt,
        kind: item.kind,
        tags: item.tags,
        content: item.content,
        sig: '',
      ),
      channelId,
      isDm: true,
      muted: muted,
    );
  }

  final byId = <String, FeedItem>{
    for (final item in ref.watch(observedActivityItemsProvider)) item.id: item,
    // The addressed feed owns category precedence for overlapping events.
    // The channel list applies live deletions; the feed does not see them.
    for (final item in feed?.all ?? const <FeedItem>[])
      if (!quieted(item) &&
          !channelsNotifier.isUnreadDeleted(item.id, channelId: item.channelId))
        item.id: item,
  };
  return _inboxRows(ref, byId.values);
});

/// Inbox rows for only the events the channel list received. The icon reads
/// these while the feed loads, because a loading feed can still hold the
/// previous community's rows.
final observedInboxItemsProvider = Provider<List<InboxItem>>(
  (ref) => _inboxRows(ref, ref.watch(observedActivityItemsProvider)),
);

List<InboxItem> _inboxRows(Ref ref, Iterable<FeedItem> items) {
  final channels =
      ref.watch(channelsProvider).asData?.value ?? const <Channel>[];
  final dmChannelIds = {
    for (final channel in channels)
      if (channel.isDm) channel.id,
  };
  return buildInboxItems(items, isDmChannel: dmChannelIds.contains);
}
