part of 'saved_message_store.dart';

const _version = 3;
// Leave space for a rollback journal containing one copy of each original
// page plus its record headers, even if the process exits during a write.
const _maxDatabasePages = 11520; // 45 MiB at 4 KiB per page.
const _maxWindowBytes = 2 * 1024 * 1024;

/// The wires [_verifiedWires] returns when [_maxWindowBytes] omits the whole
/// page. A map has an identity to compare against; a record does not.
final _omittedWires = Map<String, String>.unmodifiable({});

enum _DiskAction { read, inspect, touch, save, removeChannel, relayAuthor }

final class _DiskRequest {
  const _DiskRequest({
    required this.path,
    required this.action,
    required this.page,
    required this.databasePageLimit,
    this.events = const [],
    this.relayAuthor,
    this.payloadBudget = 0,
    this.targets,
    this.requiredEdits = const {},
  });

  final String path;
  final _DiskAction action;
  final SavedMessagePage page;
  final int databasePageLimit;
  final List<NostrEvent> events;
  final String? relayAuthor;
  final int payloadBudget;
  final Map<String, bool>? targets;
  final Set<String> requiredEdits;
}

final class _DiskResult {
  const _DiskResult({
    this.events,
    this.pruned = const {},
    this.reset = false,
    this.recencyFailure,
    this.relayAuthor,
    this.gapless = false,
    this.extended = false,
  });

  final List<NostrEvent>? events;
  final Map<String, bool> pruned;

  /// Whether a channel page still holds every row since history saved it.
  final bool gapless;

  /// Whether a catch-up extended a channel page since history saved it.
  final bool extended;
  final bool reset;
  final StackTrace? recencyFailure;
  final String? relayAuthor;
}

String _path(String directory, String scope) =>
    p.join(directory, '$scope-v$_version.sqlite');

Future<_DiskResult> _runDisk(_DiskRequest request) =>
    Isolate.run(() => _accessDatabase(request));

_DiskResult _accessDatabase(_DiskRequest request) {
  Database? db;
  try {
    final file = File(request.path);
    final existed = request.action == _DiskAction.removeChannel
        ? _canOpenForRemoval(file)
        : file.existsSync();
    if (!existed &&
        (request.action != _DiskAction.save || request.events.isEmpty)) {
      return const _DiskResult();
    }
    final candidates =
        request.action == _DiskAction.save &&
            request.events.length <= SavedMessageStore.maxPageEvents
        ? _cacheCandidates(request.events, request.page).toList()
        : const <NostrEvent>[];
    var knownWires = const <String, String>{};
    var pruned = const <String, bool>{};
    final requiredEdits = request.requiredEdits.toSet();
    if (existed && candidates.isNotEmpty) {
      // Recover any hot rollback journal before reading verified copies.
      db = sqlite3.open(request.path, mode: OpenMode.readWrite);
      _checkSchema(db);
      knownWires = _knownWires(db, candidates);
      if (request.page.rootId.isNotEmpty) {
        requiredEdits.addAll(_savedEditTargets(db, request.page));
        pruned = _prunedEvents(db, request.page);
        requiredEdits.addAll(pruned.keys.where((id) => pruned[id]!));
      }
      db.close();
      db = null;
    }

    // Signature verification runs with no SQLite connection open.
    final verified = _verifiedWires(
      request,
      candidates.where((event) => pruned[event.id] != false),
      knownWires,
      requiredEdits,
    );
    if (verified == null) return const _DiskResult();
    final (wires, byteSize) = verified;
    if (!existed) file.parent.createSync(recursive: true);
    db = _openWritable(
      request.path,
      request.databasePageLimit,
      create: !existed,
    );
    return switch (request.action) {
      _DiskAction.read => _readPage(db, request.page),
      _DiskAction.inspect => _readPage(db, request.page, includePruned: true),
      _DiskAction.touch => _touchPage(db, request.page),
      _DiskAction.save => _saveWithEviction(db, request, wires, byteSize),
      _DiskAction.removeChannel => _removeChannel(db, request),
      _DiskAction.relayAuthor => _DiskResult(
        relayAuthor:
            db.select('SELECT pubkey FROM relay_author').firstOrNull?['pubkey']
                as String?,
      ),
    };
  } on SqliteException catch (error) {
    if (!_isInvalidDatabase(error)) rethrow;
    db?.close();
    db = null;
    _deleteDatabase(request.path);
    return const _DiskResult(reset: true);
  } on FormatException {
    db?.close();
    db = null;
    _deleteDatabase(request.path);
    return const _DiskResult(reset: true);
  } finally {
    db?.close();
  }
}

