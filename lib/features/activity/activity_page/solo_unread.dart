part of '../activity_page.dart';

/// A message reminder is local to this device. Only an original channel
/// reminder can be restored as a synced channel flag.
void _restoreManualUnread(
  BuildContext context,
  WidgetRef ref,
  InboxItem item,
  String key,
  String? myPk,
  bool isDm,
) {
  final thread = threadReferenceOf(item.item.tags);
  final local = key == msgContextKey(item.id);
  final marked = ref
      .read(readStateProvider.notifier)
      .markContextUnread(
        key,
        channelId: item.item.channelId!,
        threadRootId: local && thread.parentId != null
            ? thread.rootId ?? thread.parentId
            : null,
        channelCatchUp:
            local &&
            myPk != null &&
            readByChannelCatchUp(
              isDm: isDm,
              isReply: thread.parentId != null,
              highPriority: tagsAddress(item.item.tags, myPk),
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

bool _laterManualItem(FeedItem next, FeedItem current) {
  if (next.createdAt != current.createdAt) {
    return next.createdAt > current.createdAt;
  }
  NostrEvent event(FeedItem e) => NostrEvent(
    id: e.id,
    kind: e.kind,
    content: e.content,
    createdAt: e.createdAt,
    tags: e.tags,
    pubkey: e.pubkey,
    sig: '',
  );
  return compareChannelTimelineEventsChronologically(
        event(next),
        event(current),
      ) >
      0;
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

Map<String, FeedItem> _manualMessages(
  Set<String> flagged,
  Map<String, ({String id, String key, FeedItem event})> history,
  Map<String, String> targets,
  Map<String, FeedItem> saved,
  Iterable<InboxItem> rows,
  String? viewer,
  NostrEvent? Function(String) latest,
) {
  final selected = <String, FeedItem>{};
  for (final id in {...flagged, ...history.keys}) {
    if (!flagged.contains(id)) {
      selected[id] = history[id]!.event;
      continue;
    }
    final target = targets[id];
    if (target != null) {
      final snapshot = saved[target];
      if (snapshot != null && snapshot.channelId == id) selected[id] = snapshot;
      continue;
    }
    final post = latest(id);
    if (post == null || post.pubkey == viewer) continue;
    selected[id] = FeedItem(
      id: post.id,
      kind: post.kind,
      pubkey: post.pubkey,
      content: post.content,
      createdAt: post.createdAt,
      channelId: id,
      channelName: '',
      tags: post.tags,
      category: viewer != null && tagsAddress(post.tags, viewer)
          ? 'mention'
          : 'channel',
    );
  }
  for (final row in rows) {
    for (final e in row.groupItems) {
      final id = e.channelId;
      if (id == null ||
          !flagged.contains(id) ||
          !EventKind.channelMessageEventKinds.contains(e.kind) ||
          e.content.trim().isEmpty) {
        continue;
      }
      final target = targets[id];
      if (target == null ? e.pubkey == viewer : target != e.id) continue;
      final previous = selected[id];
      if (previous == null ||
          (previous.id == e.id && target == null) ||
          _laterManualItem(e, previous)) {
        selected[id] = e;
      }
    }
  }
  return selected;
}

void _includeMissingMarks(
  Set<String> flagged,
  Map<String, String> marks,
  Map<String, FeedItem> saved,
  Set<String> covered,
  Iterable<InboxItem> rows,
) {
  final missing = <String, String>{};
  for (final entry in marks.entries) {
    if (!entry.key.startsWith('msg:') || flagged.contains(entry.value)) {
      continue;
    }
    final id = entry.key.substring(4);
    if (!covered.contains(id) && saved[id]?.channelId == entry.value) {
      missing[id] = entry.value;
    }
  }
  if (missing.isEmpty) return;
  for (final row in rows) {
    for (final event in row.groupItems) {
      missing.remove(event.id);
      if (missing.isEmpty) return;
    }
  }
  flagged.addAll(missing.values);
}

Widget _manualFallback(
  BuildContext context,
  Channel channel,
  FeedItem? target,
  DateTime today,
  String? viewer,
  bool solo,
  bool chronological,
  VoidCallback clear,
) {
  void open() => openConversation(
    context,
    ConversationTarget(
      channel: channel,
      messageId: target?.id,
      threadRootId: target?.threadHeadId,
    ),
  );
  if (target != null) {
    // Keep the destination and identity, but do not render stale text,
    // attachments or actions based on the superseded message.
    final safe = FeedItem(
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
    return _InboxRow(
      item: buildInboxItems([safe], isDmChannel: (_) => channel.isDm).single,
      today: today,
      channel: channel,
      currentPubkey: viewer,
      chronological: chronological,
      isDone: false,
      cachedIdentity: true,
      previewUnavailable: true,
      selected: null,
      onTap: open,
      onMarkRead: clear,
      onMarkUnread: () {},
    );
  }
  return InboxReadSwipe(
    id: 'manual-${channel.id}',
    onAction: clear,
    child: ListTile(
      title: Text(channel.name, style: activityUsernameTextStyle),
      contentPadding: _inboxRowPadding,
      leading: _ManualAvatar(channel: channel),
      onTap: open,
    ),
  );
}
