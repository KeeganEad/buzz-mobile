import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../../theme/community_theme_preference.dart'
    show normalizeCommunityRelayUrl;
import '../relay_provider.dart' show RelayConfig;
import 'activity_api.dart';
import 'activity_client.dart' show runBuzzV1OffIsolate;
import 'activity_store.dart' show activityFillPages;

/// One community's list and marker as saved: rows without preview text,
/// which this client never parses.
@immutable
class SavedActivity {
  SavedActivity({
    required Iterable<ActivityRow> rows,
    required String marker,
    ActivityTotals? totals,
  }) : this.keyed(
         {for (final row in rows) row.key: row},
         marker: marker,
         totals: totals,
       );

  /// Holds [byKey] itself rather than a copy; nothing changes it after.
  const SavedActivity.keyed(this.byKey, {required this.marker, this.totals});

  /// Rows by [ActivityRow.key].
  final Map<String, ActivityRow> byKey;
  final String marker;
  final ActivityTotals? totals;

  Iterable<ActivityRow> get rows => byKey.values;
}

/// What one `since` read changed: rows added or replaced, and keys removed,
/// including the threads of a removed conversation.
@immutable
class ActivityChanges {
  const ActivityChanges({this.upserts = const [], this.removed = const []});

  static const none = ActivityChanges();

  final List<ActivityRow> upserts;
  final List<String> removed;
}

/// Where one community's list and marker survive restarts.
abstract interface class ActivityStorage {
  /// The saved list, or null when there is none or it is unusable.
  Future<SavedActivity?> load();

  /// Replaces the saved list with [saved]. [changes] says what changed
  /// since the previous save, so only those rows are written; without it
  /// the whole list is. Saves run in call order, after any [load] or
  /// [clear] asked before them; ones still waiting when a newer one arrives
  /// are folded into it.
  void save(SavedActivity saved, {ActivityChanges? changes});

  /// Deletes the saved list, after every save asked before it.
  void clear();

  /// Stops every later load and save, as when the person or relay changes.
  /// A [clear] still runs.
  void close();
}

/// The most rows a load keeps: a full first-page fill. A longer list keeps
/// its most recent rows; the ones left out come back when they change or
/// the next fill reads them.
const maxActivitySavedRows = activityFillPages * activityPageLimit;

/// The most a saved list's database may take, in 4 KiB pages (8 MiB). A
/// write that would pass it drops the saved list, and the next start reads
/// page one.
const maxActivitySavedPages = 2048;

/// The database layout. A database of any other version reads as no saved
/// list and is replaced by the next whole save.
const _schemaVersion = 1;

/// The saved list's key: one per person per relay, as the relay keeps one
/// list per person. `wss://` folds to `https://` as in [RelayConfig.baseUrl],
/// so a community stored either way has one key.
String activityStorageKey(String pubkey, String relayUrl) {
  final relay = normalizeCommunityRelayUrl(
    RelayConfig(baseUrl: normalizeCommunityRelayUrl(relayUrl)).baseUrl,
  );
  return '$_keyPrefix:${pubkey.toLowerCase()}:${Uri.encodeComponent(relay)}';
}

const _keyPrefix = 'buzz.activity.v2';

/// The directory under the caches root that holds every saved list.
Directory activityStorageDirectory(Directory root) =>
    Directory(p.join(root.path, 'buzz-v1-activity'));

/// The database [key]'s list is saved in under [root], named by a
/// fixed-length digest of the key, as `HomeFeedSnapshotStorage.key` is: a
/// long relay address would otherwise push the name past the 255 bytes a
/// file name may take.
File activityStorageFile(Directory root, String key) => File(
  p.join(
    activityStorageDirectory(root).path,
    '${sha256.convert(utf8.encode(key))}.sqlite',
  ),
);

/// Deletes every saved list whose key isn't in [retained]: those of
/// communities removed and accounts signed out. A file that can't be deleted
/// is logged and left for the next sweep, so cleanup never interrupts the
/// rest of sign-out.
Future<void> removeOrphanActivityLists(
  Directory root,
  Set<String> retained,
) async {
  final directory = activityStorageDirectory(root);
  final keep = {
    for (final key in retained) activityStorageFile(root, key).path,
  };
  // A kept list's database, or its rollback journal beside it.
  bool kept(String path) => keep.any(path.startsWith);
  try {
    if (!await directory.exists()) return;
    await for (final entry in directory.list(followLinks: false)) {
      if (kept(entry.path)) continue;
      try {
        await entry.delete(recursive: true);
      } on FileSystemException catch (error) {
        debugPrint('buzz_v1 activity cleanup failed: $error');
      }
    }
  } on FileSystemException catch (error) {
    debugPrint('buzz_v1 activity cleanup failed: $error');
  }
}

