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

Map<String, int> _displayedMarks(InboxItem item, List<NostrEvent>? solo) => {
  if (solo != null)
    for (final e in solo) e.id: e.createdAt
  else
    for (final e in item.groupItems) e.id: e.createdAt,
};

bool _heldRead(WidgetRef ref, InboxItem item, List<NostrEvent>? solo) {
  final reads = ref.read(readStateProvider);
  final local = ref.read(inboxLocalStateProvider);
  bool soloRead(String id, int at, List<List<String>> tags) =>
      !local.unreadBaselines.containsKey(id) &&
      !isPreviewMessageUnread(
        reads,
        channelId: item.item.channelId!,
        messageId: id,
        createdAt: at,
        tags: tags,
        solo: true,
      );
  if (solo != null) {
    return solo.every((e) => soloRead(e.id, e.createdAt, e.tags));
  }
  // A sender filter shows and marks only the Solo preview itself.
  final preview = item.item;
  if (preview.category == 'solo') {
    return soloRead(preview.id, preview.createdAt, preview.tags);
  }
  return _activityRowRead(item, reads, local);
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

// A full row can cross late arrivals after the shared allowance. The
// thread's cost also includes exact IDs left over from the channel plan.
bool _overGapLimit(Map<String, int> marks, int through, Set<String>? cost) {
  var extra = 0;
  for (final id in cost ?? marks.keys) {
    final at = marks[id];
    if (at == null || at > through) extra++;
    if (extra > inboxSwipeExceptionLimit) return true;
  }
  return false;
}

void _writeInboxTimestamp(
  WidgetRef ref,
  String channel,
  String frontier,
  int at,
) {
  ref.read(readStateProvider.notifier).markContextRead(frontier, at);
  if (frontier == channel) {
    ref
        .read(channelsProvider.notifier)
        .clearObservedUnreadCoveredByRead(channel, at);
  }
}

void _applyPartialRead(
  ReadStateNotifier notifier,
  ({String frontier, int? watermark, Map<String, int> exceptions}) plan,
) {
  if (plan.watermark case final at?) {
    notifier.markContextRead(plan.frontier, at, explicit: true);
  }
  if (plan.exceptions.isNotEmpty) notifier.markMessagesRead(plan.exceptions);
}

// Only charge receipts replacing ordinary timestamps. A mixed row in All
// can advance both the channel and the thread, including during replay.
// Filtered thread rows already send broadcasts individually.
(Set<String>, int?) _planSwipeMarks(
  InboxItem item,
  Map<String, int> marks,
  Map<String, int> individual, {
  required bool dm,
  required bool fullRow,
  required int? seed,
  required int? Function(Map<String, int>) channelLimit,
}) {
  final root = item.threadRootId;
  final mixed =
      fullRow &&
      !dm &&
      root != null &&
      item.groupItems.any(
        (e) => isChannelSentReply(e.tags) && !readsByOwnMark(e),
      );
  final cost = <String>{};
  final channel = <String, int>{};
  for (final e in item.groupItems) {
    if (!marks.containsKey(e.id)) continue;
    if (inboxTimestampCovers(e, dm: dm, root: root)) {
      cost.add(e.id);
    } else if (seed != null || mixed) {
      marks.remove(e.id);
      individual[e.id] = e.createdAt;
      if (fullRow && !readsByOwnMark(e)) {
        channel[e.id] = e.createdAt;
        cost.add(e.id);
      }
    }
  }
  if (channel.isEmpty) return (cost, null);
  final through = channelLimit(channel);
  if (through != null) {
    // The channel also covers older replies that cannot advance a
    // thread timestamp on their own.
    if (seed != null) marks.removeWhere((id, at) => at <= seed);
    individual.removeWhere(
      (id, at) => channel.containsKey(id) && at <= through,
    );
    cost.retainWhere(
      (id) => marks.containsKey(id) || individual.containsKey(id),
    );
  }
  return (cost, through);
}
