part of '../activity_page.dart';

typedef _ManualTarget = ({Channel channel, String key});

/// Only explicit message keys supply content. Keep snapshots by message so
/// clearing one mark can't displace another in the same conversation.
void _collectManualPreviews(
  WidgetRef ref, {
  required Map<String, String> marks,
  required List<Channel> flagged,
  required Map<String, Channel> channelById,
  required Map<String, String> manualHistory,
  required Set<String> covered,
  required Map<String, int> localUnread,
  required bool anyone,
  required bool Function(FeedItem) matchesSender,
  required Iterable<String> legacy,
  required List<_ManualTarget> manual,
  required Map<String, FeedItem> previews,
  required Set<String> unavailable,
  required Map<String, FeedItem> filteredFeed,
  required Set<String> recapRead,
  required ReadStateState reads,
}) {
  final saved = ref.watch(markedMessagesProvider);
  final invalid = ref.watch(soloPreviewInvalidationsProvider.notifier);
  final snapshots = ref.watch(markedMessagesProvider.notifier);
  bool stale(String id) => saved.containsKey(id)
      ? !snapshots.current(id, invalid)
      : invalid.contains(id);
  final relevant = <String>{};
  final flaggedIds = {for (final c in flagged) c.id};
  manualHistory.removeWhere(
    (id, _) =>
        !saved.containsKey(id) &&
        !filteredFeed.containsKey(id) &&
        !covered.contains(id),
  );
  for (final entry in marks.entries) {
    final channel = channelById[entry.value];
    if (channel == null || !channel.isMember || channel.isArchived) {
      continue;
    }
    final key = entry.key;
    if (!key.startsWith('msg:')) {
      if (anyone && flaggedIds.contains(channel.id)) {
        manual.add((channel: channel, key: key));
      }
      continue;
    }
    final id = key.substring(4);
    if (covered.contains(id)) continue;
    final event = saved[id] ?? filteredFeed[id];
    if (event == null || event.channelId != channel.id) {
      if (anyone) {
        manual.add((channel: channel, key: key));
      }
      continue;
    }
    manualHistory[id] = channel.id;
  }
  for (final entry in manualHistory.entries) {
    final id = entry.key;
    final event = saved[id] ?? filteredFeed[id];
    if (event == null || event.channelId != entry.value) continue;
    final channel = channelById[event.channelId];
    if (channel == null || covered.contains(id)) continue;
    final key = msgContextKey(id);
    final forced = marks[key] == channel.id;
    if (!forced && localUnread.containsKey(id)) continue;
    if (!forced && !anyone && filteredFeed.containsKey(id) && !stale(id)) {
      continue;
    }
    if (!filteredFeed.containsKey(id) && !matchesSender(event)) continue;
    relevant.add(id);
    if (!filteredFeed.containsKey(id)) {
      // Check original tags before an unavailable preview drops mention tags.
      final viewer = reads.pubkey;
      if (viewer != null &&
          (reads.effectiveTimestamp(activityContextKey(channel.id)) ?? 0) >=
              event.createdAt &&
          readByChannelCatchUp(
            isDm: channel.isDm,
            isReply: isThreadReply(event.tags) || isBroadcastReply(event.tags),
            highPriority: tagsAddress(event.tags, viewer),
          )) {
        recapRead.add(id);
      }
    }
    if (stale(id)) {
      if (!forced) filteredFeed.remove(id);
      if (forced) {
        unavailable.add(id);
        previews[id] = _unavailable(event, channel, channel.isSoloChat(legacy));
      }
      continue;
    }
    previews[id] = FeedItem(
      id: id,
      kind: event.kind,
      pubkey: event.pubkey,
      content: event.content,
      createdAt: event.createdAt,
      channelId: channel.id,
      channelName: channel.name,
      tags: event.tags,
      category: channel.isSoloChat(legacy) ? 'solo' : event.category,
    );
  }
  ref.watch(
    soloPreviewInvalidationsProvider.select(
      (_) => relevant.where(stale).length,
    ),
  );
}

