import 'dart:math' show min, max;

import '../../shared/read_state/read_state_format.dart';
import '../../shared/activity/feed_item.dart';
import 'inbox_item.dart';

/// The newest read marker that reads one grouped [event], following the
/// unread badge's `observedUnreadEventReadAt`: the channel mark, the
/// event's own `msg:` mark, and for a thread reply `thread:<root>` and
/// `thread-activity:<root>`. Returns null for an event with no channel.
///
/// `activity:<channel>` never counts here. Activity rows hold only mentions,
/// needs-action and agent events addressed to the reader, eligible thread
/// replies, and DM messages. That catch-up mark reads none of those.
int? inboxEventReadAt(
  FeedItem event, {
  required int? Function(String contextId) markerOf,
}) {
  final channelId = event.channelId;
  if (channelId == null) return null;
  final rootId = isThreadReply(event.tags)
      ? threadReferenceOf(event.tags).rootId
      : null;
  return maxReadAt([
    markerOf(channelId),
    markerOf(msgContextKey(event.id)),
    if (rootId != null) ...[
      markerOf(threadContextKey(rootId)),
      markerOf(threadActivityContextKey(rootId)),
    ],
  ]);
}

/// Whether the marks read one grouped [event].
bool isInboxEventRead(
  FeedItem event, {
  required int? Function(String contextId) markerOf,
}) {
  final readAt = inboxEventReadAt(event, markerOf: markerOf);
  return readAt != null && event.createdAt <= readAt;
}

/// Split a swipe into candidates for a shared timestamp and individual
/// reads. Dwell on a held reply says nothing about earlier replies. Its
/// device-only mark still needs publishing unless a shared mark covers it.
(Map<String, int>, Map<String, int>) inboxSwipeMarks(
  Map<String, int> displayed,
  Iterable<FeedItem> held, {
  required int? Function(String) markerOf,
  required int? Function(String) publishableMarkerOf,
  int? legacyChannelThrough,
}) {
  final grouped = Map.of(displayed);
  final individual = <String, int>{};
  for (final event in held) {
    if (!isInboxEventRead(event, markerOf: markerOf)) continue;
    final at = grouped.remove(event.id);
    // Both the initial channel time and a passive message read can be
    // device-only. Neither proves the other device has seen the mention.
    int? shared(String key) =>
        key == event.channelId || key.startsWith(msgContextPrefix)
        ? publishableMarkerOf(key)
        : markerOf(key);
    if (at != null && !isInboxEventRead(event, markerOf: shared)) {
      individual[event.id] = at;
    }
  }
  // Older journals cannot distinguish a peer channel read from a seed.
  // Count ambiguous receipts against the exact-write budget. The caller
  // must skip timestamp planning while this boundary is present.
  if (legacyChannelThrough != null) {
    individual.removeWhere((id, at) {
      if (at > legacyChannelThrough) return false;
      grouped[id] = at;
      return true;
    });
  }
  return (grouped, individual);
}

/// The newest marker covering any grouped event of [item], or 0.
int inboxItemReadAt(
  InboxItem item, {
  required int? Function(String contextId) markerOf,
}) =>
    maxReadAt([
      for (final event in _groupedEvents(item))
        inboxEventReadAt(event, markerOf: markerOf),
    ]) ??
    0;

/// Whether the row is read ("done"): a local unread override wins until any
/// device reads past the marker it was set at ([rawMarkerOf], the stored
/// markers without the moving retention floor, defaulting to [markerOf]);
/// otherwise the row is done
/// when the marks read every grouped event. Each event is checked on its
/// own, because reading a channel marks mentions with per-message marks, so
/// reading the newest says nothing about the rest. Channel-less rows fall
/// back to the local done set.
bool isInboxItemDone(
  InboxItem item, {
  required int? Function(String contextId) markerOf,
  int? Function(String contextId)? rawMarkerOf,
  required Map<String, int> localUnreadOverrides,
  required Set<String> localDoneSet,
}) {
  final ids = groupedInboxItemIds(item);
  final baselines = [for (final id in ids) ?localUnreadOverrides[id]];
  if (baselines.isNotEmpty &&
      inboxItemReadAt(item, markerOf: rawMarkerOf ?? markerOf) <=
          baselines.reduce((a, b) => a > b ? a : b)) {
    return false;
  }

  if (item.item.channelId == null) return localDoneSet.contains(item.id);
  return _groupedEvents(
    item,
  ).every((event) => isInboxEventRead(event, markerOf: markerOf));
}

Iterable<FeedItem> _groupedEvents(InboxItem item) => {
  for (final event in [item.item, ...item.groupItems]) event.id: event,
}.values;

/// Whether marking a channel row read reads [event] only by its own `msg:`
/// mark: an unmentioned reply also sent to the channel. The channel's unread
/// registry reads it by that mark alone, and the channel marker would also
/// read every older message in the channel. A mention keeps the channel
/// marker path it had before these replies joined Activity.
bool readsByOwnMark(FeedItem event) =>
    event.category != 'mention' && isChannelSentReply(event.tags);

/// All event ids identified with the row — desktop's `getGroupedInboxItemIds`.
List<String> groupedInboxItemIds(InboxItem item) {
  return {item.id, item.item.id, ...item.groupItems.map((i) => i.id)}.toList();
}

