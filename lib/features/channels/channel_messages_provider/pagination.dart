part of '../channel_messages_provider.dart';

// Channel history keeps partial reply evidence; full threads stay route-scoped.
const _maxCachedRepliesPerRoot = 256;
const _maxCachedReplies = 2048;

extension ChannelHistoryFloor on ChannelMessagesNotifier {
  /// Whether the oldest loaded page may have cut [createdAt]'s second short.
  bool splitsSecond(int createdAt) => _historyFloor?.createdAt == createdAt;
}

extension _ChannelHistoryPagination on ChannelMessagesNotifier {
  Future<(List<NostrEvent>, List<NostrEvent>)> _fetchNewestHistory(
    RelaySessionNotifier session,
    int initVersion,
  ) async {
    if (flatTimeline) {
      _usingChannelWindow = false;
      final history = await session.fetchHistory(
        NostrFilters.messages(channelId),
      );
      history.sort(compareChannelTimelineEventsChronologically);
      return (history, history.reversed.toList());
    }
    try {
      _initialWindowQueryInFlight = true;
      final pageVersion = ++_threadQuerySerial;
      final wireEvents = await session.queryRelay([_channelWindowFilter(null)]);
      if (!_isCurrentInit(initVersion)) {
        return const (<NostrEvent>[], <NostrEvent>[]);
      }
      final page = parseChannelWindowResponse(wireEvents, channelId, null);
      _initialWindowQueryInFlight = false;
      _updateWindowStore(
        (store) => replaceNewestChannelWindow(
          store,
          page,
          retainLiveSummaryRootIds: _liveSummaryRootsDuringInitialWindowQuery,
        ),
      );
      _reconnectSummaries = const {};
      _liveSummaryRootsDuringInitialWindowQuery.clear();
      bool isTimelineRow(NostrEvent event) =>
          EventKind.channelTimelineContentKinds.contains(event.kind);
      final buffered = [
        for (final event in _liveEventsDuringInitialWindowQuery)
          if (isTimelineRow(event) ||
              EventKind.channelAuxEventKinds.contains(event.kind))
            event,
      ];
      _liveEventsDuringInitialWindowQuery.clear();
      final knownIds = {for (final event in _windowStore.liveOverlay) event.id};
      // The page's snapshot predates these replies, so they are no evidence
      // against its counts. Their live summaries reconcile them instead.
      final liveReplyIds = {
        for (final event in buffered)
          if (!knownIds.contains(event.id)) event.id,
      };
      // One merge: a burst during a slow query must not sort once per event.
      _updateWindowStore(
        (store) => mergeLiveChannelWindowEvents(
          store,
          buffered,
          isTimelineRow: isTimelineRow,
          retainOutsideWindow: (event) =>
              event.threadReference.parentId != null &&
              _retainedDeepLinkEventIds.contains(event.threadReference.rootId),
        ),
      );
      _pruneOffWindowReplies();
      _usingChannelWindow = true;
      _reconcilePageSummaries(page, pageVersion, liveReplyIds: liveReplyIds);
      // After the page's counts, so the floors of evicted threads survive.
      _trimReplyOverlay();
      _reachedOldest = !channelWindowHasMore(_windowStore);
      return (_windowEvents(), wireEvents);
    } catch (error) {
      if (!_isCurrentInit(initVersion)) rethrow;
      _initialWindowQueryInFlight = false;
      _liveSummaryRootsDuringInitialWindowQuery.clear();
      _liveEventsDuringInitialWindowQuery.clear();
      // Legacy history would re-run the timed-out work another way.
      // An access refusal must reach the outer cache-clearing handler. A
      // second transport cannot turn that refusal into a transient failure.
      if (isRelayDeadlineError(error) || isRelayChannelAccessDenied(error)) {
        rethrow;
      }
      debugPrint(
        '[ChannelMessagesNotifier] channel window unavailable for $channelId, falling back to WS history: $error',
      );
      _usingChannelWindow = false;
      final history = await session.fetchHistory(
        NostrFilters.messages(channelId),
      );
      history.sort(compareChannelTimelineEventsChronologically);
      return (history, history.reversed.toList());
    }
  }

