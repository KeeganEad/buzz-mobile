part of 'catch_up_feed.dart';

// Current-account rows can be displayed before every history query succeeds.
// Initialization can finish before a timed-out first read snapshot retries.
final _attentionSourcesReadyProvider = Provider((ref) {
  final readsReady = ref.watch(
    readStateProvider.select((reads) => reads.isReady && !reads.loadPending),
  );
  final channelsReady = ref.watch(
    channelsProvider.select(
      (channels) => !channels.isLoading && channels.asData != null,
    ),
  );
  return readsReady && channelsReady && ref.watch(myPubkeyProvider) != null;
});

/// Publish known updates after read sync. Only a complete window can clear the icon.
final attentionBadgeProvider = Provider<int?>((ref) {
  final auth = ref.watch(authProvider);
  if (auth.isLoading) return null;
  switch (auth.asData?.value.status) {
    case AuthStatus.unauthenticated:
      return 0;
    case AuthStatus.authenticated:
      if (!ref.watch(_attentionSourcesReadyProvider)) return null;
      // A cached recap can contain rows from the previous community.
      final count = ref.watch(_activityAvailableProvider)
          ? ref.watch(catchUpCountProvider)
          : ref.watch(_attentionInventoryProvider).count;
      if (count == 0 && !ref.watch(catchUpCountReadyProvider)) return null;
      return count;
    default:
      return null;
  }
});

final attentionDotProvider = Provider<bool>((ref) {
  if (!ref.watch(catchUpCountReadyProvider)) {
    return ref.watch(unreadBadgeProvider) == UnreadBadge.unread;
  }
  return (ref.watch(catchUpCountProvider) ?? 0) > 0;
});

/// Keep the same conversation boundaries as Summary, including separate
/// DM threads and one latest preview per Solo chat.
final attentionGroupsProvider = Provider.autoDispose<List<AttentionGroup>?>((
  ref,
) {
  final cached = ref.watch(homeCachedFeedProvider);
  if (cached == null && !ref.watch(_attentionSourcesReadyProvider)) return null;
  final live = cached == null ? ref.watch(_catchUpGroupsProvider) : null;
  // Until history settles, let All Activity read its own conversation
  // rows with one marker per DM or thread. Solo has no equivalent row.
  final soloOnly = cached == null && !ref.watch(catchUpCountReadyProvider);
  final entries = soloOnly
      ? live!.entries.where((entry) => entry.section == 'Solo')
      : cached ?? live!.entries;
  final dms = soloOnly ? null : live?.dms;
  final original = {
    if (!soloOnly)
      for (final row in ref.watch(_homeInboxProvider))
        for (final event in row.groupItems) event.id: event,
  };
  return [
    for (final dm in dms ?? const <_DmGroup>[])
      (
        soloMessages: const <NostrEvent>[],
        events: [
          for (final event in dm.messages)
            original[event.id] ??
                FeedItem(
                  id: event.id,
                  kind: event.kind,
                  pubkey: event.pubkey,
                  content: event.content,
                  createdAt: event.createdAt,
                  channelId: dm.channel.id,
                  channelName: dm.channel.name,
                  tags: event.tags,
                  category: 'activity',
                ),
        ],
      ),
    for (final entry in entries)
      (
        soloMessages: entry.section == 'Solo'
            ? entry.channelMessages
            : const <NostrEvent>[],
        events: [
          for (final event in {
            entry.messageId: FeedItem(
              id: entry.messageId,
              kind: entry.messageKind,
              pubkey: entry.author,
              content: entry.message,
              createdAt: entry.at,
              channelId: entry.channel.id,
              channelName: entry.channel.name,
              tags: entry.tags,
              category: switch (entry.section) {
                'Solo' => 'solo',
                'Mentions' => 'mention',
                _ => 'activity',
              },
            ),
            if (entry.section != 'Solo') ...{
              for (final e in entry.channelMessages)
                e.id: FeedItem(
                  id: e.id,
                  kind: e.kind,
                  pubkey: e.pubkey,
                  content: e.content,
                  createdAt: e.createdAt,
                  channelId: entry.channel.id,
                  channelName: entry.channel.name,
                  tags: e.tags,
                  category: entry.mentionIds.contains(e.id)
                      ? 'mention'
                      : 'activity',
                ),
              for (final id in entry.marks.keys) id: ?original[id],
            },
          }.values)
            event,
        ],
      ),
  ];
});

// Scope each cache to one account and observed registry.
final _soloBadgeCacheProvider = Provider((ref) {
  ref.watch(channelsProvider.notifier);
  ref.watch(relayConfigProvider);
  ref.watch(myPubkeyProvider);
  return <String, _SoloBadge>{};
});

typedef _SoloBadge = ({int revision, Map<String, int?> markers, bool unread});

