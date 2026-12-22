part of '../activity_page.dart';

/// Whether the marker [item] would move reads an unread event the row
/// didn't show, in the current inbox lists, or Activity's feed hasn't
/// loaded. Main's behaviour without a group read.
bool _outlivedRow(WidgetRef ref, InboxItem item) {
  if (!groupReadInPlayFrom(ref)) return false;
  final feed = ref.read(activityProvider);
  if (feed.asData == null || feed.isLoading) return true;
  final root = item.conversationId.startsWith('dm:') ? null : item.threadRootId;
  final channelRead = root == null ? null : groupedChannelReadTimestamp(item);
  final planned = <String, int>{
    root != null ? threadContextKey(root) : item.item.channelId!:
        item.latestActivityAt,
    if (channelRead != null) channelRead.channelId: channelRead.timestamp,
  };
  final reads = ref.read(readStateProvider);
  int? after(String context) {
    final now = reads.effectiveTimestamp(context);
    final next = planned[context];
    return now == null || next == null ? now ?? next : max(now, next);
  }

  final shown = groupedInboxItemIds(item).toSet();
  bool readUnseen(FeedItem e) =>
      !shown.contains(e.id) &&
      !isInboxEventRead(e, markerOf: reads.effectiveTimestamp) &&
      isInboxEventRead(e, markerOf: after);
  // The inbox lists, which hold only what can be read (no deleted,
  // muted or quiet events); the first follows Activity's feed.
  return [
    ...ref.read(inboxItemsProvider),
    ...ref.read(observedInboxItemsProvider),
  ].any((row) => [row.item, ...row.groupItems].any(readUnseen));
}
