import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clock/clock.dart';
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
/// which this client never parses, and the one-time flags.
@immutable
class SavedActivity {
  SavedActivity({
    required Iterable<ActivityRow> rows,
    required String marker,
    ActivityTotals? totals,
    bool mutesMoved = false,
    bool carried = false,
    bool healed = false,
  }) : this.keyed(
         {for (final row in rows) row.key: row},
         marker: marker,
         totals: totals,
         mutesMoved: mutesMoved,
         carried: carried,
         healed: healed,
       );

  /// Holds [byKey] itself rather than a copy; nothing changes it after.
  const SavedActivity.keyed(
    this.byKey, {
    required String this.marker,
    this.totals,
    this.mutesMoved = false,
    this.carried = false,
    this.healed = false,
  });

  /// The one-time flags with no list: kept when the list goes (a [clear],
  /// or a store that hasn't read one yet), as forgetting them would run
  /// the carryover or the heal again.
  const SavedActivity.flags({
    this.mutesMoved = false,
    required this.carried,
    required this.healed,
  }) : byKey = const {},
       marker = null,
       totals = null;

  /// Rows by [ActivityRow.key].
  final Map<String, ActivityRow> byKey;

  /// Null for [SavedActivity.flags]: no list to read `since`.
  final String? marker;
  final ActivityTotals? totals;

  /// Mutes went to the relay as `set_state`, the carryover's first step.
  final bool mutesMoved;

  /// The one-time carryover from NIP-RS has settled on this installation.
  final bool carried;

  /// The one-time heal has a known outcome for every mark it sent.
  final bool healed;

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
  /// Names the record, so a settled carryover is known across the stores one
  /// process builds over it.
  String get scope;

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

/// The most a saved list's database may take, in 4 KiB pages (12 MiB). A
/// write keeps at most a quarter past [maxActivitySavedRows], plus one
/// slice of inserts: about 1,940 pages with 64-character ids, and 2,150
/// with the 128-character channel ids a row may carry. A write sqlite still
/// refuses (rows far larger than the relay sends, or a full disk) leaves
/// the list the database last committed.
const maxActivitySavedPages = 3072;

/// How long saves wait after sqlite refused a write as full.
const _refusedCooldown = Duration(minutes: 10);

/// The database layout. A database of any other version reads as no saved
/// list and is replaced by the next whole save.
const _schemaVersion = 3;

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
/// a [clear]). A load reads the most recent [maxRows] rows and writes
/// nothing; the other isolate hands them back as a few JSON slices sqlite
/// builds, and the rows are built here a slice at a time. While the file's
/// place isn't known in time, each load reads as no saved list and each
/// save is skipped; later ones still use it once it is.
class SqliteActivityStorage implements ActivityStorage {
  SqliteActivityStorage(
    Future<File?> file, {
    this.scope = '',
    this.maxRows = maxActivitySavedRows,
    this.maxPages = maxActivitySavedPages,
    @visibleForTesting this.openTimeout = const Duration(seconds: 3),
    @visibleForTesting this.loadSlice = 250,
  }) : _place = file.catchError((Object error) {
         debugPrint('buzz_v1 activity storage has no file: $error');
         return null;
       });

  final Future<File?> _place;

  /// The record's [activityStorageKey].
  @override
  final String scope;

  /// How long each operation waits for the caches directory.
  final Duration openTimeout;

  /// Never waits long: a caches directory slow to answer skips this
  /// operation, and the next one waits again.
  Future<File?> get _file => _place.timeout(openTimeout, onTimeout: () => null);

  final int maxRows;
  final int maxPages;

  /// How many rows a load builds before it lets the UI isolate run again.
  final int loadSlice;

  Future<void> _ops = Future.value();
  bool _closed = false;

  /// Operations on each database, across every storage that opens it, so a
  /// store closing as the next one for the same list opens can't write,
  /// or delete, under it.
  static final _byPath = <String, Future<void>>{};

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

  /// Whether the database may hold rows past the bound that the last load
  /// left out. The list never held them, so a removal it reads can't reach
  /// them; the next write trims them first, leaving the database what the
  /// list holds.
  bool _trimDue = false;