Database _openWritable(
  String path,
  int databasePageLimit, {
  bool create = false,
}) {
  final db = sqlite3.open(path);
  try {
    db.execute('PRAGMA foreign_keys = ON');
    db.execute('PRAGMA secure_delete = ON');
    if (create) _initializeSchema(db);
    _checkSchema(db);
    db.execute('PRAGMA max_page_count = $databasePageLimit');
    // Avoid multiple journal segments with sector padding during a write.
    db.execute('PRAGMA cache_spill = OFF');
    return db;
  } catch (_) {
    db.close();
    rethrow;
  }
}

// A false exists() result can also mean an inaccessible path. A purge must
// distinguish that from a database that was never created.
bool _canOpenForRemoval(File file) {
  try {
    file.openSync().closeSync();
    return true;
  } on FileSystemException catch (error) {
    if (error.osError?.errorCode == _noSuchFile) return false;
    rethrow;
  }
}

bool _isInvalidDatabase(SqliteException error) =>
    error.resultCode == SqlError.SQLITE_CORRUPT ||
    error.resultCode == SqlError.SQLITE_NOTADB;

void _initializeSchema(Database db) {
  db.execute('PRAGMA page_size = 4096');
  db.execute('PRAGMA journal_mode = DELETE');
  db.execute('''
    BEGIN;
    CREATE TABLE relay_author (pubkey TEXT NOT NULL);
    CREATE TABLE pages (
      channel_id TEXT NOT NULL,
      root_id TEXT NOT NULL,
      opened_at INTEGER NOT NULL,
      byte_size INTEGER NOT NULL,
      PRIMARY KEY (channel_id, root_id)
    );
    CREATE TABLE events (id TEXT PRIMARY KEY, wire TEXT NOT NULL);
    CREATE TABLE page_events (
      channel_id TEXT NOT NULL,
      root_id TEXT NOT NULL,
      position INTEGER NOT NULL,
      event_id TEXT NOT NULL REFERENCES events(id),
      PRIMARY KEY (channel_id, root_id, position),
      FOREIGN KEY (channel_id, root_id)
        REFERENCES pages(channel_id, root_id) ON DELETE CASCADE
    );
    CREATE INDEX page_events_event_id ON page_events(event_id);
    PRAGMA user_version = $_version;
    COMMIT;
  ''');
}

void _checkSchema(Database db) {
  final version = db.select('PRAGMA user_version').single.values.single;
  if (version != _version) throw const FormatException('cache format');
}

void _ensurePrunedEvents(Database db) => db.execute('''
  CREATE TABLE IF NOT EXISTS pruned_thread_events (
    channel_id TEXT NOT NULL,
    root_id TEXT NOT NULL,
    event_id TEXT NOT NULL,
    edited INTEGER NOT NULL,
    PRIMARY KEY (channel_id, root_id, event_id),
    FOREIGN KEY (channel_id, root_id)
      REFERENCES pages(channel_id, root_id) ON DELETE CASCADE
  )
''');

// A catch-up extends only a channel page that this format's records cover:
// one saved from history since they were kept, whose removed messages are
// recorded. A page from an earlier build may have lost a message to an edit
// with no record, which a catch-up would bring back.

bool _hasChannelPageRecords(Database db) => db.select('''
    SELECT 1 FROM sqlite_schema
    WHERE type = 'table' AND name = 'tracked_channel_pages'
  ''').isNotEmpty;

void _ensureChannelPageRecords(Database db) => db.execute('''
  CREATE TABLE IF NOT EXISTS tracked_channel_pages (
    channel_id TEXT PRIMARY KEY
  );
  CREATE TABLE IF NOT EXISTS pruned_channel_events (
    channel_id TEXT NOT NULL,
    event_id TEXT NOT NULL,
    PRIMARY KEY (channel_id, event_id)
  );
''');

// A catch-up marks the page it extends until history saves it again or the
// page goes. Only such a page can hold merged rows past a removed one, so
// only its records decide whether it reads gapless; untracking a channel
// leaves the mark, which then keeps the page from reading gapless.

bool _hasExtendedChannelPages(Database db) => db.select('''
    SELECT 1 FROM sqlite_schema
    WHERE type = 'table' AND name = 'extended_channel_pages'
  ''').isNotEmpty;