  Future<ChannelWindowPage> _fetchWindowPage(
    RelaySessionNotifier session,
    ChannelPageCursor? cursor,
  ) async {
    final events = await session.queryRelay([_channelWindowFilter(cursor)]);
    return parseChannelWindowResponse(events, channelId, cursor);
  }

  NostrFilter _channelWindowFilter(ChannelPageCursor? cursor) => NostrFilter(
    kinds: EventKind.channelWindowPageKinds,
    tags: {
      '#h': [channelId],
    },
    limit: 50,
    until: cursor?.createdAt,
    extensions: {
      'top_level': true,
      'include_summaries': true,
      'include_aux': true,
      if (cursor != null) 'before_id': cursor.eventId,
    },
  );

  void _releaseDeepLinkHolds(Iterable<String> eventIds) {
    for (final id in eventIds.toSet()) {
      final holds = (_deepLinkHolds[id] ?? 0) - 1;
      if (holds > 0) {
        _deepLinkHolds[id] = holds;
      } else if (_deepLinkHolds.remove(id) != null) {
        _deepLinkEvents.remove(id);
      }
    }
  }

  /// Reads targets [ids], joining a read already in flight for any of them.
  Future<void> _readDeepLinkEvents(Set<String> ids) async {
    final joined = ids.where(_deepLinkReads.containsKey).toSet();
    final shared = {for (final id in joined) _deepLinkReads[id]!};
    final own = ids.difference(joined);
    var sharedFailed = false;
    await Future.wait([
      if (own.isNotEmpty) _startDeepLinkRead(own),
      for (final read in shared)
        read.catchError((Object _) {
          sharedFailed = true;
        }),
    ]);
    if (!sharedFailed || !_summaryMounted || _accessDenial != null) return;
    // A joined read's deadline may have started before this call joined, so
    // read the targets still held and missing once more. Another joiner's
    // retry, or any read started since, began after the failure: share it.
    final missing = {
      for (final id in joined)
        if (_deepLinkHolds.containsKey(id) && !_deepLinkEvents.containsKey(id))
          id,
    };
    final retry = missing.where((id) => !_deepLinkReads.containsKey(id));
    await Future.wait([
      if (retry.isNotEmpty) _startDeepLinkRead(retry.toSet()),
      for (final read in {for (final id in missing) ?_deepLinkReads[id]})
        read.catchError((Object _) {}),
    ]);
  }

  /// Starts one read of [ids] that later callers can join until it ends.
  Future<void> _startDeepLinkRead(Set<String> ids) {
    late final Future<void> read;
    read = _pinDeepLinkEvents(ids).whenComplete(
      () => _deepLinkReads.removeWhere((_, value) => identical(value, read)),
    );
    _deepLinkReads.addAll({for (final id in ids) id: read});
    return read;
  }

  /// Reads targets [ids] by ID and pins those still held, publishing once.
  Future<void> _pinDeepLinkEvents(Set<String> ids) async {
    final events = await _summarySession.fetchHistory(
      NostrFilter(
        kinds: EventKind.channelTimelineContentKinds,
        ids: ids.toList(),
        limit: ids.length,
      ),
    );
    // The session holds a read sent while disconnected and answers it after
    // authentication, past the connect's re-init. Only a denial retires it.
    if (!_summaryMounted || _accessDenial != null) return;
    final pinned = [
      for (final event in events)
        if (event.channelId == channelId &&
            _deepLinkHolds.containsKey(event.id))
          _deepLinkEvents[event.id] = event,
    ];
    // Let the initial history load publish the complete timeline once it
    // finishes, and keep a failed load's Retry: a target-only list would
    // spend the one-shot jump against a provisional ordering.
    if (pinned.isEmpty || _initInFlight || _historyState.hasError) return;
    final merged = _withDeepLinkEvents(
      _historyState.value ?? _lastKnownMessages ?? const [],
    );
    _lastKnownMessages = merged;
    _reconcileRetainedSummaryPayloads(pinned);
    _historyState = AsyncData(merged);
    _notifySummaryListeners();
  }

  ChannelPageCursor? get _historyFloor => _usingChannelWindow
      ? channelWindowFloor(_windowStore)
      : _legacyHistoryCursor;