bool _soloUnread(
  String id,
  Map<String, Map<String, ObservedUnreadEvent>> observed,
  ReadStateState reads,
  Map<String, _SoloBadge> cache,
) {
  final revision = observed is ObservedUnreadSnapshot
      ? observed.revisionOf(id)
      : null;
  final old = cache[id];
  if (old != null &&
      old.revision == revision &&
      old.markers.entries.every(
        (m) => reads.effectiveTimestamp(m.key) == m.value,
      )) {
    return old.unread;
  }

  // A channel or catch-up read covers the entire prefix. Only records
  // beyond it depend on individual message and thread markers.
  final markers = <String, int?>{};
  int? marker(String key) =>
      markers.putIfAbsent(key, () => reads.effectiveTimestamp(key));
  final channel = marker(id) ?? 0;
  final activity = marker(activityContextKey(id)) ?? 0;
  final unread =
      observed[id]?.values.any((record) {
        final e = record.recapEvent;
        if (record.activityEvent != null ||
            e == null ||
            e.createdAt <= channel ||
            (record.channelCatchUp && e.createdAt <= activity) ||
            e.content.trim().isEmpty) {
          return false;
        }
        return e.createdAt >
            (observedUnreadEventReadAt(record, id, marker) ?? 0);
      }) ??
      false;
  if (revision != null) {
    cache[id] = (revision: revision, markers: markers, unread: unread);
  }
  return unread;
}

/// Count distinct unread destinations, without building, sorting or naming
/// cards. A relay item and its observed copy share the same destination.
final _attentionInventoryProvider = Provider((ref) {
  final reads = ref.watch(readStateProvider);
  final local = ref.watch(inboxLocalStateProvider);
  final legacy = ref.watch(meGroupsProvider).asData?.value.channels ?? [];
  final joined = {
    for (final c
        in ref.watch(channelsProvider).asData?.value ?? const <Channel>[])
      if (c.isMember && !c.isArchived) c.id: c,
  };
  final scopes = <String?, Set<String>>{};
  void add(String? channel, String key) => (scopes[channel] ??= {}).add(key);
  final viewer = ref.watch(myPubkeyProvider);
  for (final row in ref.watch(_homeInboxProvider)) {
    final id = row.item.channelId;
    final channel = joined[id];
    if (id == null) {
      if (!local.doneIds.contains(row.id) ||
          local.unreadBaselines.containsKey(row.id)) {
        add(null, row.conversationId);
      }
      continue;
    }
    for (final e in _unreadRowEvents(row, reads, local)) {
      // A retained feed can outlive membership in the conversation.
      if (channel == null && e.category == 'activity') continue;
      if (channel?.isDm == true && _dmMessage(e, viewer)) {
        add(id, 'dm:${threadReferenceOf(e.tags).rootId}');
      } else {
        add(id, row.conversationId);
      }
    }
  }
  final observed = ref
      .read(channelsProvider.notifier)
      .observedUnreadEventsByChannel;
  final forced = reads.locallyForcedChannelIds;
  final cache = ref.watch(_soloBadgeCacheProvider);
  cache.removeWhere((id, _) => !joined.containsKey(id));
  final manual = <Channel>[];
  for (final c in joined.values) {
    // DM recaps already enter the inbox as Activity events. Only Solo
    // can contribute a recap that did not appear in those rows.
    if (!c.isDm &&
        c.isSoloChat(legacy) &&
        _soloUnread(c.id, observed, reads, cache)) {
      add(c.id, 'solo');
    }
    if (forced.contains(c.id) && !scopes.containsKey(c.id)) manual.add(c);
  }
  return (
    count: scopes.values.fold<int>(
      manual.length,
      (sum, keys) => sum + keys.length,
    ),
    manual: manual,
  );
});

final manualInboxChannelsProvider = Provider.autoDispose<List<Channel>>(
  (ref) => ref.watch(_attentionSourcesReadyProvider)
      ? ref.watch(_attentionInventoryProvider).manual
      : const [],
);

bool _dmMessage(FeedItem e, String? viewer) =>
    EventKind.channelMessageEventKinds.contains(e.kind) &&
    e.pubkey != viewer &&
    e.displayContent.trim().isNotEmpty;

Iterable<FeedItem> _unreadRowEvents(
  InboxItem row,
  ReadStateState reads,
  InboxLocalState local,
) {
  late final raw = inboxItemReadAt(row, markerOf: (key) => reads.contexts[key]);
  return row.groupItems.where((e) {
    final manual = local.unreadBaselines[e.id];
    return reads.isForcedUnread(msgContextKey(e.id)) ||
        !isInboxEventRead(e, markerOf: reads.effectiveTimestamp) ||
        (manual != null && raw <= manual);
  });
}
