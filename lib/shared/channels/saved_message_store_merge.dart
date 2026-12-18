part of 'saved_message_store.dart';

/// What a reconnect catch-up read for one channel.
///
/// [events] are the channel messages the relay stores with a `created_at` of
/// [coveredFrom] or later, all of them: the caller omits a channel whose read
/// was cut off by its limit, failed, or does not follow an earlier read. The
/// caller has also left out messages that deletions removed.
typedef SavedCatchUpWindow = ({int coveredFrom, List<NostrEvent> events});

typedef _PageAdditions = ({List<NostrEvent> rows, List<NostrEvent> skipped});

enum PageMerge { saved, ineligible, retry }

/// Extends saved channel pages from what a reconnect catch-up already read.
extension SavedMessageCatchUp on SavedMessageStore {
  /// Merges each channel's [windows] entry into its saved page, and returns
  /// the channels whose page now holds its window.
  ///
  /// Only a page that already exists is written, only one saved from
  /// history since removals from it are recorded, and only when the window
  /// connects to it: the window starts no later than the second after the
  /// page's newest message. A merge adds the window's top-level messages
  /// from the page's oldest message on that the page lacks, except the
  /// messages edits and deletions removed from it, and keeps the newest rows:
  /// as many as the page held, and at least
  /// [SavedMessageStore.mergedPageRows]. A page keeps its recency,
  /// so a merge that would evict a page opened since is skipped. Each page is
  /// written by its own operation, so a read queued meanwhile waits for one
  /// page at most. Nothing is written while a purge is pending, and a channel
  /// or identity retired after this call is left alone, as in [save].
  Future<Set<String>> mergeCatchUp(
    SavedMessageScope scope,
    Map<String, SavedCatchUpWindow> windows, {
    bool Function()? active,
    // Report each result before starting the next queued write.
    // The last argument bounds the confirmed prefix when no write recorded a gap.
    void Function(String, PageMerge, int? firstSkipped)? onPage,
  }) async {
    if (windows.isEmpty || active?.call() == false) return const {};
    final key = _scopeKey(scope);
    // Taken before any await, so a removal queued from now on retires them.
    final tickets = {
      for (final channelId in windows.keys)
        channelId: capture(scope, (channelId: channelId, rootId: '')),
    };
    final newest = await _enqueueWithoutPurge(<String, _PageSpan>{}, (
      directory,
    ) async {
      if (active?.call() == false) return null;
      final channelIds = [
        for (final channelId in windows.keys)
          if (isCurrent(tickets[channelId]!)) channelId,
      ];
      if (channelIds.isEmpty) return null;
      final result = await _runCatchUpOnWorker(
        _CatchUpRequest(path: _path(directory, key), channelIds: channelIds),
      );
      if (result.reset) _reportReset();
      return result.newest;
    });
    if (active?.call() == false) return const {};
    final incorporated = <String>{};
    void finish(String id, PageMerge result, [int? firstSkipped]) {
      // A live edit can retire the ticket at any point, even during a
      // reply-only check. Retry that interval with the last confirmed page
      // coverage intact. Ordinary reads already advanced their cursor.
      if (active != null && !isCurrent(tickets[id]!)) {
        onPage?.call(id, PageMerge.retry, null);
        return;
      }
      if (result == PageMerge.saved) incorporated.add(id);
      onPage?.call(id, result, firstSkipped);
    }

    Future<void> write(String channelId, _PageAdditions additions) async {
      final ticket = tickets[channelId]!;
      // Edits and deletions retire the channel ticket synchronously. Check
      // again on the queue before using rows classified before another write.
      if (!isCurrent(ticket)) {
        finish(channelId, PageMerge.ineligible);
        return;
      }
      final window = windows[channelId]!;
      final written = await _enqueueWithoutPurge(false, (directory) async {
        if (active?.call() == false || !isCurrent(ticket)) return null;
        final result = await _runCatchUpOnWorker(
          _CatchUpRequest(
            path: _path(directory, key),
            channelIds: [channelId],
            coveredFrom: window.coveredFrom,
            rows: additions.rows,
            skipped: [for (final event in additions.skipped) event.id],
            payloadBudget: payloadBudget,
            databasePageLimit: databasePageLimit,
          ),
        );
        if (result.reset) _reportReset();
        return result.retryable ? null : result.written;
      });
      finish(channelId, switch (written) {
        // Ordinary catch-up keeps credit for a completed write. A deletion
        // queued during the write applies afterwards, even for unrelated IDs.
        true => PageMerge.saved,
        null when isCurrent(ticket) => PageMerge.retry,
        _ => PageMerge.ineligible,
      });
    }

    // Only a background grant needs all no-write results before a slow save.
    // In the foreground, yield at each write before scanning the next page.
    final eligible = <String, _PageAdditions>{};
    for (final MapEntry(key: channelId, value: window) in windows.entries) {
      final ticket = tickets[channelId]!;
      final span = newest?[channelId];
      if (span == null || window.coveredFrom > span.newest + 1) {
        finish(
          channelId,
          newest == null && isCurrent(ticket)
              ? PageMerge.retry
              : PageMerge.ineligible,
        );
        continue;
      }
      final (:rows, :skipped) = _rowsToAdd(ticket, window.events, span);
      // A skipped message is not on the page, so the window is not either.
      if (rows.isEmpty) {
        final current = isCurrent(ticket);
        finish(
          channelId,
          skipped.isEmpty && current ? PageMerge.saved : PageMerge.ineligible,
          skipped.isNotEmpty && current
              ? skipped.map((event) => event.createdAt).reduce(min)
              : null,
        );
        continue;
      }
      final additions = (rows: rows, skipped: skipped);
      if (active == null) {
        await write(channelId, additions);
      } else {
        eligible[channelId] = additions;
      }
    }
    for (final MapEntry(key: channelId, value: additions) in eligible.entries) {
      if (active?.call() == false) break;
      await write(channelId, additions);
    }
    return incorporated;
  }