/// Marks [channel]'s page as extended by a catch-up and records [skipped],
/// the messages the catch-up left out because an edit or deletion removed
/// them, so the page does not read gapless past them.
void _markExtendedChannelPage(
  Database db,
  String channel,
  List<String> skipped,
) {
  db.execute('''
    CREATE TABLE IF NOT EXISTS extended_channel_pages (
      channel_id TEXT PRIMARY KEY
    )
  ''');
  db.execute('INSERT OR IGNORE INTO extended_channel_pages VALUES (?)', [
    channel,
  ]);
  if (skipped.isNotEmpty) {
    _recordPrunedChannelEvents(
      db,
      channel,
      jsonEncode({for (final id in skipped) id: true}),
    );
  }
}

/// Starts the records of [channel]'s page, which history just saved.
void _trackChannelPage(Database db, String channel) {
  _ensureChannelPageRecords(db);
  db.execute('INSERT OR IGNORE INTO tracked_channel_pages VALUES (?)', [
    channel,
  ]);
  db.execute('DELETE FROM pruned_channel_events WHERE channel_id = ?', [
    channel,
  ]);
}

/// Ends the records of [channel]'s page, or of every page.
void _forgetChannelPages(Database db, [String? channel]) {
  if (!_hasChannelPageRecords(db)) return;
  final match = channel == null ? '' : ' WHERE channel_id = ?';
  final key = [?channel];
  db.execute('DELETE FROM tracked_channel_pages$match', key);
  db.execute('DELETE FROM pruned_channel_events$match', key);
}

/// Records the messages an edit or deletion removed from a tracked channel
/// page, which a catch-up must not add back: its window carries neither the
/// edits nor, once the app relaunches, the store's in-memory record of them.
/// The record never makes room by evicting a page: a channel it cannot be
/// written for, or with more than [_maxPrunedChannelEvents], stops being
/// extended until history saves its page again.
void _recordPrunedChannelEvents(Database db, String channel, String targets) {
  if (!_hasChannelPageRecords(db)) return;
  final tracked = db.select(
    '''
    SELECT 1 FROM tracked_channel_pages
    WHERE channel_id = ? AND EXISTS (
      SELECT 1 FROM pages WHERE channel_id = ? AND root_id = ''
    )
  ''',
    [channel, channel],
  );
  if (tracked.isEmpty) {
    _forgetChannelPages(db, channel);
    return;
  }
  db.execute('SAVEPOINT pruned_channel_events');
  try {
    db.execute(
      '''
      INSERT OR REPLACE INTO pruned_channel_events
      SELECT ?, key FROM json_each(?)
    ''',
      [channel, targets],
    );
    db.execute('RELEASE pruned_channel_events');
  } on SqliteException catch (error) {
    if (error.resultCode != SqlError.SQLITE_FULL) rethrow;
    // SQLite can roll back the whole transaction on a full disk.
    if (db.autocommit) throw const _PruneRecordFull();
    db.execute('ROLLBACK TO pruned_channel_events');
    db.execute('RELEASE pruned_channel_events');
    _forgetChannelPages(db, channel);
    return;
  }
  final count =
      db.select(
            'SELECT COUNT(*) AS n FROM pruned_channel_events '
            'WHERE channel_id = ?',
            [channel],
          ).single['n']
          as int;
  if (count > _maxPrunedChannelEvents) _forgetChannelPages(db, channel);
}

const _maxPrunedChannelEvents = 4 * SavedMessageStore.mergedPageRows;

/// A full disk rolled back the removal while it recorded the removed ids.
final class _PruneRecordFull implements Exception {
  const _PruneRecordFull();
}

/// Whether [page] holds no merged rows past a missing one: no catch-up
/// extended it since history saved it, or it is tracked and no edit or
/// deletion has removed a row from it since.
bool _channelPageGapless(
  Database db,
  SavedMessagePage page, {
  required bool extended,
}) {
  if (!extended) return true;
  if (!_hasChannelPageRecords(db)) return false;
  return db
      .select(
        '''
    SELECT 1 FROM tracked_channel_pages
    WHERE channel_id = ? AND NOT EXISTS (
      SELECT 1 FROM pruned_channel_events WHERE channel_id = ?
    )
  ''',
        [page.channelId, page.channelId],
      )
      .isNotEmpty;
}