/// A message reminder stays local even when restored from a row menu.
void _restoreManualUnread(
  BuildContext context,
  WidgetRef ref,
  FeedItem item,
  String? myPk,
  bool isDm,
) {
  final thread = threadReferenceOf(item.tags);
  final key = msgContextKey(item.id);
  final marked = ref
      .read(readStateProvider.notifier)
      .markContextUnread(
        key,
        channelId: item.channelId!,
        threadRootId: thread.parentId != null
            ? thread.rootId ?? thread.parentId
            : null,
        channelCatchUp:
            myPk != null &&
            readByChannelCatchUp(
              isDm: isDm,
              isReply: thread.parentId != null,
              highPriority: tagsAddress(item.tags, myPk),
            ),
      );
  if (!marked && context.mounted) {
    ScaffoldMessenger.maybeOf(context)?.showFeedbackSnackBar(
      const SnackBar(
        content: Text('Couldn’t mark this conversation unread. Try again.'),
      ),
      kind: ToastKind.error,
    );
  }
}

class _ManualAvatar extends ConsumerWidget {
  const _ManualAvatar({required this.channel});
  final Channel channel;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final viewer = ref.watch(myPubkeyProvider);
    final peer = (channel.isDm || channel.isSolo
        ? channel.participantPubkeys
              .where((pk) => pk != viewer)
              .toList()
              .singleOrNull
        : null);
    if (peer != null) {
      return _RowAvatar(
        pubkey: peer,
        profile: ref.watch(userCacheProvider.select((p) => p[peer])),
        isAgent: ref.watch(
          knownAgentPubkeysProvider.select((a) => a.contains(peer)),
        ),
      );
    }
    return CircleAvatar(
      radius: activityAvatarSize / 2,
      backgroundColor: context.controlSurface,
      child: Icon(
        channel.isDm || channel.isSolo
            ? BuzzIcons.messageCircle
            : BuzzIcons.hash,
        color: context.colors.onSurface,
      ),
    );
  }
}

Widget _manualFallback(
  BuildContext context,
  Channel channel,
  String key,
  VoidCallback clear,
  MagneticStack stack,
  int position,
  BorderRadius? radius,
) {
  void open() => openConversation(
    context,
    ConversationTarget(
      channel: channel,
      messageId: key.startsWith('msg:') ? key.substring(4) : null,
    ),
  );
  return InboxReadSwipe(
    stack: stack,
    position: position,
    section: 'Unread',
    segmentRadius: radius,
    id: 'manual-$key',
    segmentColor: radius == null ? null : _activityRowColor(context),
    fadeOnRead: true,
    onAction: clear,
    child: ListTile(
      title: Text(channel.name, style: activityUsernameTextStyle),
      contentPadding: _inboxRowPadding,
      leading: _ManualAvatar(channel: channel),
      onTap: open,
    ),
  );
}

FeedItem _unavailable(FeedItem target, Channel channel, bool solo) => FeedItem(
  id: target.id,
  kind: target.kind,
  pubkey: target.pubkey,
  createdAt: target.createdAt,
  channelId: channel.id,
  channelName: channel.name,
  category: solo ? 'solo' : target.category,
  content: 'Message preview unavailable',
  tags: [
    for (final tag in target.tags)
      if (tag.isNotEmpty && tag.first == 'e') tag,
  ],
);

// Home can supply a newer unread event outside the ordinary feed. Attach
// matching reminders before rendering so one swipe reads the whole group.
void _joinHomeReminders(
  Set<InboxItem> rows,
  Map<InboxItem, InboxItem> originalRows,
  Map<InboxItem, Map<String, int>> soloMarks,
  Map<String, FeedItem> previews,
  Map<String, FeedItem> filteredFeed,
  bool Function(String) isDm,
) {
  String group(FeedItem e) {
    final id = e.channelId;
    final thread = threadReferenceOf(e.tags);
    return thread.rootId ??
        thread.parentId ??
        (id != null && isDm(id) ? 'dm:$id' : e.id);
  }

  final byGroup = {
    for (final row in rows)
      if (!soloMarks.containsKey(row)) group(row.item): row,
  };
  final additions = <InboxItem, List<FeedItem>>{};
  bool attach(FeedItem event) {
    final row = byGroup[group(event)];
    if (row == null || row.item.channelId != event.channelId) return false;
    filteredFeed.remove(event.id);
    (additions[row] ??= []).add(event);
    return true;
  }

  previews.removeWhere((_, event) => attach(event));
  for (final entry in additions.entries) {
    rows.remove(entry.key);
    for (final joined in buildInboxItems([
      ...entry.key.groupItems,
      ...entry.value,
    ], isDmChannel: isDm)) {
      rows.add(joined);
      if (joined.conversationId == entry.key.conversationId) {
        originalRows[joined] = entry.key;
      }
    }
  }
}

