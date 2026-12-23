part of '../activity_provider.dart';

/// A relay history cursor: a page ends at this event (`until`, `before_id`).
typedef _Cursor = ({int createdAt, String id});

/// How a feed's sources read, by filter index: those that failed, from the
/// cursor of the failed page (null for a first); how far each surely read,
/// to its oldest sure row; how far each could have read, to the last row of
/// a full sure page (null for its end); rows past its limit; the filters.
typedef _Reads = ({
  Map<int, _Cursor?> failed,
  Map<int, _Cursor> sure,
  Map<int, _Cursor?> far,
  Map<int, Set<String>> pastLimit,
  List<NostrFilter> filters,
});

extension on _Cursor {
  /// Whether this cursor comes before the event created [at] with [eventId]
  /// in relay order (newest first, ties by ascending id), so that event lies
  /// past what a page ending here read.
  bool precedes(int at, String eventId) =>
      at < createdAt || (at == createdAt && eventId.compareTo(id) > 0);
}

/// Stable identity for the joined DM channel set: null while channels are
/// loading, otherwise the sorted member-DM ids. Keeps unrelated channel
/// updates from refetching the feed.
String? _dmChannelKey(AsyncValue<List<Channel>> channels) {
  final value = channels.asData?.value;
  if (value == null) return null;
  final ids = [
    for (final channel in value)
      if (channel.isDm && channel.isMember) channel.id,
  ]..sort();
  return ids.join(',');
}

extension ActivityCarryScope on ActivityNotifier {
  String? get carryScope => _dmResurfaceScope;
}

/// A history read's events, the filters it failed for, and each filter's own
/// events over the websocket fallback (null over HTTP's one batch).
typedef _Fetched = ({
  List<NostrEvent> events,
  Set<int> failed,
  List<List<NostrEvent>>? reads,
});