bool _channelPageExtended(Database db, SavedMessagePage page) =>
    _hasExtendedChannelPages(db) &&
    db.select('SELECT 1 FROM extended_channel_pages WHERE channel_id = ?', [
      page.channelId,
    ]).isNotEmpty;

/// The channels among [channelIds] whose page a catch-up may extend.
Set<String> _trackedChannelPages(Database db, List<String> channelIds) {
  if (!_hasChannelPageRecords(db)) return const {};
  return {
    for (final row in db.select(
      '''
      SELECT channel_id FROM tracked_channel_pages
      WHERE channel_id IN (SELECT value FROM json_each(?))
    ''',
      [jsonEncode(channelIds)],
    ))
      row['channel_id'] as String,
  };
}

/// The ids among [ids] that [_recordPrunedChannelEvents] recorded for
/// [channel].
Set<String> _prunedChannelEvents(
  Database db,
  String channel,
  Iterable<String> ids,
) {
  if (!_hasChannelPageRecords(db)) return const {};
  return {
    for (final row in db.select(
      '''
      SELECT event_id FROM pruned_channel_events
      WHERE channel_id = ? AND event_id IN (SELECT value FROM json_each(?))
    ''',
      [
        channel,
        jsonEncode([...ids]),
      ],
    ))
      row['event_id'] as String,
  };
}

bool _hasPrunedEventsTable(Database db) => db.select('''
    SELECT 1 FROM sqlite_schema
    WHERE type = 'table' AND name = 'pruned_thread_events'
  ''').isNotEmpty;

Map<String, bool> _prunedEvents(Database db, SavedMessagePage page) {
  if (!_hasPrunedEventsTable(db)) return const {};
  return {
    for (final row in db.select(
      '''
      SELECT event_id, edited FROM pruned_thread_events
      WHERE channel_id = ? AND root_id = ? ORDER BY rowid
      ''',
      [page.channelId, page.rootId],
    ))
      row['event_id'] as String: row['edited'] == 1,
  };
}

_DiskResult _readPage(
  Database db,
  SavedMessagePage page, {
  bool includePruned = false,
}) {
  final key = [page.channelId, page.rootId];
  final pruned = includePruned
      ? _prunedEvents(db, page)
      : const <String, bool>{};
  final rows = db.select('''
    SELECT wire FROM page_events JOIN events ON events.id = page_events.event_id
    WHERE channel_id = ? AND root_id = ? ORDER BY position
  ''', key);
  if (rows.isEmpty) {
    return pruned.isEmpty
        ? const _DiskResult()
        : _DiskResult(events: const [], pruned: pruned);
  }
  final extended = page.rootId.isEmpty && _channelPageExtended(db, page);
  final gapless =
      page.rootId.isEmpty && _channelPageGapless(db, page, extended: extended);
  final events = <NostrEvent>[];
  try {
    for (final row in rows) {
      events.add(
        NostrEvent.fromJson(
          jsonDecode(row['wire'] as String) as Map<String, dynamic>,
        ),
      );
    }
  } on TypeError {
    throw const FormatException('cached event shape');
  }
  try {
    _touchPage(db, page);
  } on SqliteException catch (error, stackTrace) {
    if (_isInvalidDatabase(error)) rethrow;
    return _DiskResult(
      events: events,
      pruned: pruned,
      gapless: gapless,
      extended: extended,
      recencyFailure: stackTrace,
    );
  }
  return _DiskResult(
    events: events,
    pruned: pruned,
    gapless: gapless,
    extended: extended,
  );
}

_DiskResult _touchPage(Database db, SavedMessagePage page) {
  db.execute(
    'UPDATE pages SET opened_at = ? WHERE channel_id = ? AND root_id = ?',
    [DateTime.now().microsecondsSinceEpoch, page.channelId, page.rootId],
  );
  return const _DiskResult();
}

Map<String, String> _knownWires(Database db, List<NostrEvent> candidates) {
  final ids = candidates.map((event) => event.id).toSet();
  return {
    for (final row in db.select(
      '''
      SELECT id, wire FROM events WHERE id IN (SELECT value FROM json_each(?))
    ''',
      [jsonEncode(ids.toList())],
    ))
      row['id'] as String: row['wire'] as String,
  };
}