/// A saved list in a sqlite database of its own, opened off the UI isolate
/// for each operation as `SavedMessageStore` does. A save with
/// [ActivityChanges] writes only those rows and the marker, so it costs
/// what the read changed, not the list's length; only those rows cross to
/// the other isolate. The whole list crosses only when the database doesn't
/// hold the previous save (the first save, after a fill, a failed write or
/// a [clear]). A load reads the most recent [maxRows] rows straight from
/// typed columns, with no JSON to decode, and drops any beyond them there.
/// While the file's place isn't known in time, each load reads as no saved
/// list and each save is skipped; later ones still use it once it is.
class SqliteActivityStorage implements ActivityStorage {
  SqliteActivityStorage(
    Future<File?> file, {
    this.maxRows = maxActivitySavedRows,
    this.maxPages = maxActivitySavedPages,
    @visibleForTesting this.openTimeout = const Duration(seconds: 3),
  }) : _place = file.catchError((Object error) {
         debugPrint('buzz_v1 activity storage has no file: $error');
         return null;
       });

  final Future<File?> _place;

  /// How long each operation waits for the caches directory.
  final Duration openTimeout;

  /// Never waits long: a caches directory slow to answer skips this
  /// operation, and the next one waits again.
  Future<File?> get _file => _place.timeout(openTimeout, onTimeout: () => null);

  final int maxRows;
  final int maxPages;
  Future<void> _ops = Future.value();
  bool _closed = false;

  /// The newest list asked to be saved and what changed since the last
  /// write, until the next write takes them. Saves asked while one waits
  /// fold into it.
  SavedActivity? _latest;
  bool _whole = false;
  final _upserts = <String, ActivityRow>{};
  final _removed = <String>{};

  /// Bumped by [clear]: a write queued before it writes nothing, so a save
  /// asked after it can't be written and then deleted.
  int _generation = 0;

  /// Whether the database holds the list as of the last load or write, so
  /// the next write may hold only what changed.
  bool _inSync = false;

  /// Completes once every operation asked so far has run.
  @visibleForTesting
  Future<void> get idle => _ops;

  Future<T> _then<T>(Future<T> Function() op) {
    final result = _ops.then((_) => op());
    _ops = result.then(
      (_) {},
      onError: (Object error) {
        debugPrint('buzz_v1 activity storage failed: $error');
      },
    );
    return result;
  }

  @override
  Future<SavedActivity?> load() => _then(() async {
    final file = await _file;
    if (file == null || _closed) return null;
    final saved = await _loadOffIsolate(file.path, maxRows);
    _inSync = saved != null;
    return _closed ? null : saved;
  }).catchError((Object _) => null);

  @override
  void save(SavedActivity saved, {ActivityChanges? changes}) {
    _latest = saved;
    if (changes == null) {
      _whole = true;
      _upserts.clear();
      _removed.clear();
    } else if (!_whole) {
      for (final row in changes.upserts) {
        _removed.remove(row.key);
        _upserts[row.key] = row;
      }
      for (final key in changes.removed) {
        _upserts.remove(key);
        _removed.add(key);
      }
    }
    final generation = _generation;
    unawaited(
      // A write that finds nothing left was folded into an earlier one.
      _then(() async {
        if (generation == _generation) await _writeLatest();
      }).catchError((Object _) {}),
    );
  }

  Future<void> _writeLatest() async {
    final saved = _latest;
    if (saved == null) return;
    final changes = _whole || !_inSync
        ? null
        : ActivityChanges(
            upserts: List.of(_upserts.values),
            removed: List.of(_removed),
          );
    _latest = null;
    _whole = false;
    _upserts.clear();
    _removed.clear();
    // Until this write lands, the database holds no known list.
    _inSync = false;
    await _write(saved, changes);
  }

