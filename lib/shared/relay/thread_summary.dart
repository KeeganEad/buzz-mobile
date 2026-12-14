import 'package:flutter/foundation.dart';

import 'channel_window.dart';

@immutable
class ThreadSummary {
  final String threadHeadId;
  final int replyCount;

  /// Whether this count is a minimum pending a complete recount.
  final bool isLowerBound;

  /// The last known total is awaiting reconciliation and should not be displayed.
  final bool isCountPending;

  /// Up to 3 most recent unique participant pubkeys.
  final List<String> participantPubkeys;
  final int? lastReplyAt;

  const ThreadSummary({
    required this.threadHeadId,
    required this.replyCount,
    this.isLowerBound = false,
    this.isCountPending = false,
    required this.participantPubkeys,
    this.lastReplyAt,
  });
}

/// Summary from the relay's recount, or null when it reports no replies.
ThreadSummary? threadSummaryFromRelay(
  String messageId,
  ChannelWindowThreadSummary? relaySummary,
) {
  if (relaySummary == null) return null;
  // The relay counts direct children on every parent, but descendants only on
  // the outer root. Broadcast replies can therefore have valid 1/0 counters.
  final useDirectCount = relaySummary.replyCount > relaySummary.descendantCount;
  final count = useDirectCount
      ? relaySummary.replyCount
      : relaySummary.descendantCount;
  if (count <= 0) return null;
  return ThreadSummary(
    threadHeadId: messageId,
    replyCount: count,
    isLowerBound: relaySummary.isLowerBound || useDirectCount,
    isCountPending: relaySummary.isCountPending,
    participantPubkeys: relaySummary.participantPubkeys.take(3).toList(),
    lastReplyAt: relaySummary.lastReplyAt,
  );
}