Iterable<String> _savedEditTargets(Database db, SavedMessagePage page) sync* {
  for (final row in db.select(
    r'''
    SELECT wire FROM page_events JOIN events ON events.id = page_events.event_id
    WHERE channel_id = ? AND root_id = ? AND json_extract(wire, '$.kind') = ?
  ''',
    [page.channelId, page.rootId, EventKind.streamMessageEdit],
  )) {
    final event = NostrEvent.fromJson(
      jsonDecode(row['wire'] as String) as Map<String, dynamic>,
    );
    final target = _savedEditTarget(event);
    if (target != null) yield target;
  }
}

String? _savedEditTarget(NostrEvent event) => event.tags.reversed
    .where((tag) => tag.length > 1 && tag[0] == 'e')
    .firstOrNull?[1];

(Map<String, String>, int)? _verifiedWires(
  _DiskRequest request,
  Iterable<NostrEvent> candidates,
  Map<String, String> knownWires,
  Set<String> requiredEdits,
) {
  final page = request.page;
  final selected = <String, String>{};
  final rootIds = <String>{};
  final edits = <String, String>{};
  final deleted = <String>{};
  var byteSize = 0;
  for (final event in candidates) {
    if (selected.containsKey(event.id)) continue;
    if (!matchesSavedMessageAuthority(event, request.relayAuthor)) continue;
    if (event.kind == EventKind.channelThreadSummary) {
      final target = event.getTagValue('e');
      if (!rootIds.contains(target) || event.getTagValue('d') != target) {
        continue;
      }
    }
    if (EventKind.channelAuxEventKinds.contains(event.kind) &&
        !event.tags.any(
          (tag) =>
              tag.length > 1 &&
              tag[0] == 'e' &&
              (selected.containsKey(tag[1]) || tag[1] == page.rootId),
        )) {
      continue;
    }
    final wire = jsonEncode(event.toJson());
    final length = utf8.encode(wire).length;
    if (knownWires[event.id] != wire &&
        !verifySavedMessageEvent(event, relayAuthor: request.relayAuthor)) {
      // Keep the previous thread page when we cannot verify a mutation.
      // Dropping it alone could restore the text it edits or deletes.
      if (page.rootId.isNotEmpty &&
          (event.kind == EventKind.streamMessageEdit ||
              event.kind == EventKind.deletion ||
              event.kind == EventKind.nip29DeleteEvent)) {
        return null;
      }
      continue;
    }
    // A truncated response can expose originals whose edits or deletions
    // occur later in the response. Drop the whole page if it cannot fit.
    if (byteSize + length > _maxWindowBytes) return (_omittedWires, 0);
    selected[event.id] = wire;
    if (EventKind.channelTimelineContentKinds.contains(event.kind)) {
      rootIds.add(event.id);
    } else if (requiredEdits.isNotEmpty &&
        event.kind == EventKind.streamMessageEdit) {
      final target = _savedEditTarget(event);
      if (target != null) edits[event.id] = target;
    } else if (requiredEdits.isNotEmpty &&
        (event.kind == EventKind.deletion ||
            event.kind == EventKind.nip29DeleteEvent)) {
      deleted.addAll(
        event.tags
            .where((tag) => tag.length > 1 && tag[0] == 'e')
            .map((tag) => tag[1]),
      );
    }
    byteSize += length;
  }
  // Never write original text for an observed edit without verified proof.
  final confirmed = edits.entries
      .where((edit) => !deleted.contains(edit.key))
      .map((edit) => edit.value)
      .toSet();
  for (final id in requiredEdits.difference(confirmed)) {
    final removed = selected.remove(id);
    if (removed != null) byteSize -= utf8.encode(removed).length;
  }
  return (selected, byteSize);
}

_DiskResult _saveWithEviction(
  Database db,
  _DiskRequest request,
  Map<String, String> wires,
  int byteSize, {
  int? openedAt,
  List<String> skipped = const [],
}) {
  try {
    return _savePage(
      db,
      request,
      wires,
      byteSize,
      openedAt: openedAt,
      skipped: skipped,
    );
  } on SqliteException catch (error) {
    if (error.resultCode != SqlError.SQLITE_FULL) rethrow;
    // Indexes and references can fill the file before the wire budget.
    // Reclaim space from the least recently opened pages and try once.
    return _savePage(
      db,
      request,
      wires,
      byteSize,
      openedAt: openedAt,
      databasePageBudget: request.databasePageLimit * 3 ~/ 4,
      skipped: skipped,
    );
  }
}

