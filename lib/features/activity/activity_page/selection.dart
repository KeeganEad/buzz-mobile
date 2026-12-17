part of '../activity_page.dart';

/// Snapshot only the openers that can move between these two filters.
/// Participation itself is mutable, so compare membership by value.
@immutable
class _JoinedOpeners {
  const _JoinedOpeners(this.ids);
  final Set<String> ids;

  @override
  bool operator ==(Object other) =>
      other is _JoinedOpeners && setEquals(ids, other.ids);

  @override
  int get hashCode => Object.hashAllUnordered(ids);
}

bool _canRetainActivity(
  WidgetRef ref,
  FeedItem target,
  Channel? channel,
  bool Function(WidgetRef, String, String)? previewUnavailable,
) =>
    channel != null &&
    channel.isMember &&
    !channel.isArchived &&
    !(previewUnavailable?.call(ref, channel.id, target.id) ?? false) &&
    !ref
        .read(channelsProvider.notifier)
        .isUnreadDeleted(target.id, channelId: channel.id);

bool _usesThreadScope(
  InboxItem item, {
  required bool dm,
  required bool partial,
}) {
  final root = item.threadRootId;
  // Partial DM reads always advance the conversation, even for a single thread.
  if (root == null || (dm && partial)) return false;
  return !dm ||
      item.groupItems.every(
        (e) =>
            isThreadReply(e.tags) && threadReferenceOf(e.tags).rootId == root,
      );
}

bool _soloRead(
  Map<String, int>? marks,
  InboxItem item,
  ReadStateState reads,
  InboxLocalState local,
) {
  if (marks == null) return true;
  final channel = item.item.channelId!;
  return marks.entries.every(
    (e) =>
        !reads.isForcedUnread(msgContextKey(e.key)) &&
        !local.unreadBaselines.containsKey(e.key) &&
        [
          channel,
          activityContextKey(channel),
          msgContextKey(e.key),
        ].any((key) => (reads.effectiveTimestamp(key) ?? 0) >= e.value),
  );
}

bool _activityRowRead(
  InboxItem item,
  ReadStateState readState,
  InboxLocalState localState,
) =>
    !item.groupItems.any(
      (e) => readState.isForcedUnread(msgContextKey(e.id)),
    ) &&
    isInboxItemDone(
      item,
      markerOf: readState.effectiveTimestamp,
      rawMarkerOf: (contextId) => readState.contexts[contextId],
      localUnreadOverrides: localState.unreadBaselines,
      localDoneSet: localState.doneIds,
    );

// Charge only receipts that replace a normal timestamp. In All, addressed
// broadcasts use the channel mark, alongside ordinary replies on the thread.
// Filtered thread rows already send broadcasts individually.
({
  bool exactOnly,
  Map<String, int> cost,
  int Function(Map<String, int>) extraFor,
})
_swipeBudget(
  InboxItem item,
  Map<String, int> marks, {
  required bool dm,
  required bool partial,
  required int? seed,
}) {
  final root = item.threadRootId;
  bool covered(FeedItem e) => inboxTimestampCovers(e, dm: dm, root: root);
  final cost = <String, int>{
    for (final e in item.groupItems)
      if (marks.containsKey(e.id) &&
          (partial || seed == null ? covered(e) : dm || !readsByOwnMark(e)))
        e.id: e.createdAt,
  };
  final exactOnly =
      seed != null &&
      !item.groupItems.any(
        (e) => e.createdAt > seed && marks.containsKey(e.id) && covered(e),
      );
  return (
    exactOnly: exactOnly,
    cost: cost,
    extraFor: (exceptions) =>
        seed == null ? 0 : cost.keys.where(exceptions.containsKey).length,
  );
}
