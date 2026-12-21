part of '../channel_messages_provider.dart';

/// System notices a window reads below its head. Past it, older pages
/// show without their notices.
const _maxNotices = 2000;

/// Pages one auxiliary step reads before it stops, as the relay's own
/// `include_aux` does.
const _maxAuxPages = 64;

const _deletionKinds = [EventKind.deletion, EventKind.nip29DeleteEvent];

/// Target ids one auxiliary filter names, which keeps each request well
/// under the relay's 1 MiB body limit.
const _auxTargetBatch = 500;

/// Where the read after the full page [events] starts: its oldest event in
/// relay order (by time, then the greatest id). Throws when the page did not
/// move below [cursor].
ChannelPageCursor _nextCursor(
  List<NostrEvent> events,
  ChannelPageCursor? cursor,
  String what,
) {
  final last = events.reduce(
    (a, b) =>
        a.createdAt < b.createdAt ||
            (a.createdAt == b.createdAt && a.id.compareTo(b.id) > 0)
        ? a
        : b,
  );
  if (cursor != null && !isOlderThanChannelCursor(last, cursor)) {
    throw Exception('$what did not advance.');
  }
  return ChannelPageCursor(createdAt: last.createdAt, eventId: last.id);
}

typedef _QueryEvents = Future<List<NostrEvent>> Function(List<NostrFilter>);

class _RetiredWindow implements Exception {}

extension ChannelNoticeVisibility on ChannelMessagesNotifier {
  /// An older drag can enter the page Search already fetched without
  /// reaching the threshold for another message page.
  void resumeSearchNotices({Iterable<TimelineMessage>? visible}) {
    if (_resumeAfterPage) return;
    final deferred = _searchFloor;
    if (visible != null) {
      if (deferred == null) return;
      final floor = _historyFloor;
      // Display order can interleave pages by millisecond. Only a message
      // inside the preloaded relay interval calls for the deferred read.
      if (floor == null ||
          !visible.any(
            (message) =>
                !message.isSystem &&
                message.createdAt == deferred.createdAt &&
                message.id.compareTo(deferred.eventId) > 0 &&
                (floor.createdAt < deferred.createdAt ||
                    message.id.compareTo(floor.eventId) <= 0),
          )) {
        return;
      }
    }
    // A clamped drag can join the first preload before it sets its floor.
    if (_olderInFlight != null) {
      _resumeAfterPage = true;
      return;
    }
    if (deferred == null) return;
    _searchFloor = null;
    if (_usingChannelWindow &&
        _noticeFillVersion == null &&
        _noticeCursor?.eventId == deferred.eventId) {
      unawaited(_fillNotices());
    }
  }

  /// A thread can watch this channel while covering its timeline.
  VoidCallback registerVisibleTimeline({bool Function()? isCurrent}) {
    bool visible() => isCurrent?.call() ?? true;
    _visibleTimelines.add(visible);
    _wakeNoticeReader();
    return () => _visibleTimelines.remove(visible);
  }
}

extension _ChannelNotices on ChannelMessagesNotifier {
  List<NostrEvent> _windowEvents() => flattenChannelWindowEvents(
    _windowStore,
    notices: _notices.values,
    noticeAux: _noticeAux.values,
  );

  // The live overlay discards rows below the message floor. The notice
  // query may already have taken its snapshot of this entire second.
  void _retainFloorNotice(NostrEvent event) {
    if (event.channelId != channelId ||
        _notices.containsKey(event.id) ||
        _notices.length + _reservedNotices >= _maxNotices) {
      return;
    }
    final floor = channelWindowFloor(_windowStore);
    if (floor != null &&
        event.createdAt == floor.createdAt &&
        isOlderThanChannelCursor(event, floor)) {
      _notices[event.id] = event;
      _liveFloorIds.add(event.id);
    }
  }

  void _wakeNoticeReader() {
    _noticeWait?.complete();
    _noticeWait = null;
  }

