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

// A null bound means the timestamp would release a hidden manual unread.
// The ordinary limit also respects messages excluded by the current filter.
typedef _ReadWindow = ({String frontier, int? through, int ordinary});

typedef _SwipeWrites = ({Map<String, int> timestamps, Map<String, int> exact});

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

void _applyPartialRead(ReadStateNotifier notifier, _PartialRead plan) {
  if (plan.watermark case final at?) {
    notifier.markContextRead(plan.frontier, at, explicit: true);
  }
  if (plan.exceptions.isNotEmpty) notifier.markMessagesRead(plan.exceptions);
}

// Separate the channel portion of a mixed All row. Dwell and own-mark
// receipts never supply a timestamp or consume the extra receipt allowance.
Map<String, int> _channelCandidates(
  InboxItem item,
  Map<String, int> marks,
  Map<String, int> individual,
) {
  final channel = <String, int>{};
  final thread = item.threadRootId != null;
  for (final e in item.groupItems) {
    if (!marks.containsKey(e.id)) continue;
    if (readsByOwnMark(e)) {
      individual[e.id] = marks.remove(e.id)!;
    } else if (thread && !isThreadReply(e.tags)) {
      channel[e.id] = marks.remove(e.id)!;
    }
  }
  return channel;
}

typedef _PartialRead = ({
  String frontier,
  int? watermark,
  Map<String, int> exceptions,
});

// Plan both scopes before clearing anything. Only receipts in excess of an
// ordinary swipe count. A manual unread blocks its scope even on fallback.
_SwipeWrites? _swipeWrites(
  InboxItem item,
  Map<String, int> marks,
  Map<String, int> individual, {
  required Map<String, int> channel,
  required _ReadWindow? channelWindow,
  required _ReadWindow? primary,
  required int? legacyThrough,
  required bool history,
  required _PartialRead Function(Map<String, int>?, Map<String, int>, int)?
  filtered,
}) {
  final timestamps = <String, int>{};
  final exact = Map.of(individual);
  final ordinary = <String>{
    ...individual.keys,
    if (!history || primary == null) ...marks.keys,
    if (filtered != null && primary != null)
      ...filtered(null, const {}, primary.ordinary).exceptions.keys,
  };
  bool overLimit(Map<String, int> receipts) =>
      receipts.keys.where((id) => !ordinary.contains(id)).length >
      inboxSwipeExceptionLimit;

  // A channel timestamp can cover older replies too. A legacy seed by
  // itself is never evidence for advancing either timestamp.
  if (channelWindow != null) {
    final cap = channelWindow.through;
    final through =
        cap != null &&
            channel.values.where((v) => v > cap).length >
                inboxSwipeExceptionLimit
        ? channelWindow.ordinary
        : cap;
    if (through != null &&
        channel.values.any(
          (v) => v <= through && (legacyThrough == null || v > legacyThrough),
        )) {
      timestamps[channelWindow.frontier] = through;
      if (legacyThrough != null) {
        marks.removeWhere((_, v) => v <= legacyThrough);
      }
    }
    final sent = timestamps[channelWindow.frontier];
    for (final e in channel.entries) {
      if (sent == null || e.value > sent) exact[e.key] = e.value;
    }
  }

  _SwipeWrites propose(int? through) {
    if (primary != null && through != null && marks.isNotEmpty) {
      final frontier = primary.frontier;
      final partial = filtered?.call(marks, exact, through);
      final plan = partial == null
          ? inboxReadPlan(item, frontier, through, marks, exact)
          : (timestamp: partial.watermark, exceptions: partial.exceptions);
      final at = plan.timestamp;
      if (at != null &&
          (legacyThrough == null ||
              marks.values.any((v) => v > legacyThrough && v <= at))) {
        return (
          timestamps: {...timestamps, frontier: at},
          exact: plan.exceptions,
        );
      }
    }
    return (timestamps: timestamps, exact: {...exact, ...marks});
  }

  final bounded = propose(primary?.through);
  if (!overLimit(bounded.exact)) return bounded;
  // Cross matching late arrivals only as far as the ordinary writer would.
  if (primary == null ||
      primary.through == null ||
      primary.through == primary.ordinary) {
    return null;
  }
  final fallback = propose(primary.ordinary);
  return overLimit(fallback.exact) ? null : fallback;
}