/// Excluded feed messages cannot reappear through the saved-message cache.
/// Apply channel roles here, reserving cached sender checks for off-feed posts.
Map<String, FeedItem> _filterActivityFeed(
  Iterable<InboxItem> items,
  Set<String> covered,
  bool Function(FeedItem) matches,
) {
  final feed = <String, FeedItem>{};
  for (final row in items) {
    for (final event in row.groupItems) {
      if (covered.contains(event.id)) continue;
      if (matches(event)) {
        feed[event.id] = event;
      } else {
        covered.add(event.id);
      }
    }
  }
  return feed;
}

/// Keep original feed tags and timestamps even for unavailable text.
List<InboxItem> _activityRowsWithPreviews(
  Map<String, FeedItem> feed,
  Map<String, FeedItem> previews,
  Map<InboxItem, InboxItem> originals,
  bool Function(String) isDm,
) {
  final rows = buildInboxItems(feed.values, isDmChannel: isDm);
  if (previews.isEmpty) return rows;
  // Only regroup conversations that have a saved preview.
  final additions = <String, List<FeedItem>>{};
  for (final event in previews.values) {
    final id = event.channelId;
    final group = inboxConversationId(
      event.tags,
      event.id,
      dmChannelId: id != null && isDm(id) ? id : null,
    );
    (additions[group] ??= []).add(event);
  }
  final display = <InboxItem>[];
  for (final row in rows) {
    final extra = additions.remove(row.conversationId);
    if (extra == null) {
      display.add(row);
      continue;
    }
    final joined = buildInboxItems([
      for (final event in row.groupItems)
        if (!previews.containsKey(event.id)) event,
      ...extra,
    ], isDmChannel: isDm).single;
    originals[joined] = row;
    display.add(joined);
  }
  for (final extra in additions.values) {
    display.addAll(buildInboxItems(extra, isDmChannel: isDm));
  }
  display.sort((a, b) => b.latestActivityAt.compareTo(a.latestActivityAt));
  return display;
}

/// Clear reminders outside the feed separately. Never include their
/// timestamps in a channel or thread read.
void _clearSavedReminders(
  WidgetRef ref,
  InboxItem display,
  InboxItem? original,
  Set<String> recapRead,
) {
  final feedIds = {
    for (final event in original?.groupItems ?? const <FeedItem>[]) event.id,
  };
  final reads = ref.read(readStateProvider);
  final ids = <String>[];
  final messages = <String, int>{};
  for (final event in display.groupItems) {
    if (feedIds.contains(event.id)) continue;
    ids.add(event.id);
    if (!recapRead.contains(event.id) &&
        !isInboxEventRead(event, markerOf: reads.effectiveTimestamp)) {
      messages[event.id] = event.createdAt;
    }
  }
  if (ids.isEmpty) return;
  ref.read(inboxLocalStateProvider.notifier).clearUnread(ids);
  final notifier = ref.read(readStateProvider.notifier);
  notifier.clearCovered(displayed: ids);
  if (messages.isNotEmpty) notifier.markMessagesRead(messages);
}

// The catch-up scope covering a row: its thread, or its whole channel
// for a DM or top-level row.
String? _scopeOf(InboxItem item) {
  final threadRootId = item.conversationId.startsWith('dm:')
      ? null
      : item.threadRootId;
  return threadRootId != null
      ? threadContextKey(threadRootId)
      : item.item.channelId;
}
