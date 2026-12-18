part of '../activity_page.dart';

/// A message reminder is local to this device. Only an original channel
/// reminder can be restored as a synced channel flag.
void _restoreSoloUnread(
  BuildContext context,
  WidgetRef ref,
  Channel channel,
  InboxItem item,
  NostrEvent original,
  bool local,
  String? myPk,
) {
  final thread = threadReferenceOf(original.tags);
  final marked = ref
      .read(readStateProvider.notifier)
      .markContextUnread(
        local ? msgContextKey(item.id) : channel.id,
        channelId: channel.id,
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
