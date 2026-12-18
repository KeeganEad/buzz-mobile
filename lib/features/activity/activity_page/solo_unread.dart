part of '../activity_page.dart';

/// A message reminder is local to this device. Only an original channel
/// reminder can be restored as a synced channel flag.
void _restoreSoloUnread(
  BuildContext context,
  WidgetRef ref,
  InboxItem item,
  String key,
  String? myPk,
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
              isDm: false,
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

bool _laterSoloItem(FeedItem next, FeedItem current) {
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
