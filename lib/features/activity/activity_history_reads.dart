// The notifier's own ref, used from its library-private extension.
// ignore_for_file: invalid_use_of_protected_member
part of 'activity_provider.dart';

/// A group mention from before the viewer joined the group: it names a
/// group of the viewer's and does not address it (see [tagsAddress]).
bool _beforeJoin(NostrEvent event, String myPk, GroupMentionScope groups) =>
    readGroupMentionTags(event.tags).any(groups.containsKey) &&
    !tagsAddress(event.tags, myPk, groups: groups, createdAt: event.createdAt);

/// Newest first, ties by ascending id: the relay's history order.
List<NostrEvent> _relayOrder(List<NostrEvent> events) => events
  ..sort((a, b) {
    final time = b.createdAt.compareTo(a.createdAt);
    return time != 0 ? time : a.id.compareTo(b.id);
  });

bool _matchesFilter(NostrFilter filter, NostrEvent event) {
  if (!filter.kinds.contains(event.kind)) return false;
  for (final MapEntry(:key, :value) in filter.tags.entries) {
    final name = key.startsWith('#') ? key.substring(1) : key;
    if (!event.tags.any(
      (tag) => tag.length > 1 && tag[0] == name && value.contains(tag[1]),
    )) {
      return false;
    }
  }
  return true;
}

/// The feed's history reads, in the notifier's own generation.
extension _ActivityHistoryReads on ActivityNotifier {
  /// Quiet agent messages still count against each filter's relay limit, so a
  /// window full of them can hide older items. For each filter, rebuilds its
  /// own window from the batched result (the bridge concatenates every
  /// filter's newest `limit` matches), then pages past a window that lost
  /// items to the quiet filter, a few pages at most, refilling only up to the
  /// original limit. A filter whose first read failed isn't paged. Returns
  /// the non-quiet events found on those pages, and the sources (by index) a
  /// page read failed for, each with the cursor that page started from. Only
  /// an event that [counts] for the filter (by default, one that isn't quiet)
  /// fills its window and is returned.
  Future<({List<NostrEvent> events, Map<int, _Cursor> failed})>
  _refillPastQuiet(
    RelaySessionNotifier session,
    List<NostrFilter> filters,
    ({List<NostrEvent> events, Set<int> failed}) fetched,
    int generation, {
    bool Function(NostrFilter filter, NostrEvent event)? counts,
  }) async {
    bool counted(NostrFilter filter, NostrEvent event) =>
        counts?.call(filter, event) ?? !isQuietAgentMessage(event.tags);
    const maxPages = 3;
    final found = <NostrEvent>[];
    final failed = <int, _Cursor>{};
    for (final (index, filter) in filters.indexed) {
      if (fetched.failed.contains(index)) continue;
      final seen = <String>{};
      // Only the retained window is marked seen: matches past the cap came
      // from overlapping sources and may still belong on a later page.
      List<NostrEvent> window(Iterable<NostrEvent> events) {
        final ids = <String>{};
        final kept = _relayOrder([
          for (final event in events)
            if (_matchesFilter(filter, event) &&
                !seen.contains(event.id) &&
                ids.add(event.id))
              event,
        ]).take(filter.limit).toList();
        seen.addAll(kept.map((event) => event.id));
        return kept;
      }

      var page = window(fetched.events);
      var visible = page.where((event) => counted(filter, event)).length;
      for (var i = 0; i < maxPages; i++) {
        if (page.length < filter.limit || visible >= filter.limit) break;
        // The relay's composite cursor, so events sharing the boundary
        // second are not skipped.
        final last = page.last;
        final next = await _queryWithWebSocketFallback(session, [
          NostrFilter(
            kinds: filter.kinds,
            tags: filter.tags,
            limit: filter.limit,
            since: filter.since,
            until: last.createdAt,
            extensions: {'before_id': last.id},
          ),
        ], generation);
        if (next.failed.isNotEmpty) {
          failed[index] = (createdAt: last.createdAt, id: last.id);
          break;
        }
        page = window(next.events);
        final kept = page
            .where((event) => counted(filter, event))
            .take(filter.limit - visible)
            .toList();
        found.addAll(kept);
        visible += kept.length;
      }
    }
    return (events: found, failed: failed);
  }