  @override
  void clear() {
    _generation++;
    _latest = null;
    _whole = false;
    _upserts.clear();
    _removed.clear();
    _inSync = false;
    unawaited(
      // Runs even once closed: forgetting the list must outlast the store.
      _then(() async {
        final file = await _file;
        if (file != null) await _discard(file.path);
      }).catchError((Object _) {}),
    );
  }

  @override
  void close() => _closed = true;

  Future<void> _write(SavedActivity saved, ActivityChanges? changes) async {
    final file = await _file;
    if (file == null || _closed) return;
    final limits = (maxRows: maxRows, maxPages: maxPages);
    var written = _Written.needsWhole;
    if (changes != null) {
      final merge = (
        changes: changes,
        marker: saved.marker,
        totals: saved.totals,
      );
      written = await _mergeOffIsolate(file.path, merge, limits);
    }
    if (written == _Written.needsWhole && !_closed) {
      final (:result, :created) = await _replaceOffIsolate(
        file.path,
        saved,
        limits,
      );
      written = result;
      // Closed meanwhile, as when the person or relay changes: a list this
      // write created, perhaps after cleanup swept the old one, is removed.
      if (_closed && created) await _discard(file.path);
    }
    _inSync = written == _Written.done;
  }
}

/// What a write did: [needsWhole] when the database held no list to merge
/// into, or was unreadable or full and was deleted; [dropped] when a whole
/// write was deleted that way.
enum _Written { done, needsWhole, dropped }

typedef _Limits = ({int maxRows, int maxPages});

/// A save's changes, with the marker and totals they bring.
typedef _Merge = ({
  ActivityChanges changes,
  String marker,
  ActivityTotals? totals,
});

// Top level, so the closure sent to the other isolate holds only its
// arguments: one made inside a [SqliteActivityStorage] method would carry
// the storage, whose futures can't be sent. Results come back without a
// copy, as `Isolate.run` hands them over when its isolate exits.

Future<SavedActivity?> _loadOffIsolate(String path, int maxRows) =>
    runBuzzV1OffIsolate(() => _loadDatabase(path, maxRows));

Future<_Written> _mergeOffIsolate(String path, _Merge merge, _Limits limits) =>
    runBuzzV1OffIsolate(() => _mergeDatabase(path, merge, limits));

Future<({_Written result, bool created})> _replaceOffIsolate(
  String path,
  SavedActivity saved,
  _Limits limits,
) => runBuzzV1OffIsolate(() => _replaceDatabase(path, saved, limits));

/// Deletes the database at [path] and its rollback journal.
Future<void> _discard(String path) async {
  for (final name in [path, '$path-journal']) {
    try {
      final file = File(name);
      if (await file.exists()) await file.delete();
    } on FileSystemException catch (error) {
      debugPrint('buzz_v1 activity storage discard failed: $error');
    }
  }
}

void _discardSync(String path) {
  for (final name in [path, '$path-journal']) {
    try {
      final file = File(name);
      if (file.existsSync()) file.deleteSync();
    } on FileSystemException catch (error) {
      debugPrint('buzz_v1 activity storage discard failed: $error');
    }
  }
}

const _rowColumns =
    'kind, id, channel_id, at, unread, muted, '
    'preview_id, preview_pubkey, preview_created_at';

/// How long sqlite itself waits on another connection's lock before a
/// statement fails busy.
@visibleForTesting
var debugActivityBusyTimeout = const Duration(seconds: 5);

/// How long an operation keeps trying again, all told, while another
/// connection holds the list's lock (one store closing as the next opens).
/// sqlite's own busy wait doesn't cover every statement on every platform.
const _busyLimit = Duration(seconds: 5);
const _busyPause = Duration(milliseconds: 20);

/// Runs [work] on the database at [path], or returns [missing] when there
/// is none. An unreadable database, or one that would pass [maxPages], is
/// deleted and gives [dropped]. Another connection's lock is waited out,
/// for up to [_busyLimit], rather than failing the operation: each try is
/// rolled back whole, so trying again repeats nothing.
T _withDatabase<T>(
  String path, {
  required T missing,
  required T dropped,
  required T Function(Database db) work,
  int maxPages = maxActivitySavedPages,
  bool create = false,
}) {
  final waited = Stopwatch()..start();
  while (true) {
    try {
      return _withDatabaseOnce(
        path,
        missing: missing,
        dropped: dropped,
        work: work,
        maxPages: maxPages,
        create: create,
      );
    } on SqliteException catch (error) {
      final busy = error.resultCode == SqlError.SQLITE_BUSY;
      if (!busy || waited.elapsed >= _busyLimit) rethrow;
      sleep(_busyPause);
    }
  }
}

