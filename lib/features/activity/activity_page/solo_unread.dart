part of '../activity_page.dart';

typedef _ManualTarget = ({Channel channel, String key, FeedItem? target});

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
        manual.add((channel: channel, key: key, target: null));
      }
      continue;
    }
    final id = key.substring(4);
    if (covered.contains(id)) continue;
    final event = saved[id] ?? feedById[id];
    if (event == null || event.channelId != channel.id) {
      if (anyone) {
        manual.add((channel: channel, key: key, target: null));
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
    if (!forced && (stale(id) || (!anyone && feedById.containsKey(id)))) {
      continue;
    }
    covered.add(id);
    if (!matchesSender(event)) continue;
    relevant.add(id);
    if (stale(id)) {
      manual.add((channel: channel, key: key, target: event));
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
  FeedItem? target,
  DateTime today,
  String? viewer,
  bool solo,
  bool chronological,
  VoidCallback clear,
  MagneticStack stack,
  int position,
  BorderRadius? radius,
) {
  void open() => openConversation(
    context,
    ConversationTarget(
      channel: channel,
      messageId:
          target?.id ?? (key.startsWith('msg:') ? key.substring(4) : null),
      threadRootId: target?.threadHeadId,
    ),
  );
  if (target != null) {
    // Keep the destination and identity, but do not render stale text,
    // attachments or actions based on the superseded message.
    final safe = _unavailable(target, channel, solo);
    return _InboxRow(
      stack: stack,
      position: position,
      section: 'Unread',
      segmentRadius: radius,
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
      onMarkRead: (_) => clear(),
      onMarkUnread: () {},
    );
  }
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
  Map<InboxItem, Map<String, int>> soloMarks,
  Map<String, FeedItem> previews,
  List<_ManualTarget> manual,
  bool Function(String) isDm,
  Iterable<String> legacy,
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
  manual.removeWhere(
    (mark) =>
        mark.target != null &&
        attach(
          _unavailable(
            mark.target!,
            mark.channel,
            mark.channel.isSoloChat(legacy),
          ),
        ),
  );
  for (final entry in additions.entries) {
    rows.remove(entry.key);
    rows.addAll(
      buildInboxItems([
        ...entry.key.groupItems,
        ...entry.value,
      ], isDmChannel: isDm),
    );
  }
}
