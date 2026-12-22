part of '../activity_page.dart';

typedef _ManualTarget = ({Channel channel, String key});

/// Only explicit message keys supply content. Keep snapshots by message so
/// clearing one mark can't displace another in the same conversation.
void _collectManualPreviews(
  WidgetRef ref, {
  required Map<String, String> marks,
  required List<Channel> flagged,
  required Map<String, Channel> channelById,
  required Iterable<InboxItem> allItems,
  required Map<String, String> manualHistory,
  required Set<String> covered,
  required Map<String, int> localUnread,
  required bool anyone,
  required bool Function(FeedItem) matchesSender,
  required Iterable<String> legacy,
  required List<_ManualTarget> manual,
  required Map<String, FeedItem> previews,
  required Set<String> unavailable,
  required Set<String> savedOnly,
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
  final feedById = {
    for (final row in allItems)
      for (final e in row.groupItems) e.id: e,
  };
  final flaggedIds = {for (final c in flagged) c.id};
  manualHistory.removeWhere(
    (id, _) => !saved.containsKey(id) && !feedById.containsKey(id),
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
    final event = saved[id] ?? feedById[id];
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
    final event = saved[id] ?? feedById[id];
    if (event == null || event.channelId != entry.value) continue;
    final channel = channelById[event.channelId];
    if (channel == null || covered.contains(id)) continue;
    final key = msgContextKey(id);
    final forced = marks[key] == channel.id;
    if (!forced && localUnread.containsKey(id)) continue;
    if (!forced && !anyone && feedById.containsKey(id) && !stale(id)) {
      continue;
    }
    covered.add(id);
    if (!matchesSender(event)) continue;
    relevant.add(id);
    if (!feedById.containsKey(id)) {
      savedOnly.add(id);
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

/// Return the original DM events for the normal coverage check. A reminder
/// outside the feed must never raise the timestamp of that group.
InboxItem? _readPreviewEvents(
  WidgetRef ref,
  InboxItem item, {
  required Set<String> savedOnly,
  required Set<String> recapRead,
  required Set<String> previewIds,
  required bool joinedHome,
  required bool Function(String) isDm,
}) {
  final current = ref.read(readStateProvider);
  final local = ref.read(inboxLocalStateProvider).unreadBaselines;
  final ids = groupedInboxItemIds(item);
  final dm = !joinedHome && item.conversationId.startsWith('dm:');
  final feed = <FeedItem>[];
  final messages = <String, int>{};

  for (final event in item.groupItems) {
    if (joinedHome && !previewIds.contains(event.id)) continue;
    final saved = savedOnly.contains(event.id);
    final explicit =
        !saved &&
        (current.isForcedUnread(msgContextKey(event.id)) ||
            local.containsKey(event.id));
    final needsRead =
        explicit ||
        (!recapRead.contains(event.id) &&
            !isInboxEventRead(event, markerOf: current.effectiveTimestamp));
    if (dm && !saved) {
      if (needsRead) feed.add(event);
    } else if (needsRead) {
      messages[event.id] = event.createdAt;
    }
  }
  ref.read(inboxLocalStateProvider.notifier).clearUnread(ids);
  final notifier = ref.read(readStateProvider.notifier);
  notifier.clearCovered(displayed: ids);
  if (messages.isNotEmpty) notifier.markMessagesRead(messages);
  return feed.isEmpty ? null : buildInboxItems(feed, isDmChannel: isDm).single;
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