/// Thrown, after rolling back, when making room for a page would evict a
/// page opened at or after the page being saved.
final class _EvictionRefused implements Exception {
  const _EvictionRefused();
}

_DiskResult _savePage(
  Database db,
  _DiskRequest request,
  Map<String, String> selected,
  int byteSize, {
  int? openedAt,
  int? databasePageBudget,
  List<String> skipped = const [],
}) {
  final page = request.page;
  final oldAuthor = db
      .select('SELECT pubkey FROM relay_author')
      .firstOrNull?['pubkey'];
  final rotated =
      oldAuthor != null &&
      request.relayAuthor != null &&
      oldAuthor != request.relayAuthor;
  final pruned = !rotated && page.rootId.isNotEmpty && request.events.isNotEmpty
      ? _prunedEvents(db, page)
      : const <String, bool>{};
  db.execute('BEGIN IMMEDIATE');
  try {
    if (rotated) {
      db.execute(
        'DELETE FROM pages; DELETE FROM events; DELETE FROM relay_author;',
      );
      _forgetChannelPages(db);
      if (_hasExtendedChannelPages(db)) {
        db.execute('DELETE FROM extended_channel_pages');
      }
    }
    if (request.relayAuthor != null && (oldAuthor == null || rotated)) {
      db.execute('INSERT INTO relay_author VALUES (?)', [request.relayAuthor]);
    }
    _deletePage(db, page.channelId, page.rootId);
    final writes =
        (selected.isNotEmpty || pruned.isNotEmpty) &&
        byteSize <= request.payloadBudget;
    // History replaced the page, or left none to extend.
    final replacesChannelPage = page.rootId.isEmpty && openedAt == null;
    if (replacesChannelPage && !writes) {
      _forgetChannelPages(db, page.channelId);
    }
    if (writes) {
      _evictPages(
        db,
        request.payloadBudget - byteSize,
        databasePageBudget,
        // A merge keeps its recency, so it displaces only older pages.
        openedBefore: openedAt,
      );
      // A merge keeps the page's recency: only an open makes it recent.
      final insertedAt = openedAt ?? DateTime.now().microsecondsSinceEpoch;
      db.execute('INSERT INTO pages VALUES (?, ?, ?, ?)', [
        page.channelId,
        page.rootId,
        insertedAt,
        byteSize,
      ]);
      if (pruned.isNotEmpty) {
        db.execute(
          '''
          INSERT INTO pruned_thread_events
          SELECT ?, ?, key, value FROM json_each(?)
        ''',
          [page.channelId, page.rootId, jsonEncode(pruned)],
        );
      }
      final insertEvent = db.prepare(
        'INSERT OR IGNORE INTO events VALUES (?, ?)',
      );
      final insertReference = db.prepare(
        'INSERT INTO page_events VALUES (?, ?, ?, ?)',
      );
      try {
        var position = 0;
        for (final entry in selected.entries) {
          insertEvent.execute([entry.key, entry.value]);
          insertReference.execute([
            page.channelId,
            page.rootId,
            position++,
            entry.key,
          ]);
        }
      } finally {
        insertReference.close();
        insertEvent.close();
      }
      // After eviction: the records can allocate, and a full cache must
      // make room for them like it does for the page.
      if (replacesChannelPage) _trackChannelPage(db, page.channelId);
      if (page.rootId.isEmpty && openedAt != null) {
        _markExtendedChannelPage(db, page.channelId, skipped);
      }
    }
    db.execute('COMMIT');
  } catch (_) {
    if (!db.autocommit) db.execute('ROLLBACK');
    rethrow;
  }
  return const _DiskResult();
}

void _evictPages(
  Database db,
  int budget,
  int? databasePageBudget, {
  int? openedBefore,
}) {
  final pages = db.select('''
    SELECT channel_id, root_id, byte_size, opened_at FROM pages ORDER BY opened_at, channel_id, root_id
  ''');
  var total = pages.fold(0, (sum, page) => sum + (page['byte_size'] as int));
  for (final page in pages) {
    if (total <= budget &&
        (databasePageBudget == null ||
            _allocatedDatabasePages(db) <= databasePageBudget)) {
      break;
    }
    if (openedBefore != null && (page['opened_at'] as int) >= openedBefore) {
      throw const _EvictionRefused();
    }
    _deletePage(db, page['channel_id'] as String, page['root_id'] as String);
    if (page['root_id'] == '') {
      _forgetChannelPages(db, page['channel_id'] as String);
    }
    total -= page['byte_size'] as int;
  }
}