T _withDatabaseOnce<T>(
  String path, {
  required T missing,
  required T dropped,
  required T Function(Database db) work,
  required int maxPages,
  required bool create,
}) {
  if (!create && !File(path).existsSync()) return missing;
  Database? db;
  try {
    if (create) File(path).parent.createSync(recursive: true);
    db = sqlite3.open(path);
    db.execute(
      'PRAGMA busy_timeout = ${debugActivityBusyTimeout.inMilliseconds}',
    );
    db.execute('PRAGMA max_page_count = $maxPages');
    return work(db);
  } on SqliteException catch (error) {
    _rollBack(db);
    if (!_drops(error)) rethrow;
    db?.close();
    db = null;
    _discardSync(path);
    return dropped;
  } on FormatException {
    db?.close();
    db = null;
    _discardSync(path);
    return dropped;
  } finally {
    db?.close();
  }
}

/// Ends a transaction a failed statement left open, so the next one on
/// this connection starts clean.
void _rollBack(Database? db) {
  if (db == null || db.autocommit) return;
  try {
    db.execute('ROLLBACK');
  } on SqliteException {
    // Already rolled back by sqlite itself.
  }
}

bool _drops(SqliteException error) => const {
  SqlError.SQLITE_CORRUPT,
  SqlError.SQLITE_NOTADB,
  SqlError.SQLITE_FULL,
}.contains(error.resultCode);

/// The database holds a list of this layout: a schema version and its
/// marker row.
bool _holdsList(Database db) =>
    db.userVersion == _schemaVersion &&
    db.select('SELECT 1 FROM list').isNotEmpty;

/// The saved list, newest rows first up to [maxRows], or null. Rows beyond
/// [maxRows] are deleted here, off the UI isolate.
SavedActivity? _loadDatabase(String path, int maxRows) => _withDatabase(
  path,
  missing: null,
  dropped: null,
  work: (db) {
    if (!_holdsList(db)) return null;
    final [list] = db.select('SELECT marker, totals FROM list');
    final rows = <String, ActivityRow>{};
    final query = db.prepare(
      'SELECT $_rowColumns FROM rows $_newestFirst LIMIT ?',
    );
    try {
      final cursor = query.selectCursor([maxRows]);
      while (cursor.moveNext()) {
        final row = _rowFrom(cursor.current);
        rows[row.key] = row;
      }
    } finally {
      query.close();
    }
    if (rows.length == maxRows) _trim(db, maxRows);
    return SavedActivity.keyed(
      rows,
      marker: list['marker'] as String,
      totals: _totalsFrom(list['totals'] as String?),
    );
  },
);

/// One order for every query that keeps the newest rows, ties broken by
/// key, so a load and its trim keep the same ones.
const _newestFirst = 'ORDER BY at DESC, key';

void _trim(Database db, int maxRows) => db.execute(
  'DELETE FROM rows WHERE key NOT IN '
  '(SELECT key FROM rows $_newestFirst LIMIT ?)',
  [maxRows],
);

/// A save keeps every row the list holds, so the next load trims to the
/// same rows the list shows; only a list grown to twice [maxRows] in one
/// run is trimmed here, so it stays inside the page bound.
void _trimOverflow(Database db, int maxRows) {
  final [count] = db.select('SELECT count(*) AS n FROM rows');
  if ((count['n'] as int) > 2 * maxRows) _trim(db, maxRows);
}

/// [merge] written into the database at [path]: only the rows it changed,
/// and the marker and totals, in one transaction.
_Written _mergeDatabase(String path, _Merge merge, _Limits limits) =>
    _withDatabase(
      path,
      missing: _Written.needsWhole,
      // An unreadable database is rewritten whole at once.
      dropped: _Written.needsWhole,
      maxPages: limits.maxPages,
      work: (db) {
        if (!_holdsList(db)) return _Written.needsWhole;
        db.execute('BEGIN');
        _deleteRows(db, merge.changes.removed);
        _insertRows(db, merge.changes.upserts);
        _trimOverflow(db, limits.maxRows);
        _setList(db, merge.marker, merge.totals);
        db.execute('COMMIT');
        return _Written.done;
      },
    );

