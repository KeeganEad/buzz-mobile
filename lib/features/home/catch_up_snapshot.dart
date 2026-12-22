part of 'catch_up_feed.dart';

class _HomeSnapshot {
  _HomeSnapshot(this.storage, this.token);

  final HomeFeedSnapshotStorage storage;
  final HomeFeedSnapshotToken token;
  bool handedOff = false;
  bool groupsHandedOff = false;
  List<CatchUpEntry>? lastFeed;
}

final _homeSnapshotProvider = Provider<_HomeSnapshot?>((ref) {
  final scope = ref.watch(homeFeedSnapshotScopeProvider);
  if (scope == null) return null;
  scope.storage.load(scope.token).ignore();
  return _HomeSnapshot(scope.storage, scope.token);
});

final _homeSnapshotWriteProvider = Provider<VoidCallback?>((ref) {
  final snapshot = ref.watch(_homeSnapshotProvider);
  if (snapshot == null || !ref.watch(catchUpCountReadyProvider)) return null;
  final feed = ref.watch(catchUpFeedProvider);
  final directory = ref.read(channelsProvider.notifier);
  return () {
    if (identical(snapshot.lastFeed, feed)) return;
    snapshot.lastFeed = feed;
    late final observed = directory.observedUnreadEventsByChannel;
    snapshot.storage.write(snapshot.token, [
      for (final entry in feed.take(maxHomeFeedSnapshotCards + 1))
        _saveHomeCard(
          entry,
          entry.section == 'Solo' ? observed[entry.channel.id] : null,
        ),
    ]).ignore();
  };
});

/// Saves settled Home changes while the feed is visible.
void useHomeFeedSnapshotWriter(WidgetRef ref, {required bool visible}) {
  useEffect(() {
    if (!visible) return null;
    Timer? pending;
    final listener = ref.listenManual(_homeSnapshotWriteProvider, (_, write) {
      pending?.cancel();
      if (write != null) {
        pending = Timer(const Duration(milliseconds: 300), () {
          ref.read(_homeSnapshotWriteProvider)?.call();
        });
      }
    }, fireImmediately: true);
    return () {
      pending?.cancel();
      listener.close();
    };
  }, [visible]);
}

/// Saves settled changes from other tabs before the OS suspends the app.
void useHomeFeedSnapshotCheckpoint(WidgetRef ref) {
  useEffect(() {
    // A one-time read includes messages that arrived on another tab without
    // keeping Home's feed providers subscribed there.
    void checkpoint() => ref.read(_homeSnapshotWriteProvider)?.call();
    final lifecycle = AppLifecycleListener(
      onInactive: checkpoint,
      onHide: checkpoint,
    );
    return lifecycle.dispose;
  }, const []);
}

/// A saved feed bridges startup until live results can take over.
final homeCachedFeedProvider = Provider<List<CatchUpEntry>?>((ref) {
  final snapshot = ref.watch(_homeSnapshotProvider);
  if (snapshot == null) return null;
  // Live cards take over once Home's own sources load, before the group read
  // settles: a saved feed must not hide them (its group cards stay beside
  // them, see [_homeSavedGroupCardsProvider]).
  if (ref.watch(catchUpFeedReadyProvider)) snapshot.handedOff = true;
  if (snapshot.handedOff) return null;
  if (ref.watch(catchUpIncompleteProvider) &&
      ref.watch(
        relaySessionProvider.select(
          (session) => session.status == SessionStatus.connected,
        ),
      )) {
    // Once live results are visible, a disconnect must not restore old cards.
    snapshot.handedOff = true;
    return null;
  }
  return _restoreHomeCards(ref, snapshot);
});

/// The saved cards for group mentions, shown beside the live cards from when
/// those take over until the group read settles: the live feed has no group
/// mentions before then, and they must not vanish meanwhile.
final _homeSavedGroupCardsProvider = Provider<List<CatchUpEntry>>((ref) {
  final snapshot = ref.watch(_homeSnapshotProvider);
  if (snapshot == null || snapshot.groupsHandedOff) return const [];
  if (ref.watch(groupReadStatusProvider) == GroupReadStatus.settled) {
    snapshot.groupsHandedOff = true;
    return const [];
  }
  // While the whole saved feed shows, these are in it. Once it has handed
  // off, they stay through a failed read or a disconnect, until settled.
  if (ref.watch(homeCachedFeedProvider) != null) return const [];
  return [
    for (final card in _restoreHomeCards(ref, snapshot) ?? const [])
      if (_mentionsGroup(card)) card,
  ];
});

bool _mentionsGroup(CatchUpEntry card) =>
    readGroupMentionTags(card.tags).isNotEmpty ||
    // A DM card keeps no mention ids: its messages' own group tags say.
    card.channelMessages.any(
      (event) =>
          (card.channel.isDm || card.mentionIds.contains(event.id)) &&
          readGroupMentionTags(event.tags).isNotEmpty,
    );

List<CatchUpEntry>? _restoreHomeCards(Ref ref, _HomeSnapshot snapshot) {
  snapshot.storage.addListener(ref.invalidateSelf);
  ref.onDispose(() => snapshot.storage.removeListener(ref.invalidateSelf));
  final cards = snapshot.storage.read(snapshot.token);
  if (cards == null || cards.isEmpty) return null;
  final channels = ref.watch(channelsProvider).asData?.value;
  if (channels == null) return null;
  final joined = {
    for (final channel in channels)
      if (channel.isMember && !channel.isArchived) channel.id: channel,
  };
  final reads = ref.watch(readStateProvider);
  final local = ref.watch(inboxLocalStateProvider);
  final directory = ref.watch(channelsProvider.notifier);
  final restored = [
    for (final card in cards)
      if (joined[card.channelId] case final channel?)
        ?_restoreHomeCard(card, channel, directory, reads, local),
  ];
  return restored.isEmpty ? null : (restored..sort(_compareHomeCards));
}