int _allocatedDatabasePages(Database db) =>
    db.select('''
  SELECT (SELECT page_count FROM pragma_page_count)
       - (SELECT freelist_count FROM pragma_freelist_count) AS used
''').single['used']
        as int;

Iterable<NostrEvent> _cacheCandidates(
  List<NostrEvent> events,
  SavedMessagePage page,
) sync* {
  final aux = <NostrEvent>[];
  for (final event in events) {
    if (EventKind.channelAuxEventKinds.contains(event.kind)) {
      if (event.channelId == page.channelId || event.channelId == null) {
        aux.add(event);
      }
    } else if (event.channelId == page.channelId &&
        (EventKind.channelTimelineContentKinds.contains(event.kind) ||
            event.kind == EventKind.channelThreadSummary)) {
      yield event;
    }
  }
  // The channel bridge can include deletions of reactions as a second hop.
  yield* aux.where(
    (event) =>
        event.kind != EventKind.deletion &&
        event.kind != EventKind.nip29DeleteEvent,
  );
  yield* aux.where(
    (event) =>
        event.kind == EventKind.deletion ||
        event.kind == EventKind.nip29DeleteEvent,
  );
}

_DiskResult _removeChannel(
  Database db,
  _DiskRequest request, {
  bool evict = false,
  bool recordPrunes = true,
}) {
  final channel = request.page.channelId;
  final targets = request.targets;
  db.execute('BEGIN IMMEDIATE');
  try {
    if (targets == null) {
      _deletePage(db, channel, null);
      _forgetChannelPages(db, channel);
    } else {
      if (evict) {
        _evictPages(
          db,
          request.payloadBudget,
          request.databasePageLimit * 3 ~/ 4,
        );
      }
      final mutations = jsonEncode(targets);
      if (recordPrunes) {
        _recordPrunedChannelEvents(db, channel, mutations);
      } else {
        _forgetChannelPages(db, channel);
      }
      final hasPrunedEvents = _recordPrunedEvents(db, channel, mutations);
      if (_deleteEventReferences(
        db,
        'channel_id = ? AND event_id IN (SELECT key FROM json_each(?))',
        [channel, mutations],
      )) {
        db.execute(
          '''
          UPDATE pages SET byte_size = (
            SELECT COALESCE(SUM(length(CAST(wire AS BLOB))), 0)
            FROM page_events JOIN events ON events.id = page_events.event_id
            WHERE page_events.channel_id = pages.channel_id
              AND page_events.root_id = pages.root_id
          ) WHERE channel_id = ?;
        ''',
          [channel],
        );
        final keepPrunedPages = hasPrunedEvents
            ? '''
             AND NOT EXISTS (
               SELECT 1 FROM pruned_thread_events
               WHERE channel_id = pages.channel_id AND root_id = pages.root_id
             )'''
            : '';
        db.execute(
          'DELETE FROM pages WHERE channel_id = ? AND byte_size = 0 $keepPrunedPages',
          [channel],
        );
        final channelPage = db.select(
          "SELECT 1 FROM pages WHERE channel_id = ? AND root_id = ''",
          [channel],
        );
        if (channelPage.isEmpty) {
          _forgetChannelPages(db, channel);
          _clearExtendedChannelPage(db, channel);
        }
      }
    }
    db.execute('COMMIT');
  } on _PruneRecordFull {
    // Untrack the channel rather than evict pages for its bookkeeping.
    return _removeChannel(db, request, evict: evict, recordPrunes: false);
  } catch (error) {
    if (!db.autocommit) db.execute('ROLLBACK');
    if (!evict &&
        targets != null &&
        error is SqliteException &&
        error.resultCode == SqlError.SQLITE_FULL) {
      return _removeChannel(db, request, evict: true);
    }
    rethrow;
  }
  return const _DiskResult();
}