  /// Set when sqlite refused a write as full: the database keeps the list
  /// and marker it last committed, which still read as one consistent list,
  /// and saves are skipped until [_refusedCooldown] has passed, or a [clear].
  /// The storage lasts as long as the store, across reconnects and resumes,
  /// so the first save after the cooldown tries again, as after a disk that
  /// was briefly full: a whole save, since the refused write left the
  /// database out of step, and bounded by the sliced insert. A disk that is
  /// still full refuses it once per cooldown.
  DateTime? _refusedUntil;

  bool get _refused {
    final until = _refusedUntil;
    if (until == null) return false;
    if (clock.now().isBefore(until)) return true;
    _refusedUntil = null;
    return false;
  }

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

  /// Runs [op] on the database's path once every operation any storage
  /// asked of that database before it has run, or gives [none] when there
  /// is no file.
  Future<T> _onFile<T>(T none, Future<T> Function(String path) op) async {
    final file = await _file;
    if (file == null) return none;
    final path = file.path;
    final result = (_byPath[path] ?? Future.value()).then((_) => op(path));
    final done = result.then<void>((_) {}, onError: (Object _) {});
    _byPath[path] = done;
    unawaited(
      done.then((_) {
        if (identical(_byPath[path], done)) _byPath.remove(path);
      }),
    );
    return result;
  }

  @override
  Future<SavedActivity?> load() => _then(
    () => _onFile(null, (path) async {
      if (_closed) return null;
      final raw = await _loadOffIsolate(path, (
        maxRows: maxRows,
        slice: loadSlice,
      ));
      final saved = raw == null ? null : await _build(path, raw);
      _inSync = saved != null;
      _trimDue = saved != null;
      return _closed ? null : saved;
    }),
  ).catchError((Object _) => null);

  /// The list [raw] holds, its rows built one slice at a time with a turn
  /// of the event loop between slices, so a long list never holds the UI
  /// isolate for its whole length. A row this client never wrote reads as
  /// no saved list and deletes the database, so the next start reads page
  /// one.
  Future<SavedActivity?> _build(String path, _RawList raw) async {
    final rows = <String, ActivityRow>{};
    try {
      for (final (index, slice) in raw.slices.indexed) {
        if (index > 0) await Future<void>.delayed(Duration.zero);
        // Closed meanwhile: the rows would go nowhere.
        if (_closed) return null;
        for (final value in _decodeSlice(slice)) {
          final row = _rowFrom(value);
          rows[row.key] = row;
        }
      }
      final marker = raw.marker;
      if (marker == null) {
        return SavedActivity.flags(
          mutesMoved: raw.mutesMoved,
          carried: raw.carried,
          healed: raw.healed,
        );
      }
      return SavedActivity.keyed(
        rows,
        marker: marker,
        totals: _totalsFrom(raw.totals),
        mutesMoved: raw.mutesMoved,
        carried: raw.carried,
        healed: raw.healed,
      );
    } on FormatException {
      await _discard(path);
      return null;
    }
  }

  @override
  void save(SavedActivity saved, {ActivityChanges? changes}) {
    if (_refused) return;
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
        if (generation == _generation && !_refused) await _writeLatest();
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
    _refusedUntil = null;
    unawaited(
      // Runs even once closed: forgetting the list must outlast the store.
      _then(() => _onFile(null, _discard)).catchError((Object _) {}),
    );
  }

  @override
  void close() => _closed = true;