  /// Reads the window's system notices newest first, down to its oldest
  /// loaded row. Pages leave notices out (see
  /// [EventKind.channelWindowPageKinds]), so the messages show first and the
  /// notices between them follow. Each page read calls this again to continue
  /// the descent, and a call during a read runs it once more after; a failed
  /// read leaves notices out until then.
  Future<void> _fillNotices() async {
    final initVersion = _initVersion;
    if (!_usingChannelWindow) return;
    if (_noticeFillVersion == initVersion) {
      _noticeFillAgain = true;
      return;
    }
    _noticeFillVersion = initVersion;
    _noticeFillAgain = false;
    var expanding = false;
    // Pause at each request boundary, including between auxiliary pages.
    // A warm return continues the same read. Detach and disposal retire it.
    Future<List<NostrEvent>> query(List<NostrFilter> filters) async {
      bool visible() => _visibleTimelines.any((current) => current());
      while (_isCurrentInit(initVersion) &&
          (!_hasListeners || (expanding && !visible()))) {
        final wait = _noticeWait ??= Completer<void>();
        // A dialog can open and close between builds, leaving the same
        // timeline registered. Recheck once after the routes settle.
        if (_hasListeners && _visibleTimelines.isNotEmpty) {
          SchedulerBinding.instance.addPostFrameCallback((_) {
            if (_noticeWait == wait && visible()) _wakeNoticeReader();
          });
        }
        await wait.future;
      }
      if (!_isCurrentInit(initVersion)) throw _RetiredWindow();
      return _summarySession.queryRelay(filters);
    }

    try {
      while (_isCurrentInit(initVersion) &&
          !_noticesReachedStart &&
          _notices.length < _maxNotices) {
        final cursor = _noticeCursor;
        final floor = channelWindowFloor(_windowStore);
        if (floor != null && cursor != null) {
          if (!isChannelCursorOlder(floor, cursor)) break;
          // Only the extra Search page may defer a short read's overlap.
          // A full response ends at a notice ID, never this message ID.
          if (cursor.eventId == _searchFloor?.eventId &&
              floor.createdAt == cursor.createdAt) {
            break;
          }
        }
        // Keep an initial read and its auxiliary requests independent of
        // timeline visibility, even if an older page lands mid-request.
        expanding = _windowStore.pages.length > 1;
        final page = await query([
          NostrFilters.channelNotices(
            channelId,
            since: floor?.createdAt,
            until: cursor?.createdAt,
            beforeId: cursor?.eventId,
          ),
        ]);
        if (!_isCurrentInit(initVersion)) return;
        if (page.any(
          (event) =>
              event.kind != EventKind.systemMessage ||
              event.channelId != channelId,
        )) {
          throw Exception('System notices are outside their channel.');
        }
        // Short bounded ranges can leave a partial page's worth of room.
        // Count unique additions, keep the newest, and exclude overflow
        // before fetching auxiliary events. Cached notices and their aux
        // already come from _windowEvents when an older page reveals them.
        final fresh =
            {
              for (final event in page)
                if (!_notices.containsKey(event.id)) event.id: event,
            }.values.toList()..sort(
              (a, b) => compareChannelTimelineEventsChronologically(b, a),
            );
        final events = fresh.take(_maxNotices - _notices.length).toList();
        // Pages carry their rows' reactions; notices read apart need their
        // own. Read them before the notices count as read, so a failure
        // reads the whole page again.
        // Live notices can take free slots during these awaits.
        _reservedNotices = events.length;
        // A notice can arrive live and in the same response. Its slot
        // is counted already, but it still needs its first auxiliary read.
        events.addAll(page.where((event) => _liveFloorIds.contains(event.id)));
        final aux = await _readMessageAux(query, channelId, [
          for (final event in events) event.id,
        ]);
        if (!_isCurrentInit(initVersion)) return;
        _reservedNotices = 0;
        if (page.length < NostrFilters.channelNoticePageSize) {
          // Keep the captured message cursor. A notice can be stored
          // below it after this response without reaching us live.
          _noticeCursor = floor;
          _noticesReachedStart = floor == null;
        } else {
          _noticeCursor = _nextCursor(page, cursor, 'System notices');
        }
        for (final event in events) {
          _notices[event.id] = event;
          _liveFloorIds.remove(event.id);
        }
        for (final event in aux) {
          _noticeAux[event.id] = event;
        }
        // Add to what shows rather than replace it: the timeline can hold
        // rows the window store does not, such as live rows from before the
        // first page.
        final current =
            _historyState.value ?? _lastKnownMessages ?? const <NostrEvent>[];
        final ids = current.map((event) => event.id).toSet();
        final added = [
          ...channelWindowVisibleNotices(_windowStore, events),
          ...aux,
        ].where((event) => ids.add(event.id)).toList();
        if (added.isEmpty) continue;
        final merged = [...current, ...added]
          ..sort(compareChannelTimelineEventsChronologically);
        _lastKnownMessages = merged;
        _historyState = AsyncData(merged);
      }
    } on _RetiredWindow {
      return;
    } catch (error) {
      debugPrint(
        '[ChannelMessagesNotifier] system notices failed for $channelId: $error',
      );
    } finally {
      if (_noticeFillVersion == initVersion) {
        _reservedNotices = 0;
        _noticeFillVersion = null;
        // A page that loaded during a failed read still needs its notices.
        if (_noticeFillAgain && _isCurrentInit(initVersion)) {
          unawaited(_fillNotices());
        }
      }
    }
  }
}