  /// The messages of [events] that a page spanning [span] lacks and would
  /// gain: ones its channel timeline shows, from the page's oldest message
  /// on, other than the targets of edits and deletions this store has seen,
  /// which come back as [skipped]. One older than the page's newest message
  /// reached the relay late, as a retried send or a skewed clock does.
  _PageAdditions _rowsToAdd(
    SavedMessageTicket ticket,
    List<NostrEvent> events,
    _PageSpan span,
  ) {
    final candidates = [
      for (final event in events)
        if (event.createdAt >= span.oldest &&
            !span.ids.contains(event.id) &&
            _surfacesAtTopLevel(event))
          event,
    ];
    final mutated = threadMutations(ticket, [
      for (final event in candidates) event.id,
    ]);
    bool removed(NostrEvent event) =>
        mutated.edited.contains(event.id) || mutated.deleted.contains(event.id);
    return (
      rows: [
        for (final event in candidates)
          if (!removed(event)) event,
      ],
      skipped: [
        for (final event in candidates)
          if (removed(event)) event,
      ],
    );
  }

  /// Runs [operation] on the serial queue unless a purge is pending, which
  /// must finish, by a later save, before anything is read or written.
  Future<T?> _enqueueWithoutPurge<T>(
    T blocked,
    Future<T?> Function(String directory) operation,
  ) => _enqueue<T?>((directory) async {
    final marker = (await _purgeMarker(directory))!;
    final needsReset = await _withPurgeMarker(
      () async => _needsReset ??= await _purgePending(marker),
    );
    return needsReset ? blocked : await operation(directory);
  });
}

/// Reads the newest message of each listed page or, with [rows], merges
/// them into the one listed page.
final class _CatchUpRequest {
  const _CatchUpRequest({
    required this.path,
    required this.channelIds,
    this.coveredFrom = 0,
    this.rows,
    this.skipped = const [],
    this.payloadBudget = 0,
    this.databasePageLimit = 0,
  });