/// The database at [path] holding [saved] alone, replacing what it held,
/// and whether this write created it.
({_Written result, bool created}) _replaceDatabase(
  String path,
  SavedActivity saved,
  _Limits limits,
) {
  if (File(path).existsSync() && !_layoutCurrent(path)) _discardSync(path);
  // Checked after any unusable copy is removed: writing over one creates.
  final existed = File(path).existsSync();
  final result = _withDatabase(
    path,
    missing: _Written.needsWhole,
    dropped: _Written.dropped,
    maxPages: limits.maxPages,
    create: true,
    work: (db) {
      db.execute('BEGIN');
      _createSchema(db);
      db.execute('DELETE FROM rows');
      _insertRows(db, saved.rows);
      _trimOverflow(db, limits.maxRows);
      _setList(db, saved.marker, saved.totals);
      db.execute('COMMIT');
      return _Written.done;
    },
  );
  return (result: result, created: !existed);
}

/// The database at [path] has this layout, or is empty and can take it.
bool _layoutCurrent(String path) => _withDatabase(
  path,
  missing: true,
  dropped: true,
  work: (db) => db.userVersion == _schemaVersion || db.userVersion == 0,
);

void _createSchema(Database db) {
  db.execute('''
    CREATE TABLE IF NOT EXISTS list (
      id INTEGER PRIMARY KEY CHECK (id = 0),
      marker TEXT NOT NULL,
      totals TEXT
    );
    CREATE TABLE IF NOT EXISTS rows (
      key TEXT PRIMARY KEY,
      kind TEXT NOT NULL,
      id TEXT NOT NULL,
      channel_id TEXT NOT NULL,
      at INTEGER NOT NULL,
      unread INTEGER NOT NULL,
      muted INTEGER NOT NULL,
      preview_id TEXT,
      preview_pubkey TEXT,
      preview_created_at INTEGER
    ) WITHOUT ROWID;
    CREATE INDEX IF NOT EXISTS rows_at ON rows (at);
  ''');
  db.userVersion = _schemaVersion;
}

void _setList(Database db, String marker, ActivityTotals? totals) => db.execute(
  'INSERT OR REPLACE INTO list (id, marker, totals) VALUES (0, ?, ?)',
  [marker, totals == null ? null : jsonEncode(totals.toWire())],
);

void _deleteRows(Database db, List<String> keys) {
  if (keys.isEmpty) return;
  final statement = db.prepare('DELETE FROM rows WHERE key = ?');
  try {
    for (final key in keys) {
      statement.execute([key]);
    }
  } finally {
    statement.close();
  }
}

void _insertRows(Database db, Iterable<ActivityRow> rows) {
  final statement = db.prepare(
    'INSERT OR REPLACE INTO rows (key, $_rowColumns) '
    'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
  );
  try {
    for (final row in rows) {
      final preview = row.preview;
      statement.execute([
        row.key,
        row.kind.name,
        row.id,
        row.channelId,
        row.at,
        row.unread ? 1 : 0,
        row.muted ? 1 : 0,
        preview?.id,
        preview?.pubkey,
        preview?.createdAt,
      ]);
    }
  } finally {
    statement.close();
  }
}

/// A saved row read back. Throws [FormatException] for one this client
/// never wrote, so the database is dropped and the next start reads page
/// one.
ActivityRow _rowFrom(Row raw) {
  try {
    final kind = ActivityRowKind.values.byName(raw['kind'] as String);
    final id = raw['id'] as String;
    final previewId = raw['preview_id'] as String?;
    return ActivityRow(
      kind: kind,
      id: id,
      channelId: raw['channel_id'] as String,
      rootId: kind == ActivityRowKind.thread ? id : null,
      at: raw['at'] as int,
      preview: previewId == null
          ? null
          : ActivityPreview(
              id: previewId,
              pubkey: raw['preview_pubkey'] as String,
              createdAt: raw['preview_created_at'] as int,
            ),
      unread: raw['unread'] == 1,
      muted: raw['muted'] == 1,
    );
  } on Object {
    throw const FormatException('Saved activity row is unreadable');
  }
}

ActivityTotals? _totalsFrom(String? raw) {
  if (raw == null) return null;
  try {
    final page = parseActivityPage({
      'rows': const [],
      'totals': jsonDecode(raw),
    });
    return page.totals;
  } on Object {
    throw const FormatException('Saved activity totals are unreadable');
  }
}