final homeVisibleFeedProvider = Provider<List<CatchUpEntry>>((ref) {
  final cached = ref.watch(homeCachedFeedProvider);
  if (cached != null) return cached;
  final live = ref.watch(catchUpFeedProvider);
  final saved = ref.watch(_homeSavedGroupCardsProvider);
  if (saved.isEmpty) return live;
  // A saved card goes once live cards hold every message of it. Until then
  // it has an id of its own, apart from any live card's.
  final shown = {
    for (final e in live) ...[e.messageId, ...e.marks.keys],
  };
  final extra = [
    for (final card in saved)
      if (!{card.messageId, ...card.marks.keys}.every(shown.contains))
        (
          id: 'saved:${card.id}',
          channel: card.channel,
          messageId: card.messageId,
          messageKind: card.messageKind,
          threadId: card.threadId,
          replyHeadId: card.replyHeadId,
          replyRootId: card.replyRootId,
          section: card.section,
          source: card.source,
          title: card.title,
          channelMessages: card.channelMessages,
          message: card.message,
          tags: card.tags,
          author: card.author,
          kind: card.kind,
          at: card.at,
          marks: card.marks,
          mentionIds: card.mentionIds,
        ),
  ];
  return extra.isEmpty ? live : ([...live, ...extra]..sort(_compareHomeCards));
});

HomeFeedSnapshotCard _saveHomeCard(
  CatchUpEntry entry,
  Map<String, ObservedUnreadEvent>? observed,
) {
  final events = {for (final event in entry.channelMessages) event.id: event};
  events.putIfAbsent(
    entry.messageId,
    () => NostrEvent(
      id: entry.messageId,
      pubkey: entry.author,
      createdAt: entry.at,
      kind: entry.messageKind,
      tags: entry.tags,
      content: entry.message,
      sig: '',
    ),
  );
  for (final id in entry.marks.keys) {
    if (observed?[id]?.recapEvent case final event?) {
      events.putIfAbsent(id, () => event);
    }
  }
  return (
    id: entry.id,
    channelId: entry.channel.id,
    section: entry.section,
    source: entry.source,
    primaryId: entry.messageId,
    threadId: entry.threadId,
    events: events.values.toList(),
    mentionIds: entry.mentionIds,
  );
}

CatchUpEntry? _restoreHomeCard(
  HomeFeedSnapshotCard card,
  Channel channel,
  ChannelsNotifier directory,
  ReadStateState reads,
  InboxLocalState local,
) {
  final solo = card.section == 'Solo';
  final sourceCard = solo || channel.isDm;
  final events = card.events.where((event) {
    if (directory.isUnreadDeleted(event.id, channelId: channel.id)) {
      return false;
    }
    final thread = event.threadReference;
    final broadcast = isBroadcastReply(event.tags);
    final root = broadcast ? null : thread.rootId;
    final keys = [
      channel.id,
      msgContextKey(event.id),
      if (root != null) ...[
        threadContextKey(root),
        threadActivityContextKey(root),
      ],
      if (solo && !broadcast && thread.parentId == null)
        activityContextKey(channel.id),
    ];
    final readAt = maxReadAt(keys.map(reads.effectiveTimestamp));
    if (readAt == null ||
        event.createdAt > readAt ||
        reads.isForcedUnread(keys[1])) {
      return true;
    }
    // A device-local Inbox override survives until a stored frontier moves.
    final baseline = local.unreadBaselines[event.id];
    return !solo &&
        baseline != null &&
        (maxReadAt(keys.map((key) => reads.contexts[key])) ?? 0) <= baseline;
  }).toList();
  if (events.isEmpty) return null;
  final primary =
      events.where((event) => event.id == card.primaryId).firstOrNull ??
      events.reduce((a, b) {
        if (card.mentionIds.contains(a.id) != card.mentionIds.contains(b.id)) {
          return card.mentionIds.contains(a.id) ? a : b;
        }
        return a.createdAt >= b.createdAt ? a : b;
      });
  final thread = primary.threadReference;
  final section = sourceCard
      ? card.section
      : card.mentionIds.contains(primary.id)
      ? 'Mentions'
      : 'Thread replies';
  final source = channel.isDm
      ? card.source
      : card.source.startsWith('#')
      ? '#${channel.name}'
      : channel.name;
  return (
    id: card.id,
    channel: channel,
    messageId: primary.id,
    messageKind: primary.kind,
    replyHeadId: thread.parentId ?? primary.id,
    replyRootId: thread.rootId ?? primary.id,
    threadId: primary.id == card.primaryId
        ? card.threadId
        : isBroadcastReply(primary.tags) && card.threadId == null
        ? null
        : thread.parentId,
    section: section,
    source: source,
    title: sourceCard ? source : primary.content,
    channelMessages: solo
        ? [primary]
        : channel.isDm
        ? events
        : [
            for (final event in events)
              if (event.parentEventId != null) event,
          ],
    message: primary.content,
    tags: primary.tags,
    author: primary.pubkey,
    kind: sourceCard
        ? 'Source'
        : section == 'Mentions'
        ? 'Mentions'
        : 'Threads',
    at: primary.createdAt,
    marks: {for (final event in events) event.id: event.createdAt},
    mentionIds: {
      for (final event in events)
        if (card.mentionIds.contains(event.id)) event.id,
    },
  );
}