  final String path;
  final List<String> channelIds;
  final int coveredFrom;
  final List<NostrEvent>? rows;

  /// Messages left out of [rows] because an edit or deletion removed them.
  final List<String> skipped;
  final int payloadBudget;
  final int databasePageLimit;
}

/// The `created_at` of a saved page's oldest and newest message, and the
/// ids of its messages.
typedef _PageSpan = ({int oldest, int newest, Set<String> ids});

final class _CatchUpResult {
  const _CatchUpResult({
    this.newest = const {},
    this.written = false,
    this.retryable = false,
    this.reset = false,
  });

  /// The time span and messages of each saved page.
  final Map<String, _PageSpan> newest;

  /// Whether the page holds the merged rows.
  final bool written;
  final bool retryable;
  final bool reset;
}

final class _SavedPage {
  const _SavedPage({
    required this.wires,
    required this.events,
    required this.openedAt,
  });

  final Map<String, String> wires;
  final List<NostrEvent> events;
  final int openedAt;

  /// The `created_at` of the newest message, as [_newestRows] reads it.
  int? get newest {
    int? newest;
    for (final event in events.where(_isTimelineRow)) {
      if (newest == null || event.createdAt > newest) newest = event.createdAt;
    }
    return newest;
  }

  /// The `created_at` of the oldest message, as [_newestRows] reads it.
  int? get oldest {
    int? oldest;
    for (final event in events.where(_isTimelineRow)) {
      if (oldest == null || event.createdAt < oldest) oldest = event.createdAt;
    }
    return oldest;
  }
}

// Not a closure in the store, which would carry the store to the worker.
Future<_CatchUpResult> _runCatchUpOnWorker(_CatchUpRequest request) =>
    Isolate.run(() => _runCatchUp(request));

_CatchUpResult _runCatchUp(_CatchUpRequest request) {
  Database? db;
  try {
    if (!File(request.path).existsSync()) return const _CatchUpResult();
    // Recover any hot rollback journal before reading.
    db = sqlite3.open(request.path, mode: OpenMode.readWrite);
    _checkSchema(db);
    final rows = request.rows;
    if (rows == null) {
      return _CatchUpResult(
        newest: _newestRows(
          db,
          _trackedChannelPages(db, request.channelIds).toList(),
        ),
      );
    }
    final channelId = request.channelIds.single;
    final author =
        db.select('SELECT pubkey FROM relay_author').firstOrNull?['pubkey']
            as String?;
    final page = _trackedChannelPages(db, [channelId]).isEmpty
        ? null
        : _loadPage(db, channelId);
    final pruned = _prunedChannelEvents(db, channelId, [
      for (final row in rows) row.id,
    ]);
    db.close();
    db = null;
    // The page can have changed since its newest message was read.
    final newest = page?.newest;
    final oldest = page?.oldest;
    if (page == null ||
        newest == null ||
        oldest == null ||
        request.coveredFrom > newest + 1) {
      return const _CatchUpResult();
    }
    // A full page trims any row that sorts before its oldest, such as one the
    // history save cut within the oldest second, so leave those out.
    final pageRows = page.events.where(_isTimelineRow).toList()
      ..sort(compareChannelTimelineEventsChronologically);
    final full = pageRows.length >= SavedMessageStore.mergedPageRows;
    final added = [
      for (final row in rows)
        if (row.createdAt >= oldest &&
            !(full &&
                compareChannelTimelineEventsChronologically(
                      row,
                      pageRows.first,
                    ) <
                    0) &&
            !page.wires.containsKey(row.id) &&
            !pruned.contains(row.id))
          row,
    ];
    if (added.isEmpty) return _CatchUpResult(written: request.skipped.isEmpty);

    // Signature verification runs with no SQLite connection open.
    final merge = _mergePage(request, channelId, page, added, author);
    if (merge == null) return const _CatchUpResult();
    final (diskRequest, wires, byteSize) = merge;
    db = _openWritable(request.path, request.databasePageLimit);
    try {
      _saveWithEviction(
        db,
        diskRequest,
        wires,
        byteSize,
        openedAt: page.openedAt,
        skipped: request.skipped,
      );
    } on _EvictionRefused {
      return const _CatchUpResult();
    } on _PruneRecordFull {
      return const _CatchUpResult();
    } on SqliteException catch (error) {
      // Still full after evicting the pages it may: keep the page as it was.
      if (error.resultCode != SqlError.SQLITE_FULL) rethrow;
      return const _CatchUpResult(retryable: true);
    }
    return const _CatchUpResult(written: true);
  } on SqliteException catch (error) {
    if (!_isInvalidDatabase(error)) rethrow;
    db?.close();
    db = null;
    _deleteDatabase(request.path);
    return const _CatchUpResult(reset: true);
  } on FormatException {
    db?.close();
    db = null;
    _deleteDatabase(request.path);
    return const _CatchUpResult(reset: true);
  } finally {
    db?.close();
  }
}