  Future<void> _write(
    SavedActivity saved,
    ActivityChanges? changes,
  ) => _onFile(null, (path) async {
    if (_closed) return;
    final generation = _generation;
    final limits = (maxRows: maxRows, maxPages: maxPages);
    var written = _Written.needsWhole;
    if (changes != null) {
      final merge = (changes: changes, list: _listOf(saved), trim: _trimDue);
      written = await _mergeOffIsolate(path, merge, limits);
    }
    if (written == _Written.needsWhole && !_closed) {
      final (:result, :created) = await _replaceOffIsolate(path, saved, limits);
      written = result;
      // Closed meanwhile, as when the person or relay changes: a list
      // this write created, perhaps after cleanup swept the old one, is
      // removed. A store opened since for the same list waits for this.
      if (_closed && created) await _discard(path);
    }
    // A write that a clear overtook leaves the storage as the clear did.
    if (generation != _generation) return;
    if (written == _Written.refused) {
      debugPrint('buzz_v1 activity storage is full; saving waits');
      _refusedUntil = clock.now().add(_refusedCooldown);
    }
    _inSync = written == _Written.done;
    if (_inSync) _trimDue = false;
  });
}

/// What a write did: [needsWhole] when the database held no list to merge
/// into, or was unreadable and was deleted; [dropped] when a whole write
/// found it unreadable that way; [refused] when sqlite refused it as full,
/// leaving what the database last committed.
enum _Written { done, needsWhole, dropped, refused }

typedef _Limits = ({int maxRows, int maxPages});

/// A load's bound and how many rows each JSON slice holds.
typedef _LoadLimits = ({int maxRows, int slice});

/// A saved list as the other isolate reads it: its rows as JSON slices,
/// each an array of row arrays in [_rowColumns] order.
typedef _RawList = ({
  String? marker,
  String? totals,
  bool mutesMoved,
  bool carried,
  bool healed,
  List<String> slices,
});

/// The list row: the marker, totals and one-time flags.
typedef _ListRow = ({
  String? marker,
  ActivityTotals? totals,
  bool mutesMoved,
  bool carried,
  bool healed,
});

_ListRow _listOf(SavedActivity saved) => (
  marker: saved.marker,
  totals: saved.totals,
  mutesMoved: saved.mutesMoved,
  carried: saved.carried,
  healed: saved.healed,
);

/// A save's changes, with the marker and totals they bring, and whether
/// the rows past the bound a load left out are trimmed first.
typedef _Merge = ({ActivityChanges changes, _ListRow list, bool trim});

// Top level, so the closure sent to the other isolate holds only its
// arguments: one made inside a [SqliteActivityStorage] method would carry
// the storage, whose futures can't be sent. Results come back without a
// copy, as `Isolate.run` hands them over when its isolate exits.

Future<_RawList?> _loadOffIsolate(String path, _LoadLimits limits) =>
    runBuzzV1OffIsolate(() => _loadDatabase(path, limits));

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
/// statement fails busy, at most: never past what's left of
/// [debugActivityBusyLimit].
@visibleForTesting
var debugActivityBusyTimeout = const Duration(seconds: 5);

/// How long an operation keeps trying again, all told, while another
/// connection holds the list's lock (one store closing as the next opens).
/// sqlite's own busy wait doesn't cover every statement on every platform.
@visibleForTesting
var debugActivityBusyLimit = const Duration(seconds: 5);
const _busyPause = Duration(milliseconds: 20);

/// The database's outcomes besides [work]'s own: none at [missing], an
/// unreadable one deleted, and a write refused as full.
typedef _Outcomes<T> = ({T missing, T dropped, T refused});

/// Runs [work] on the database at [path], or gives the [_Outcomes]: missing
/// when there is none; dropped, deleting it, when it's unreadable; refused,
/// keeping what it last committed, when a write would pass [maxPages] or
/// the disk is full. Another connection's lock is waited out, for up to
/// [debugActivityBusyLimit] all told, rather than failing the operation:
/// each try is rolled back whole, so trying again repeats nothing.
T _withDatabase<T>(
  String path,
  _Outcomes<T> outcomes, {
  required T Function(Database db) work,
  int maxPages = maxActivitySavedPages,
  bool create = false,
}) {
  final waited = Stopwatch()..start();
  while (true) {
    final left = debugActivityBusyLimit - waited.elapsed;
    final wait = left < debugActivityBusyTimeout
        ? left
        : debugActivityBusyTimeout;
    try {
      return _withDatabaseOnce(
        path,
        outcomes,
        work: work,
        maxPages: maxPages,
        create: create,
        busyWait: wait.isNegative ? Duration.zero : wait,
      );
    } on SqliteException catch (error) {
      final busy = error.resultCode == SqlError.SQLITE_BUSY;
      if (!busy || waited.elapsed >= debugActivityBusyLimit) rethrow;
      sleep(_busyPause);
    }
  }
}

T _withDatabaseOnce<T>(
  String path,
  _Outcomes<T> outcomes, {
  required T Function(Database db) work,
  required int maxPages,
  required bool create,
  required Duration busyWait,
}) {
  if (!create && !File(path).existsSync()) return outcomes.missing;
  Database? db;
  try {
    if (create) File(path).parent.createSync(recursive: true);
    db = sqlite3.open(path);
    db.execute('PRAGMA busy_timeout = ${busyWait.inMilliseconds}');
    db.execute('PRAGMA max_page_count = $maxPages');
    return work(db);
  } on SqliteException catch (error) {
    _rollBack(db);
    if (error.resultCode == SqlError.SQLITE_FULL) return outcomes.refused;
    if (!_drops(error)) rethrow;
    db?.close();
    db = null;
    _discardSync(path);
    return outcomes.dropped;
  } on FormatException {
    db?.close();
    db = null;
    _discardSync(path);
    return outcomes.dropped;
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
}.contains(error.resultCode);

/// The database holds a list of this layout: a schema version and its
/// marker row.
bool _holdsList(Database db, {bool withMarker = false}) =>
    db.userVersion == _schemaVersion &&
    db
        .select(
          withMarker
              ? 'SELECT 1 FROM list WHERE marker IS NOT NULL'
              : 'SELECT 1 FROM list',
        )
        .isNotEmpty;

/// The saved list, newest rows first up to the bound, or null. Reads only:
/// rows past the bound stay until a write trims them, so a load never
/// fails on a write and never throws away what it read.
_RawList? _loadDatabase(String path, _LoadLimits limits) => _withDatabase(
  path,
  (missing: null, dropped: null, refused: null),
  work: (db) {
    if (!_holdsList(db)) return null;
    final [list] = db.select(
      'SELECT marker, totals, mutes_moved, carried, healed FROM list',
    );
    final slices = db.select(_slicesQuery, [limits.slice, limits.maxRows]);
    return (
      marker: list['marker'] as String?,
      totals: list['totals'] as String?,
      mutesMoved: list['mutes_moved'] == 1,
      carried: list['carried'] == 1,
      healed: list['healed'] == 1,
      slices: [for (final slice in slices) slice['slice'] as String],
    );
  },
);

/// One order for every query that keeps the newest rows, ties broken by
/// key, so a load and a trim keep the same ones. The rows_newest index
/// holds rows in this order.
const _newestFirst = 'ORDER BY at DESC, key';

/// The newest rows up to a bound, as JSON slices of a given number of
/// rows: a handful of strings rather than an object per field, so the
/// other isolate, which shares the UI isolate's heap, allocates little.
const _slicesQuery =
    'SELECT json_group_array(json_array($_rowColumns)) AS slice FROM '
    '(SELECT *, (row_number() OVER ($_newestFirst) - 1) / ? AS n '
    'FROM rows $_newestFirst LIMIT ?) '
    'GROUP BY n ORDER BY n';

/// The rows a save keeps before it trims: the bound and a quarter more. A
/// row past the bound stays while the list still holds it, so removing a
/// newer one later doesn't leave the database a row short of the list;
/// past this, the newest [maxRows] are kept.
int _keptRows(int maxRows) => maxRows + (maxRows + 3) ~/ 4;

/// Rows inserted between checks against [_keptRows], so a write never
/// holds more than one slice past it, whatever it saves.
const _insertSlice = 500;

void _trimOverflow(Database db, int maxRows) {
  final [count] = db.select('SELECT count(*) AS n FROM rows');
  if ((count['n'] as int) > _keptRows(maxRows)) _trim(db, maxRows);
}

/// Keeps the newest [maxRows] rows, the ones a load reads.
void _trim(Database db, int maxRows) => db.execute(
  'DELETE FROM rows WHERE key IN '
  '(SELECT key FROM rows $_newestFirst LIMIT -1 OFFSET ?)',
  [maxRows],
);

/// [merge] written into the database at [path]: only the rows it changed,
/// and the marker and totals, in one transaction.
_Written _mergeDatabase(String path, _Merge merge, _Limits limits) =>
    _withDatabase(
      path,
      // An unreadable database is rewritten whole at once.
      (
        missing: _Written.needsWhole,
        dropped: _Written.needsWhole,
        refused: _Written.refused,
      ),
      maxPages: limits.maxPages,
      work: (db) {
        // Flags alone hold no rows to merge into.
        if (!_holdsList(db, withMarker: true)) return _Written.needsWhole;
        db.execute('BEGIN');
        if (merge.trim) _trim(db, limits.maxRows);
        _deleteRows(db, merge.changes.removed);
        _insertRows(db, merge.changes.upserts, limits.maxRows);
        _setList(db, merge.list);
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
    (
      missing: _Written.needsWhole,
      dropped: _Written.dropped,
      refused: _Written.refused,
    ),
    maxPages: limits.maxPages,
    create: true,
    work: (db) {
      db.execute('BEGIN');
      _createSchema(db);
      db.execute('DELETE FROM rows');
      _insertRows(db, saved.rows, limits.maxRows);
      _setList(db, _listOf(saved));
      db.execute('COMMIT');
      return _Written.done;
    },
  );
  return (result: result, created: !existed);
}

/// The database at [path] has this layout, or is empty and can take it.
bool _layoutCurrent(String path) => _withDatabase(path, (
  missing: true,
  dropped: true,
  refused: true,
), work: (db) => db.userVersion == _schemaVersion || db.userVersion == 0);

void _createSchema(Database db) {
  db.execute('''
    CREATE TABLE IF NOT EXISTS list (
      id INTEGER PRIMARY KEY CHECK (id = 0),
      marker TEXT,
      totals TEXT,
      mutes_moved INTEGER NOT NULL DEFAULT 0,
      carried INTEGER NOT NULL DEFAULT 0,
      healed INTEGER NOT NULL DEFAULT 0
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
    CREATE INDEX IF NOT EXISTS rows_newest ON rows (at DESC, key);
  ''');
  db.userVersion = _schemaVersion;
}

void _setList(Database db, _ListRow list) => db.execute(
  'INSERT OR REPLACE INTO list '
  '(id, marker, totals, mutes_moved, carried, healed) '
  'VALUES (0, ?, ?, ?, ?, ?)',
  [
    list.marker,
    if (list.totals case final totals?) jsonEncode(totals.toWire()) else null,
    list.mutesMoved ? 1 : 0,
    list.carried ? 1 : 0,
    list.healed ? 1 : 0,
  ],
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

/// Inserts [rows] [_insertSlice] at a time, trimming after each slice, so
/// the database stays inside its page bound however long the list it
/// saves: a held list has no bound of its own.
void _insertRows(Database db, Iterable<ActivityRow> rows, int maxRows) {
  final statement = db.prepare(
    'INSERT OR REPLACE INTO rows (key, $_rowColumns) '
    'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
  );
  try {
    var inSlice = 0;
    for (final row in rows) {
      statement.execute(_columnsOf(row));
      if (++inSlice < _insertSlice) continue;
      inSlice = 0;
      _trimOverflow(db, maxRows);
    }
  } finally {
    statement.close();
  }
  _trimOverflow(db, maxRows);
}

List<Object?> _columnsOf(ActivityRow row) {
  final preview = row.preview;
  return [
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
  ];
}

/// One JSON slice a load read, as its row arrays.
List<Object?> _decodeSlice(String slice) {
  final decoded = jsonDecode(slice);
  if (decoded is List<Object?>) return decoded;
  throw const FormatException('Saved activity rows are unreadable');
}

/// A saved row read back from its array in [_rowColumns] order. Throws
/// [FormatException] for one this client never wrote, so the database is
/// dropped and the next start reads page one.
ActivityRow _rowFrom(Object? raw) {
  try {
    final [
      kindName,
      id,
      channelId,
      at,
      unread,
      muted,
      previewId,
      previewPubkey,
      previewCreatedAt,
    ] = raw! as List<Object?>;
    final kind = ActivityRowKind.values.byName(kindName! as String);
    return ActivityRow(
      kind: kind,
      id: id! as String,
      channelId: channelId! as String,
      rootId: kind == ActivityRowKind.thread ? id as String : null,
      at: at! as int,
      preview: previewId == null
          ? null
          : ActivityPreview(
              id: previewId as String,
              pubkey: previewPubkey! as String,
              createdAt: previewCreatedAt! as int,
            ),
      unread: unread == 1,
      muted: muted == 1,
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