  bool _isDetachedTarget(String eventId) {
    final event = _deepLinkEvents[eventId];
    final floor = _historyFloor;
    return event != null &&
        floor != null &&
        !_reachedOldest &&
        isOlderThanChannelCursor(event, floor);
  }

  List<NostrEvent> _withDeepLinkEvents(List<NostrEvent> events) {
    final ids = events.map((event) => event.id).toSet();
    return [
      ...events,
      ..._deepLinkEvents.values.where((event) => ids.add(event.id)),
    ]..sort(compareChannelTimelineEventsChronologically);
  }

  // Null means no progress. Even a page with no new rows can advance the
  // cursor. Search checks which returned IDs actually appeared in the list.
  Future<Iterable<String>?> _requestOlder(bool searchContext) {
    // Ordinary paging can join a Search preload. Release the deferred
    // notices once, at the new floor or the retained one on failure.
    if (!searchContext) _resumeAfterPage = true;
    return _olderInFlight ??= _fetchOlder(searchContext).whenComplete(() {
      _olderInFlight = null;
      if (_resumeAfterPage) {
        _resumeAfterPage = false;
        resumeSearchNotices();
      }
    });
  }

  Future<Iterable<String>?> _fetchOlder(bool searchContext) async {
    if (_reachedOldest || _initInFlight || _accessDenial != null) return null;
    if (searchContext && _searchFloor != null) return null;
    final initVersion = _initVersion;

    final session = _summarySession;
    if (_usingChannelWindow) {
      final cursor = channelWindowNextCursor(_windowStore);
      if (cursor == null) {
        _reachedOldest = true;
        return null;
      }
      try {
        final pageVersion = ++_threadQuerySerial;
        final before = searchContext ? channelWindowFloor(_windowStore) : null;
        final page = await _fetchWindowPage(session, cursor);
        if (!_isCurrentInit(initVersion)) return null;
        _updateWindowStore((store) => appendOlderChannelWindow(store, page));
        if (before != null &&
            channelWindowFloor(_windowStore)?.createdAt == before.createdAt) {
          _searchFloor = before;
        }
        _reconcilePageSummaries(page, pageVersion);
        _reachedOldest = !channelWindowHasMore(_windowStore);
        final flattened = _withDeepLinkEvents(_windowEvents());
        _lastKnownMessages = flattened;
        _reconcileRetainedSummaryPayloads(page.rows.map((row) => row.event));
        _historyState = AsyncData(flattened);
        _notifySummaryListeners();
        unawaited(_fillNotices());
        if (page.rows.isEmpty && page.aux.isEmpty) return null;
        return page.rows.map((row) => row.event.id);
      } catch (error) {
        debugPrint(
          '[ChannelMessagesNotifier] failed to fetch older channel window page for $channelId: $error',
        );
        return null;
      }
    }

    // Retained notification targets are isolated rows, not a history page.
    final oldest = _legacyHistoryCursor;
    if (oldest == null) return null;
    final older = await session.fetchHistory(
      NostrFilters.messages(
        channelId,
        limit: 100,
        until: oldest.createdAt,
        beforeId: oldest.eventId,
      ),
    );
    if (!_isCurrentInit(initVersion)) return null;
    if (older.isEmpty) {
      _reachedOldest = true;
      return null;
    }
    final preceding =
        older.where((event) => isOlderThanChannelCursor(event, oldest)).toList()
          ..sort(compareChannelTimelineEventsChronologically);
    if (preceding.isEmpty) return null;
    _legacyHistoryCursor = _nextCursor(preceding, oldest, 'Channel history');
    if (searchContext && _legacyHistoryCursor?.createdAt == oldest.createdAt) {
      _searchFloor = oldest;
    }
    final seenIds = _historyState.value?.map((e) => e.id).toSet() ?? {};
    // A relay can repeat an event within one page, not just across pages.
    final deduped = preceding.where((e) => seenIds.add(e.id)).toList();
    // Advance even when a page consists entirely of previously retained rows.
    _historyState = _historyState.whenData((events) {
      final merged = [...deduped, ...events];
      merged.sort(compareChannelTimelineEventsChronologically);
      _lastKnownMessages = merged;
      return merged;
    });
    return deduped.map((event) => event.id);
  }
}