Map<String, _PageSpan> _newestRows(Database db, List<String> channelIds) {
  final spans = <String, ({int oldest, int newest, Set<String> ids})>{};
  for (final row in db.select(
    r'''
    SELECT page_events.channel_id AS channel_id, events.id AS id,
           json_extract(events.wire, '$.created_at') AS created_at
    FROM page_events JOIN events ON events.id = page_events.event_id
    WHERE page_events.root_id = ''
      AND page_events.channel_id IN (SELECT value FROM json_each(?))
      AND json_extract(events.wire, '$.kind') IN (SELECT value FROM json_each(?))
  ''',
    [jsonEncode(channelIds), jsonEncode(EventKind.channelTimelineContentKinds)],
  )) {
    final channelId = row['channel_id'] as String;
    final at = row['created_at'] as int;
    final span = spans[channelId];
    spans[channelId] = span == null
        ? (oldest: at, newest: at, ids: {row['id'] as String})
        : (
            oldest: min(span.oldest, at),
            newest: max(span.newest, at),
            ids: span.ids..add(row['id'] as String),
          );
  }
  return spans;
}

_SavedPage? _loadPage(Database db, String channelId) {
  final meta = db.select(
    "SELECT opened_at FROM pages WHERE channel_id = ? AND root_id = ''",
    [channelId],
  );
  if (meta.isEmpty) return null;
  final wires = <String, String>{};
  final events = <NostrEvent>[];
  try {
    for (final row in db.select(
      '''
      SELECT events.id AS id, wire
      FROM page_events JOIN events ON events.id = page_events.event_id
      WHERE channel_id = ? AND root_id = '' ORDER BY position
    ''',
      [channelId],
    )) {
      final wire = row['wire'] as String;
      wires[row['id'] as String] = wire;
      events.add(NostrEvent.fromJson(jsonDecode(wire) as Map<String, dynamic>));
    }
  } on TypeError {
    throw const FormatException('cached event shape');
  }
  return _SavedPage(
    wires: wires,
    events: events,
    openedAt: meta.single['opened_at'] as int,
  );
}