/// The channel-level timestamp that marking a thread row read should also
/// advance — desktop's `getGroupedChannelReadTimestamp`. Only top-level
/// (non-thread-reply) grouped events count, so marking a thread read cannot
/// swallow unrelated channel messages. Replies that [readsByOwnMark] get
/// their own marks instead.
({String channelId, int timestamp})? groupedChannelReadTimestamp(
  InboxItem item,
) {
  final channelId = item.item.channelId;
  if (channelId == null) return null;

  int? timestamp;
  for (final groupItem in item.groupItems) {
    if (groupItem.channelId != channelId ||
        isThreadReply(groupItem.tags) ||
        readsByOwnMark(groupItem)) {
      continue;
    }
    if (timestamp == null || groupItem.createdAt > timestamp) {
      timestamp = groupItem.createdAt;
    }
  }
  return timestamp == null
      ? null
      : (channelId: channelId, timestamp: timestamp);
}

const inboxSwipeExceptionLimit = 16;

/// Only a whole conversation can cross a late reply. A filter can hide
/// earlier unreads, so its timestamp always stops before the gap.
/// Individual receipts never advance the conversation timestamp.
({int? timestamp, Map<String, int> exceptions}) inboxReadPlan(
  InboxItem item,
  String frontier,
  int through,
  Map<String, int> marks,
  Map<String, int> individual, {
  required bool fullRow,
}) {
  final root = item.threadRootId;
  final thread = root != null && frontier == threadContextKey(root);
  final exceptions = <String, int>{};
  final afterGap = <String, int>{};
  int? latest;
  for (final event in item.groupItems) {
    if (!marks.containsKey(event.id)) continue;
    if (thread &&
        (!isThreadReply(event.tags) ||
            threadReferenceOf(event.tags).rootId != root)) {
      exceptions[event.id] = event.createdAt;
      continue;
    }
    latest = max(latest ?? event.createdAt, event.createdAt);
    if (event.createdAt > through) {
      afterGap[event.id] = event.createdAt;
    }
  }
  // For a large swipe, include late arrivals up to the newest displayed
  // ordinary reply instead of publishing hundreds of message marks.
  if (fullRow && afterGap.length > inboxSwipeExceptionLimit) {
    through = latest!;
  } else {
    exceptions.addAll(afterGap);
  }
  // Solo can have earlier messages only in soloMarks, even
  // after the selected preview has its own receipt.
  final timestamp = !thread
      ? through
      : latest == null
      ? null
      : min(through, latest);
  for (final event in item.groupItems) {
    if (individual.containsKey(event.id) &&
        !isInboxEventRead(
          event,
          markerOf: (key) => key == frontier ? timestamp : null,
        )) {
      exceptions[event.id] = event.createdAt;
    }
  }
  return (timestamp: timestamp, exceptions: exceptions);
}

/// Only events normally covered by the row timestamp cost an extra
/// receipt when a hidden unread rules out that timestamp.
bool inboxTimestampCovers(
  FeedItem event, {
  required bool dm,
  required String? root,
}) =>
    dm ||
    (root == null
        ? !readsByOwnMark(event)
        : isThreadReply(event.tags) &&
              threadReferenceOf(event.tags).rootId == root);

/// Choose the same filtered read boundary before and after selection.
/// Only displayed events beyond the boundary need their own receipts.
({String frontier, int? watermark, Map<String, int> exceptions})
partialInboxReadPlan(
  InboxItem item,
  String channelId,
  Iterable<InboxItem> allItems, {
  required bool isDmRow,
  required int? Function(String) markerOf,
  required Map<String, int>? candidates,
  required Map<String, int> individual,
  required int? limit,
}) {
  final shown = {
    for (final e in [item.item, ...item.groupItems])
      if (candidates == null || candidates.containsKey(e.id)) e.id: e,
  };
  final rootId = isDmRow ? null : item.threadRootId;
  bool inContext(FeedItem e) =>
      e.channelId == channelId &&
      inboxTimestampCovers(e, dm: isDmRow, root: rootId);
  final events = {
    for (final e in [...allItems.expand((i) => i.groupItems), ...shown.values])
      if (inContext(e)) e.id: e,
  }.values.toList()..sort((a, b) => a.createdAt.compareTo(b.createdAt));
  int? cap;
  for (final e in events) {
    if (!shown.containsKey(e.id) && !isInboxEventRead(e, markerOf: markerOf)) {
      cap = e.createdAt - 1;
      break;
    }
    cap = e.createdAt;
  }
  // With no shown event in context, the row holds only replies read by
  // their own marks, and no watermark is due.
  if (limit != null && cap != null) cap = min(cap, limit);
  final watermark = shown.values.any(inContext) ? cap : null;
  final frontier = rootId == null ? channelId : threadContextKey(rootId);
  final exceptions = <String, int>{
    for (final e in item.groupItems)
      if (individual.containsKey(e.id) &&
          !isInboxEventRead(
            e,
            markerOf: (key) => key == frontier ? watermark : null,
          ))
        e.id: e.createdAt,
  };
  for (final e in shown.values) {
    if (inContext(e) && watermark != null && e.createdAt <= watermark) {
      continue;
    }
    exceptions[e.id] = e.createdAt;
  }
  return (frontier: frontier, watermark: watermark, exceptions: exceptions);
}
