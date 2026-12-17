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

(Map<int, ValueKey<String>>, Map<ValueKey<String>, int>) _swipeKeys(
  List<({String? heading, InboxItem item, bool read})> sections,
  String? selectedId,
  Set<InboxItem> attentionRows,
  bool Function(InboxItem) selected,
) {
  final swipeKeys = <int, ValueKey<String>>{};
  final indices = <ValueKey<String>, int>{};
  if (selectedId != null) {
    for (final (index, section) in sections.indexed) {
      if (section.read) break;
      final row = section.item;
      final opened = selected(row);
      if (!opened && !attentionRows.contains(row)) continue;
      final key = ValueKey(_swipeId(row, selectedId));
      // A selected history row takes priority over a separate preview
      // until catch-up merges their messages.
      final previous = indices[key];
      if (previous != null && !opened) continue;
      if (previous != null) swipeKeys.remove(previous);
      swipeKeys[index] = key;
      indices[key] = index;
    }
  }
  return (swipeKeys, indices);
}

String _swipeId(InboxItem row, String selectedId) {
  if (row.item.category == 'solo') return 'solo:${row.item.channelId}';
  if (!row.conversationId.startsWith('dm:')) return row.conversationId;
  final e = row.groupItems.firstWhere(
    (e) => e.id == selectedId,
    orElse: () => row.item,
  );
  return '${row.conversationId}:${threadReferenceOf(e.tags).rootId}';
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

// Only passive reads already local at drag start can be left on this device.
// A manual unread or a message read mid-gesture still needs the explicit read.
Set<String> _previousReads(WidgetRef ref, InboxItem item) {
  final reads = ref.read(readStateProvider);
  final manual = ref.read(inboxLocalStateProvider).unreadBaselines;
  return {
    for (final e in item.groupItems)
      if ((reads.contexts[msgContextKey(e.id)] ?? 0) >= e.createdAt &&
          !reads.isForcedUnread(msgContextKey(e.id)) &&
          !manual.containsKey(e.id) &&
          !readsByOwnMark(e))
        e.id,
  };
}

// Plan both scopes before clearing anything. Only receipts in excess of an
// ordinary swipe count. A manual unread blocks its scope even on fallback.
_SwipeWrites? _swipeWrites(
  InboxItem item,
  Map<String, int> marks,
  Map<String, int> individual, {
  required Set<String> priorReads,
  required Map<String, int> channel,
  required _ReadWindow? channelWindow,
  required _ReadWindow? primary,
  required int? legacyThrough,
  required bool history,
  required _PartialRead Function(Map<String, int>?, Map<String, int>, int)?
  filtered,
}) {
  late final ordinary = <String>{
    ...individual.keys.where((id) => !priorReads.contains(id)),
    if (!history || primary == null) ...marks.keys,
    if (filtered != null && primary != null)
      ...filtered(null, const {}, primary.ordinary).exceptions.keys,
  };
  bool overLimit(Map<String, int> receipts) =>
      receipts.length > inboxSwipeExceptionLimit &&
      receipts.keys.where((id) => !ordinary.contains(id)).length >
          inboxSwipeExceptionLimit;

  bool supported(Map<String, int> candidates, int at) =>
      legacyThrough == null ||
      candidates.values.any((v) => v > legacyThrough && v <= at);

  _SwipeWrites? propose(int? through, int? channelThrough) {
    final timestamps = <String, int>{};
    var exact = {...individual, ...channel};
    if (channelWindow != null &&
        channelThrough != null &&
        channel.values.any((v) => v <= channelThrough) &&
        supported(channel, channelThrough)) {
      timestamps[channelWindow.frontier] = channelThrough;
    }
    if (primary != null && through != null) {
      final frontier = primary.frontier;
      final partial = filtered?.call(marks, exact, through);
      final plan = partial == null
          ? inboxReadPlan(item, frontier, through, marks, exact)
          : (timestamp: partial.watermark, exceptions: partial.exceptions);
      final at = plan.timestamp;
      if (at != null && supported(marks, at)) {
        timestamps[frontier] = at;
        exact = plan.exceptions;
      } else {
        exact.addAll(marks);
      }
    } else {
      exact.addAll(marks);
    }
    // A channel mark also covers earlier thread replies and passive reads.
    final channelAt = timestamps[item.item.channelId];
    if (channelAt != null) {
      for (final e in item.groupItems) {
        if (e.createdAt <= channelAt && !readsByOwnMark(e)) exact.remove(e.id);
      }
    }
    if (overLimit(exact)) {
      exact.removeWhere(
        (id, _) =>
            priorReads.contains(id) &&
            individual.containsKey(id) &&
            !ordinary.contains(id),
      );
      if (overLimit(exact)) return null;
    }
    return (timestamps: timestamps, exact: exact);
  }

  final thread = primary?.through;
  final cap = channelWindow?.through;
  final bounded = propose(thread, cap);
  if (bounded != null) return bounded;
  // Cross the narrower scope first. A vetoed scope stays closed on retry.
  final wider = thread == null ? null : primary!.ordinary;
  if (wider != thread) {
    final retry = propose(wider, cap);
    if (retry != null) return retry;
  }
  if (cap == null || cap == channelWindow!.ordinary) return null;
  final retry = propose(thread, channelWindow.ordinary);
  return retry ??
      (wider == thread ? null : propose(wider, channelWindow.ordinary));
}