/// The reactions to [messageIds] and the deletions of those reactions, in the
/// two steps a page's `include_aux` takes.
Future<List<NostrEvent>> readChannelMessageAux(
  RelaySessionNotifier session,
  String channelId,
  List<String> messageIds, {
  bool includeEdits = false,
}) => _readMessageAux(
  session.queryRelay,
  channelId,
  messageIds,
  includeEdits: includeEdits,
);

Future<List<NostrEvent>> _readMessageAux(
  _QueryEvents query,
  String channelId,
  List<String> messageIds, {
  bool includeEdits = false,
}) async {
  if (messageIds.isEmpty) return const [];
  final aux = await _readTargeting(query, channelId, messageIds, [
    ...NostrFilters.channelAuxKinds,
    if (includeEdits) EventKind.streamMessageEdit,
  ]);
  final deletableIds = [
    for (final event in aux)
      if (event.kind == EventKind.reaction ||
          event.kind == EventKind.streamMessageEdit)
        event.id,
  ];
  if (deletableIds.isEmpty) return aux;
  final removed = await _readTargeting(
    query,
    channelId,
    deletableIds,
    _deletionKinds,
  );
  return [...aux, ...removed];
}

/// The events of [kinds] in this channel that target [eventIds], and the
/// deletions that target them with no channel, [_auxTargetBatch] targets
/// per read. See [NostrFilters.channelAux].
Future<List<NostrEvent>> _readTargeting(
  _QueryEvents query,
  String channelId,
  List<String> eventIds,
  List<int> kinds,
) async {
  final byId = <String, NostrEvent>{};
  for (var start = 0; start < eventIds.length; start += _auxTargetBatch) {
    final batch = eventIds.skip(start).take(_auxTargetBatch).toList();
    final inChannel = await _readAllAux(
      query,
      batch,
      kinds,
      channelId: channelId,
    );
    final deletions = await _readAllAux(query, batch, _deletionKinds);
    for (final event in [...inChannel, ...deletions]) {
      byId[event.id] = event;
    }
  }
  return byId.values.toList();
}

/// Every [NostrFilters.channelAux] event of [kinds] for [eventIds], page
/// by page.
Future<List<NostrEvent>> _readAllAux(
  _QueryEvents query,
  List<String> eventIds,
  List<int> kinds, {
  String? channelId,
}) async {
  final events = <NostrEvent>[];
  ChannelPageCursor? cursor;
  for (var page = 0; page < _maxAuxPages; page++) {
    final read = await query([
      NostrFilters.channelAux(
        eventIds,
        channelId: channelId,
        kinds: kinds,
        until: cursor?.createdAt,
        beforeId: cursor?.eventId,
      ),
    ]);
    events.addAll(read);
    if (read.length < NostrFilters.channelAuxLimit) break;
    cursor = _nextCursor(read, cursor, 'Reactions');
  }
  return events;
}