bool _recordPrunedEvents(Database db, String channel, String mutations) {
  if (!_hasPrunedEventsTable(db)) {
    final threadRows = db.select(
      '''
      SELECT 1 FROM page_events pe JOIN json_each(?) t ON t.key = pe.event_id
      WHERE pe.channel_id = ? AND pe.root_id <> '' LIMIT 1
    ''',
      [mutations, channel],
    );
    if (threadRows.isEmpty) return false;
    _ensurePrunedEvents(db);
  }
  db.execute(
    '''
        INSERT OR REPLACE INTO pruned_thread_events
        SELECT channel_id, root_id, event_id, MIN(edited)
        FROM (
          SELECT pe.channel_id, pe.root_id, pe.event_id, t.value AS edited
          FROM page_events pe JOIN json_each(?) t ON t.key = pe.event_id
          WHERE pe.channel_id = ? AND pe.root_id <> ''
          UNION ALL
          SELECT pe.channel_id, pe.root_id, pe.event_id, MIN(pe.edited, t.value)
          FROM pruned_thread_events pe JOIN json_each(?) t ON t.key = pe.event_id
          WHERE pe.channel_id = ?
        ) GROUP BY channel_id, root_id, event_id
      ''',
    [mutations, channel, mutations, channel],
  );
  db.execute(
    '''
        DELETE FROM pruned_thread_events WHERE rowid IN (
          SELECT rowid FROM (
            SELECT rowid, ROW_NUMBER() OVER (PARTITION BY root_id ORDER BY rowid DESC) AS newest
            FROM pruned_thread_events WHERE channel_id = ?
          ) WHERE newest > ?
        )
      ''',
    [channel, SavedMessageStore.maxPageEvents],
  );
  return true;
}

void _deletePage(Database db, String channel, String? root) {
  final key = [channel, ?root];
  final match = root == null
      ? 'channel_id = ?'
      : 'channel_id = ? AND root_id = ?';
  _deleteEventReferences(db, match, key);
  db.execute('DELETE FROM pages WHERE $match', key);
  if ((root ?? '').isEmpty) _clearExtendedChannelPage(db, channel);
}

void _clearExtendedChannelPage(Database db, String channel) {
  if (!_hasExtendedChannelPages(db)) return;
  db.execute('DELETE FROM extended_channel_pages WHERE channel_id = ?', [
    channel,
  ]);
}

bool _deleteEventReferences(Database db, String match, List<Object?> key) {
  final removed = db.select(
    'DELETE FROM page_events WHERE $match RETURNING event_id',
    key,
  );
  if (removed.isEmpty) return false;
  final deleteEvent = db.prepare('''
    DELETE FROM events WHERE id = ?
    AND NOT EXISTS (SELECT 1 FROM page_events WHERE event_id = events.id)
  ''');
  try {
    for (final row in removed) {
      deleteEvent.execute([row['event_id']]);
    }
  } finally {
    deleteEvent.close();
  }
  return true;
}

void _deleteDatabase(String path) {
  FileSystemException? failure;
  for (final suffix in ['-wal', '-shm', '-journal']) {
    try {
      _deleteIfPresent('$path$suffix');
    } on FileSystemException catch (error) {
      failure ??= error;
    }
  }
  // Keep the database in place if any sidecar could still replay its pages.
  if (failure != null) throw failure;
  _deleteIfPresent(path);
}

void _deleteIfPresent(String path) {
  try {
    File(path).deleteSync();
  } on FileSystemException catch (error) {
    if (error.osError?.errorCode != _noSuchFile) rethrow;
  }
}

Future<bool> _sweepOnWorker(
  String directoryPath,
  Set<String>? retained,
  String? removedScope,
) => Isolate.run(() {
  final directory = Directory(directoryPath);
  final List<FileSystemEntity> entries;
  try {
    entries = directory.listSync(followLinks: false);
  } on FileSystemException catch (error) {
    if (error.osError?.errorCode == _noSuchFile) return false;
    rethrow;
  }
  final filename = RegExp(
    r'^([a-f0-9]{64})-v([0-9]+)\.sqlite(?:-wal|-shm|-journal)?$',
  );
  var obsolete = false;
  final discarded = <String>{};
  for (final entry in entries.whereType<File>()) {
    final match = filename.firstMatch(p.basename(entry.path));
    if (match == null) continue;
    final scope = match[1]!;
    final oldFormat = int.parse(match[2]!) != _version;
    if (scope == removedScope ||
        (retained != null && (!retained.contains(scope) || oldFormat))) {
      discarded.add(p.join(directoryPath, '$scope-v${match[2]}.sqlite'));
      obsolete |= oldFormat;
    }
  }
  FileSystemException? failure;
  for (final path in discarded) {
    try {
      _deleteDatabase(path);
    } on FileSystemException catch (error) {
      failure ??= error;
    }
  }
  if (failure != null) throw failure;
  return obsolete;
});