/// The write that adds [added] to [page], or null to leave the page as it
/// is: none of it would be kept, or the result cannot be saved.
///
/// The merged events go through the same candidate and verification rules as
/// a page saved from the timeline, so edits, deletions and summaries are
/// kept only with their target and only when verified, and a page whose
/// payload is over its limit is not written at all.
(_DiskRequest, Map<String, String>, int)? _mergePage(
  _CatchUpRequest request,
  String channelId,
  _SavedPage page,
  List<NostrEvent> added,
  String? relayAuthor,
) {
  final address = (channelId: channelId, rootId: '');
  final rowLimit = max(
    SavedMessageStore.mergedPageRows,
    page.events.where(_isTimelineRow).length,
  );
  diskRequestFor(List<NostrEvent> events) => _DiskRequest(
    path: request.path,
    action: _DiskAction.save,
    page: address,
    databasePageLimit: request.databasePageLimit,
    events: events,
    relayAuthor: relayAuthor,
    payloadBudget: request.payloadBudget,
  );
  // Only the newest rows can be kept, so only those are verified, newest
  // first until the limit is met, so that one that fails cannot take a kept
  // row's place.
  final candidates = [
    for (final event in _cacheCandidates(added, address))
      if (_surfacesAtTopLevel(event)) event,
  ]..sort(compareChannelTimelineEventsChronologically);
  final newWires = <String, String>{};
  var end = candidates.length;
  while (end > 0 && newWires.length < rowLimit) {
    final start = max(0, end - (rowLimit - newWires.length));
    final batch = candidates.sublist(start, end);
    final checked = _verifiedWires(
      diskRequestFor(batch),
      batch,
      const {},
      const {},
    );
    // The size rule omitting the batch leaves its newest rows unknown, so
    // keep the page rather than fill it from older ones.
    if (checked == null || identical(checked.$1, _omittedWires)) return null;
    newWires.addAll(checked.$1);
    end = start;
  }
  if (newWires.isEmpty) return null;
  final merged = _newestPageEvents([
    ...page.events,
    for (final event in candidates)
      if (newWires.containsKey(event.id)) event,
  ], rowLimit: rowLimit);
  final diskRequest = diskRequestFor(merged);
  final verified = _verifiedWires(
    diskRequest,
    _cacheCandidates(merged, address),
    {...page.wires, ...newWires},
    const {},
  );
  if (verified == null) return null;
  final (wires, byteSize) = verified;
  // An empty result is the oversize rule omitting the page as a whole. Keep
  // the page already saved rather than delete it.
  if (wires.isEmpty ||
      wires.length > SavedMessageStore.maxPageEvents ||
      byteSize > request.payloadBudget ||
      !newWires.keys.any(wires.containsKey)) {
    return null;
  }
  return (diskRequest, wires, byteSize);
}

bool _isTimelineRow(NostrEvent event) =>
    EventKind.channelTimelineContentKinds.contains(event.kind);

/// Whether the channel timeline shows [event] itself: the relay's top-level
/// window omits a thread reply unless it is also sent to the channel.
bool _surfacesAtTopLevel(NostrEvent event) =>
    !EventKind.channelTimelineContentKinds.contains(event.kind) ||
    event.threadReference.parentId == null ||
    isBroadcastReply(event.tags);

/// [events] without their oldest messages, and the summaries and aux events
/// that only referred to those, until at most [rowLimit] messages and
/// [SavedMessageStore.maxPageEvents] events remain.
List<NostrEvent> _newestPageEvents(
  List<NostrEvent> events, {
  required int rowLimit,
}) {
  final rows = events.where(_isTimelineRow).toList()
    ..sort(compareChannelTimelineEventsChronologically);
  if (rows.length <= rowLimit &&
      events.length <= SavedMessageStore.maxPageEvents) {
    return events;
  }
  final rowIds = {for (final row in rows) row.id};
  final attached = <String, int>{};
  for (final event in events) {
    if (_isTimelineRow(event)) continue;
    for (final tag in event.tags) {
      if (tag.length > 1 && tag[0] == 'e' && rowIds.contains(tag[1])) {
        attached.update(tag[1], (count) => count + 1, ifAbsent: () => 1);
        break;
      }
    }
  }
  var remaining = events.length;
  var remainingRows = rows.length;
  final dropped = <String>{};
  for (final row in rows) {
    if (remainingRows <= rowLimit &&
        remaining <= SavedMessageStore.maxPageEvents) {
      break;
    }
    dropped.add(row.id);
    remainingRows--;
    remaining -= 1 + (attached[row.id] ?? 0);
  }
  return [
    for (final event in events)
      if (!dropped.contains(event.id)) event,
  ];
}