  /// The events for [filters], and the indexes of those that weren't read.
  /// A filter whose HTTP and websocket reads both fail contributes no events.
  Future<({List<NostrEvent> events, Set<int> failed})>
  _queryWithWebSocketFallback(
    RelaySessionNotifier session,
    List<NostrFilter> filters,
    int generation,
  ) async {
    // The session notifier survives community changes. A refill or fallback
    // must never submit the old member and DM filters to its new relay.
    final retired = (
      events: <NostrEvent>[],
      failed: {for (var i = 0; i < filters.length; i++) i},
    );
    if (generation != _subscriptionGeneration) return retired;
    try {
      return (events: await session.queryRelay(filters), failed: <int>{});
    } catch (error) {
      if (generation != _subscriptionGeneration) return retired;
      debugPrint(
        '[ActivityNotifier] batched history query failed; '
        'using bounded websocket fallback: $error',
      );
    }

    const fallbackConcurrency = 4;
    final events = <NostrEvent>[];
    final failed = <int>{};
    for (var start = 0; start < filters.length; start += fallbackConcurrency) {
      if (generation != _subscriptionGeneration) return retired;
      final end = start + fallbackConcurrency < filters.length
          ? start + fallbackConcurrency
          : filters.length;
      final results = await Future.wait([
        for (var index = start; index < end; index++)
          () async {
            try {
              return await session.fetchHistory(filters[index]);
            } catch (_) {
              failed.add(index);
              return const <NostrEvent>[];
            }
          }(),
      ]);
      for (final result in results) {
        events.addAll(result);
      }
    }
    return (events: events, failed: failed);
  }

  /// [next], with [shown]'s rows for each source that failed to load in
  /// [next]: one that loaded is replaced, even when it is empty now. A failed
  /// source keeps every row [next] loaded for it first, then [shown]'s rows
  /// past what its own query read: older than its last page that loaded, so a
  /// row gone from that part isn't brought back, or any row when even its
  /// first page failed. Rows other queries loaded into the same category
  /// (a DM that mentions the reader) say nothing about where that query
  /// stopped. It keeps no more rows than the larger of its two reads showed,
  /// so failing again and again never grows it. The result reports the read
  /// incomplete.
  HomeFeedResponse _keepFailed(HomeFeedResponse shown, HomeFeedResponse next) {
    final failed = _failedCategories[next];
    if (next.complete || failed == null) return next;
    final loadedIds = {for (final item in next.all) item.id};
    // A kept row is judged as a fresh read would judge it now: a group
    // mention from before the viewer joined that group is not kept.
    final myPk = ref.read(myPubkeyProvider);
    final groups = ref.read(myMentionableGroupsProvider);
    bool stillShown(FeedItem item) =>
        item.category == 'activity' ||
        (myPk != null &&
            tagsAddress(
              item.tags,
              myPk,
              groups: groups,
              createdAt: item.createdAt,
            ));
    List<FeedItem> rows(HomeFeedResponse feed, String category) => [
      for (final item in feed.all)
        if (item.category == category) item,
    ]..sort(_feedOrder);
    List<FeedItem> of(String category) {
      final loaded = rows(next, category);
      if (!failed.containsKey(category)) return loaded;
      final read = failed[category];
      final before = rows(shown, category);
      return [
        ...loaded,
        for (final item in before)
          if (!loadedIds.contains(item.id) &&
              (read == null || read.precedes(item)) &&
              stillShown(item))
            item,
      ].take(max(before.length, loaded.length)).toList()..sort(_feedOrder);
    }

    final kept = HomeFeedResponse(
      mentions: of('mention'),
      needsAction: of('needs_action'),
      activity: of('activity'),
      agentActivity: of('agent_activity'),
      complete: false,
    );
    _failedCategories[kept] = failed;
    return kept;
  }

  /// Newest first, ties by ascending id, as the relay pages.
  int _feedOrder(FeedItem a, FeedItem b) {
    final time = b.createdAt.compareTo(a.createdAt);
    return time != 0 ? time : a.id.compareTo(b.id);
  }
}

/// A relay history cursor: a page ends at this event, and the next one starts
/// after it, as `until` with `before_id` does.
typedef _Cursor = ({int createdAt, String id});

extension on _Cursor {
  /// Whether this cursor comes before [item] in relay order (newest first,
  /// ties by ascending id), so [item] lies past what a page ending here read.
  bool precedes(FeedItem item) =>
      item.createdAt < createdAt ||
      (item.createdAt == createdAt && item.id.compareTo(id) > 0);

  /// Whether a page ending here stopped before one ending at [other], in
  /// relay order: it read less.
  bool readsLessThan(_Cursor other) =>
      createdAt > other.createdAt ||
      (createdAt == other.createdAt && id.compareTo(other.id) < 0);
}
