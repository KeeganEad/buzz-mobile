import 'dart:async';
import 'dart:collection' show UnmodifiableMapView;
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../theme/community_theme_preference.dart'
    show normalizeCommunityRelayUrl;
import '../relay_provider.dart' show RelayConfig;
import 'activity_api.dart';
import 'activity_backoff.dart';
import 'activity_client.dart';
import 'activity_intent_queue.dart';

/// `empty`: never loaded. `stale`: the last read failed; the rows held are
/// the last good ones.
enum ActivityStatus { empty, loading, ready, stale }

@immutable
class ActivityState {
  const ActivityState({
    required this.status,
    required this.rows,
    required this.totals,
  });

  final ActivityStatus status;

  /// Rows by [ActivityRow.key].
  final Map<String, ActivityRow> rows;
  final ActivityTotals? totals;
}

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
  /// since the previous save, so the file can be updated with only those
  /// rows; without it the whole list is written. Saves run in call order,
  /// after any [load] or [clear] asked before them; ones still waiting when
  /// a newer one arrives are folded into it.
  void save(SavedActivity saved, {ActivityChanges? changes});

  /// Deletes the saved list, after every save asked before it.
  void clear();

  /// Stops every later load and save, as when the person or relay changes:
  /// a save in flight then leaves no file behind. A [clear] still runs.
  void close();
}

/// The most rows a saved list keeps: a full first-page fill. A longer list
/// keeps its most recent rows; the ones left out come back when they change
/// or the next fill reads them.
const maxActivitySavedRows = activityFillPages * activityPageLimit;

/// The most a saved list's file may take. Above it nothing is kept, and the
/// next start reads page one.
const maxActivitySavedBytes = 8 * 1024 * 1024;

const _savedVersion = 1;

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

/// The file [key]'s list is saved in under [root], named by a fixed-length
/// digest of the key, as `HomeFeedSnapshotStorage.key` is: a long relay
/// address would otherwise push the name past the 255 bytes a file name may
/// take.
File activityStorageFile(Directory root, String key) => File(
  p.join(
    activityStorageDirectory(root).path,
    '${sha256.convert(utf8.encode(key))}.json',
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
  // A kept list's file, or a save of it still being written beside it.
  bool kept(String path) =>
      keep.contains(path) || keep.any((file) => path.startsWith('$file.'));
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

/// A saved list in a file, read, encoded and decoded off the UI isolate as
/// `OpenChannelDirectoryStorage` does. Only a path and the rows a read
/// changed cross to the other isolate: a load returns the decoded list, and
/// a save with [ActivityChanges] merges them into the file there. The whole
/// list crosses only when the file doesn't hold the previous save (the
/// first save, after a fill, a failed write or a [clear]). While the file's
/// place isn't known in time, each load reads as no saved list and each
/// save is skipped; later ones still use it once it is.
class FileActivityStorage implements ActivityStorage {
  FileActivityStorage(
    Future<File?> file, {
    this.maxRows = maxActivitySavedRows,
    this.maxBytes = maxActivitySavedBytes,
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
  final int maxBytes;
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

  /// Whether the file holds the list as of the last load or write, so the
  /// next write may merge only what changed.
  bool _inSync = false;

  /// Names each write's temporary file, so two stores for one list (one
  /// closing as the next opens) never write or delete the other's.
  static int _writes = 0;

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
    final (:saved, :discard) = await _readOffIsolate(file.path, maxBytes);
    if (discard) await _discard(file);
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
    // Until this write lands, the file holds no known list.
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
        if (file != null) await _discard(file);
      }).catchError((Object _) {}),
    );
  }

  @override
  void close() => _closed = true;

  Future<void> _write(SavedActivity saved, ActivityChanges? changes) async {
    final file = await _file;
    if (file == null || _closed) return;
    final limits = (maxRows: maxRows, maxBytes: maxBytes);
    var merged = changes == null
        ? null
        : await _mergeOffIsolate(file.path, (
            changes: changes,
            marker: saved.marker,
            totals: saved.totals,
          ), limits);
    // The file no longer holds the previous save: write the whole list.
    merged ??= (bytes: await _encodeOffIsolate(saved, limits));
    final raw = merged.bytes;
    if (_closed) return;
    if (raw == null) {
      // An older, smaller copy no longer describes the list.
      await _discard(file);
      return;
    }
    await file.parent.create(recursive: true);
    // Written beside the file and renamed over it, so a crash mid-write
    // leaves the previous copy rather than a torn one.
    final pending = File('${file.path}.${_writes++}.pending');
    try {
      await pending.writeAsBytes(raw, flush: true);
      if (_closed) return;
      await pending.rename(file.path);
      _inSync = true;
    } finally {
      await _discard(pending);
    }
  }

  Future<void> _discard(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } on FileSystemException catch (error) {
      debugPrint('buzz_v1 activity storage discard failed: $error');
    }
  }
}

typedef _SaveLimits = ({int maxRows, int maxBytes});

/// A save's changes, with the marker and totals they bring.
typedef _SaveChanges = ({
  ActivityChanges changes,
  String marker,
  ActivityTotals? totals,
});

// Top level, so the closure sent to the other isolate holds only its
// arguments: one made inside a [FileActivityStorage] method would carry the
// storage, whose futures can't be sent. Results come back without a copy, as
// `Isolate.run` hands them over when its isolate exits.

/// The list saved at [path], or null; [discard] when the file is too large
/// or unreadable, so the next start reads page one.
Future<({SavedActivity? saved, bool discard})> _readOffIsolate(
  String path,
  int maxBytes,
) => runBuzzV1OffIsolate(() => _readSaved(path, maxBytes));

Future<Uint8List?> _encodeOffIsolate(SavedActivity saved, _SaveLimits limits) =>
    runBuzzV1OffIsolate(() => _encodeSaved(saved, limits));

/// The file at [path] with [save]'s changes merged in, or null when it holds
/// no usable list to merge them into.
Future<({Uint8List? bytes})?> _mergeOffIsolate(
  String path,
  _SaveChanges save,
  _SaveLimits limits,
) => runBuzzV1OffIsolate(() => _mergeSaved(path, save, limits));

({SavedActivity? saved, bool discard}) _readSaved(String path, int maxBytes) {
  final file = File(path);
  try {
    if (!file.existsSync()) return (saved: null, discard: false);
    if (file.lengthSync() > maxBytes) return (saved: null, discard: true);
    final saved = _decodeSaved(file.readAsBytesSync());
    return (saved: saved, discard: saved == null);
  } on FileSystemException catch (error) {
    debugPrint('buzz_v1 activity storage read failed: $error');
    return (saved: null, discard: false);
  }
}

({Uint8List? bytes})? _mergeSaved(
  String path,
  _SaveChanges save,
  _SaveLimits limits,
) {
  final (:saved, discard: _) = _readSaved(path, limits.maxBytes);
  if (saved == null) return null;
  final rows = Map.of(saved.byKey);
  save.changes.removed.forEach(rows.remove);
  for (final row in save.changes.upserts) {
    rows[row.key] = row;
  }
  final merged = SavedActivity.keyed(
    rows,
    marker: save.marker,
    totals: save.totals,
  );
  return (bytes: _encodeSaved(merged, limits));
}

/// The file's UTF-8 JSON, keeping the most recent rows up to the limit, or
/// null when even that exceeds the byte limit.
Uint8List? _encodeSaved(SavedActivity saved, _SaveLimits limits) {
  final (:maxRows, :maxBytes) = limits;
  Iterable<ActivityRow> rows = saved.rows;
  if (rows.length > maxRows) {
    rows = (List.of(
      rows,
    )..sort((a, b) => b.at.compareTo(a.at))).sublist(0, maxRows);
  }
  final bytes = utf8.encode(
    jsonEncode({
      'v': _savedVersion,
      'marker': saved.marker,
      'rows': [for (final row in rows) row.toWire()],
      'totals': saved.totals?.toWire(),
    }),
  );
  return bytes.length > maxBytes ? null : bytes;
}

/// The saved list parsed again exactly as a relay page is, or null when it
/// is from another version or unreadable: the next read is page one.
SavedActivity? _decodeSaved(Uint8List raw) {
  try {
    final json = jsonDecode(utf8.decode(raw));
    if (json is! Map || json['v'] != _savedVersion) return null;
    final page = parseActivityPage({
      'rows': json['rows'],
      'totals': json['totals'],
      'marker': json['marker'],
    });
    final marker = page.marker;
    if (marker == null) return null;
    return SavedActivity(rows: page.rows, marker: marker, totals: page.totals);
  } on Object {
    return null;
  }
}

/// The list read: page one, the page after `before`, or changes `since`.
typedef ActivityRead =
    Future<ActivityPage> Function({String? since, String? before});

/// The first-page fill stops after this many pages; a list this long is
/// still useful, and `since` keeps what it holds current.
const activityFillPages = 20;
const _markerSaveInterval = Duration(days: 1);

/// How long a fill stopped part way may be resumed; an older one starts
/// over from page one.
const _resumeMaxAge = Duration(minutes: 10);

/// The rows, marker and totals as the relay last sent them. Once a read
/// publishes a list its rows never change: the next change copies them, so
/// [ActivityState.rows] and a save may hold them without a copy.
class _ActivityList {
  _ActivityList([ActivityPage? page])
    : rows = {
        for (final row in page?.rows ?? const <ActivityRow>[]) row.key: row,
      },
      totals = page?.totals,
      marker = page?.marker;

  _ActivityList.of(this.rows, {this.totals, this.marker});

  final Map<String, ActivityRow> rows;
  ActivityTotals? totals;
  String? marker;

  static const _conversations = {
    ActivityRowKind.channel,
    ActivityRowKind.dm,
    ActivityRowKind.solo,
  };

  /// The conversation [key] names, or null for a thread's key.
  static String? _conversationId(String key) {
    final [kind, id] = key.split(':');
    return _conversations.any((conversation) => conversation.name == kind)
        ? id
        : null;
  }

  bool _threadOf(ActivityRow row, String conversation) =>
      row.kind == ActivityRowKind.thread && row.channelId == conversation;

  /// A removed conversation takes its threads with it, whether or not its
  /// own row is held. Adds each key it removes to [removed].
  void _drop(String key, Set<String> removed) {
    if (rows.remove(key) != null) removed.add(key);
    final conversation = _conversationId(key);
    if (conversation == null) return;
    rows.removeWhere((key, row) {
      final drop = _threadOf(row, conversation);
      if (drop) removed.add(key);
      return drop;
    });
  }

  /// Removals first: a row the same page lists is the relay's current one.
  /// The exception is a thread in a conversation the page removes and
  /// doesn't list again: the relay's doc says a removed conversation takes
  /// its threads with it. Returns the keys it removed.
  Set<String> apply(ActivityPage page, {bool keepMeta = false}) {
    final removed = <String>{};
    for (final key in page.removed) {
      _drop(key, removed);
    }
    for (final row in page.rows) {
      rows[row.key] = row;
    }
    for (final key in page.removed) {
      if (!rows.containsKey(key)) _drop(key, removed);
    }
    if (!keepMeta) {
      totals = page.totals ?? totals;
      marker = page.marker ?? marker;
    }
    return removed;
  }

  /// Whether removing [key] would drop a held row: its own, or a thread of
  /// the conversation it names.
  bool _holds(String key) {
    if (rows.containsKey(key)) return true;
    final conversation = _conversationId(key);
    return conversation != null &&
        rows.values.any((row) => _threadOf(row, conversation));
  }

  /// The list with a `since` [page] applied, what changed, and whether a
  /// row or total did. A since read repeats rows changed in the 30 seconds
  /// before the marker, so the page is compared with the held rows first:
  /// one that changes nothing shares them, and a change copies them once.
  ({_ActivityList list, ActivityChanges changes, bool changed}) after(
    ActivityPage page,
  ) {
    final totals = page.totals ?? this.totals;
    final marker = page.marker ?? this.marker;
    final totalsChanged = !mapEquals(totals?.toWire(), this.totals?.toWire());
    ({_ActivityList list, ActivityChanges changes, bool changed}) same() => (
      list: _ActivityList.of(rows, totals: totals, marker: marker),
      changes: ActivityChanges.none,
      changed: totalsChanged,
    );
    final mayChange =
        page.rows.any((row) => rows[row.key] != row) ||
        page.removed.any(_holds);
    if (!mayChange) return same();
    final next = _ActivityList.of(Map.of(rows), totals: totals, marker: marker);
    final removed = next.apply(page, keepMeta: true);
    final upserts = [
      for (final row in page.rows)
        if (identical(next.rows[row.key], row) && rows[row.key] != row) row,
    ];
    final gone = [
      for (final key in removed)
        if (rows.containsKey(key) && !next.rows.containsKey(key)) key,
    ];
    // A thread listed again in a conversation the page removes is dropped
    // again: nothing changed after all.
    if (upserts.isEmpty && gone.isEmpty) return same();
    final changes = ActivityChanges(upserts: upserts, removed: gone);
    return (list: next, changes: changes, changed: true);
  }

  /// The list as saved, sharing its rows, or null without a marker: nothing
  /// to read `since`.
  SavedActivity? toSaved() {
    final marker = this.marker;
    if (marker == null) return null;
    return SavedActivity.keyed(rows, marker: marker, totals: totals);
  }
}

/// Thrown in place of a request asked for while the store is paused.
class _Paused implements Exception {
  const _Paused();
}

/// One community's `/buzz/v1` activity list for one person, following
/// block/buzz `docs/buzz-v1-activity.md` "What a client does": page one
/// fills the list, a `since` read keeps it current, and the list and marker
/// survive restarts so a start is a `since` read. The saved copy loads
/// first, off the UI isolate; [loaded] completes once it has. [send] queues
/// read-state marks, which go out once a list read has answered and every
/// one of [gates] is true. While [pause]d, as in the background, it starts
/// no request: reads wait for [unpause], and marks are held until then.
///
/// [onRefused] hears of a list read the relay refused for good (not a
/// timeout, a busy or failing relay, or a malformed answer): the relay may
/// no longer offer this list.
class ActivityStore extends ChangeNotifier {
  ActivityStore({
    required ActivityRead read,
    required ActivityWrite write,
    required ActivityStorage storage,
    Iterable<ValueListenable<bool>> gates = const [],
    VoidCallback? onRefused,
    math.Random? random,
  }) : _read = read,
       _storage = storage,
       _gates = List.of(gates),
       _onRefused = onRefused,
       _random = random ?? math.Random() {
    loaded = _load();
    _queue = ActivityIntentQueue(
      write: (intents) {
        _listsAtSend = _listsApplied;
        return write(intents);
      },
      isOpen: () => !_paused && _answered && _gates.every((gate) => gate.value),
      onRows: _applyEchoed,
      onApplied: () => unawaited(_sync(trigger: false)),
      onRefused: () => _onRefused?.call(),
      retryDelay: _writeRetryDelay,
      relayWait: _relayWait,
    );
    for (final gate in _gates) {
      gate.addListener(_queue.gateChanged);
    }
  }

  final ActivityRead _read;
  final ActivityStorage _storage;
  final List<ValueListenable<bool>> _gates;
  final VoidCallback? _onRefused;
  final math.Random _random;
  late final ActivityIntentQueue _queue;
  _ActivityList _list = _ActivityList();

  /// Loading until the saved copy has loaded: a pending load never shows
  /// as an empty list.
  ActivityStatus _status = ActivityStatus.loading;

  /// Completes once the saved copy has loaded, or proved missing or
  /// unusable. Reads wait for it.
  late final Future<void> loaded;

  /// A fill a transient failure stopped part way: the rows staged so far,
  /// the cursor of the page that failed, where the next read resumes, and
  /// when it stopped.
  ({_ActivityList list, String cursor, int pages, DateTime at})? _resume;
  ActivityState? _state;
  int _failures = 0;
  DateTime? _retryAt;

  /// The end of the latest wait the relay asked for (429 or `Retry-After`),
  /// of a read or a write: its quota is per person, so reads and writes
  /// both wait it out, and no trigger cuts it short.
  DateTime? _askedUntil;

  /// List reads applied, and how many had been when the latest write went
  /// out: a write's echo is older than a list read applied after it left.
  int _listsApplied = 0;
  int _listsAtSend = 0;

  /// Rows a write echoed since the last save: the next save carries them.
  final _echoed = <String>{};
  Timer? _retryTimer;
  Future<void>? _reading;
  bool _again = false;
  bool _closed = false;

  /// A list read has answered since this store was made or last cleared:
  /// the relay has begun tracking unreads, and its rows are no longer only
  /// the saved copy.
  bool _answered = false;

  /// Set by [pause]: no request starts, and a failed read arms no retry.
  bool _paused = false;

  /// A read owed after a write, or a retry, came due while paused.
  bool _readAfterPause = false;

  /// When this run last saved the list; null before its first save.
  DateTime? _savedAt;

  /// Bumped by [clear], so a read begun before it is dropped when it lands.
  int _epoch = 0;

  /// A new value per change, so listeners can compare by identity.
  ActivityState get state => _state ??= ActivityState(
    status: _status,
    rows: UnmodifiableMapView(_list.rows),
    totals: _list.totals,
  );

  /// When the next read may run after a failure, or null when it may run now.
  @visibleForTesting
  DateTime? get retryAt => _retryAt;

  /// A mark from [send] is held, in flight or owed a resend: the relay has
  /// not answered it yet.
  bool get marksPending => _queue.pending;

  /// Queues read-state marks and returns each one's outcome in order, once
  /// known. Held until a list read has answered and every gate is open;
  /// then one request at a time, at most [activityMaxIntents] each. An
  /// unknown outcome is sent again with the same operands before any later
  /// mark, so the future may wait out a failing relay. Cleared, disposed or
  /// given up on, an outcome is [IntentOutcome.unknown].
  Future<List<IntentOutcome>> send(List<ReadIntent> intents) =>
      _queue.send(intents);

  /// The relay's current rows for applied targets, as a write echoed them.
  ///
  /// Skipped when a list read was applied after the write went out, as that
  /// read may hold a newer change to the row; the read that follows an
  /// applied write brings the row instead. Not saved now: the saved marker
  /// predates the write, so the next `since` read returns the row anyway.
  /// That read finds it unchanged, so the next save carries it instead.
  void _applyEchoed(List<ActivityRow> rows) {
    if (_closed || _listsApplied != _listsAtSend) return;
    final changed = [
      for (final row in rows)
        if (_list.rows[row.key] != row) row,
    ];
    if (changed.isEmpty) return;
    // The published rows never change: copy them once.
    final next = Map.of(_list.rows);
    for (final row in changed) {
      next[row.key] = row;
      _echoed.add(row.key);
    }
    _list = _ActivityList.of(next, totals: _list.totals, marker: _list.marker);
    _emit();
  }

  void _emit() {
    _state = null;
    if (!_closed) notifyListeners();
  }

  Future<void> _load() async {
    final epoch = _epoch;
    SavedActivity? saved;
    try {
      saved = await _storage.load();
    } on Object catch (error) {
      debugPrint('buzz_v1 activity saved list failed to load: $error');
    }
    if (_closed || epoch != _epoch) return;
    if (saved == null) {
      _status = ActivityStatus.empty;
      return _emit();
    }
    _list = _ActivityList.of(
      saved.byKey,
      totals: saved.totals,
      marker: saved.marker,
    );
    _status = ActivityStatus.ready;
    _emit();
  }

  /// Saves the list; [changes] says what changed since the last save, or
  /// null after a fill, which replaces it.
  void _persist(ActivityChanges? changes) {
    if (_closed) return;
    final saved = _list.toSaved();
    if (saved == null) return;
    _storage.save(saved, changes: _withEchoed(changes));
    _echoed.clear();
    _savedAt = clock.now();
  }

  /// [changes] plus the rows writes echoed since the last save.
  ActivityChanges? _withEchoed(ActivityChanges? changes) {
    if (changes == null || _echoed.isEmpty) return changes;
    final listed = {for (final row in changes.upserts) row.key};
    return ActivityChanges(
      upserts: [
        ...changes.upserts,
        for (final key in _echoed)
          if (!listed.contains(key)) ?_list.rows[key],
      ],
      removed: changes.removed,
    );
  }

  /// A read that changed nothing still moved the marker. Saving it once a
  /// run and then daily keeps the saved marker well inside the relay's 30
  /// days, after which a `since` read answers `reset` and page one runs
  /// again.
  bool get _markerDue {
    final savedAt = _savedAt;
    if (savedAt == null) return true;
    final since = clock.now().difference(savedAt);
    // A clock set back counts as due rather than holding saves for weeks.
    return since.isNegative || since >= _markerSaveInterval;
  }

  /// One request, unless paused: a read stops before its next request, and
  /// a fill keeps its place for the next resume.
  Future<ActivityPage> _request({String? since, String? before}) {
    if (_paused) return Future.error(const _Paused());
    return _read(since: since, before: before);
  }

  /// Page one and its followers into a fresh list, or the rest of a fill a
  /// transient failure or a pause stopped. Stops paging once [dropped]:
  /// nothing would keep what the rest returned. A page that fails
  /// transiently, or isn't asked for while paused, keeps the pages read so
  /// far for the next read to resume from, rather than reading them again.
  Future<_ActivityList> _fill(bool Function() dropped) async {
    final stopped = _resume;
    _resume = null;
    final resume =
        stopped != null && clock.now().difference(stopped.at) < _resumeMaxAge
        ? stopped
        : null;
    final _ActivityList list;
    String? next;
    int pages;
    if (resume != null) {
      list = resume.list;
      next = resume.cursor;
      pages = resume.pages;
    } else {
      final page = await _request();
      list = _ActivityList(page);
      next = page.next;
      pages = 1;
    }
    while (next != null && pages < activityFillPages && !dropped()) {
      final ActivityPage page;
      try {
        page = await _request(before: next);
      } on Object catch (error) {
        if (dropped()) rethrow;
        if (isTransientActivityFailure(error)) {
          _resume = (list: list, cursor: next, pages: pages, at: clock.now());
        } else if (resume != null && _refusedCursor(error)) {
          // The relay no longer takes the cursor: start over now.
          return _fill(dropped);
        }
        rethrow;
      }
      list.apply(page, keepMeta: true);
      next = page.next;
      pages++;
    }
    return list;
  }

  /// The relay refused a cursor it no longer takes, rather than the request.
  static bool _refusedCursor(Object error) =>
      error is BuzzV1Exception && (error.status == 400 || error.status == 410);

  /// The list after one read, what changed (null for a fresh list from
  /// page one), and whether its rows or totals changed.
  Future<({_ActivityList list, ActivityChanges? changes, bool changed})>
  _readOnce(_ActivityList list, bool Function() dropped) async {
    // A fill stopped part way resumes before anything is read `since`.
    if (list.marker case final marker? when _resume == null) {
      final page = await _request(since: marker);
      // Applied to the list as it is now: a write's echo may have replaced
      // it while the read was out.
      if (!page.reset) return _list.after(page);
    }
    return (list: await _fill(dropped), changes: null, changed: true);
  }

  void _failed(Object error) {
    final known = _list.rows.isNotEmpty || _list.marker != null;
    _status = known ? ActivityStatus.stale : ActivityStatus.empty;
    _retryTimer?.cancel();
    // A refusal sets no wait, even with `Retry-After`: the next start,
    // foreground, reconnect or join is what reads again, and access that
    // came back is read at once.
    if (!isTransientActivityFailure(error)) {
      _retryAt = null;
      _failures = 0;
      if (error is BuzzV1Exception) _onRefused?.call();
      return;
    }
    _failures++;
    _retryAt = clock.now().add(activityRetryDelay(_failures, _random, error));
    _relayAsked(error);
    _armRetry();
  }

  /// Reads again once [_retryAt] passes. While paused the wait is kept but
  /// no timer runs: [unpause] arms it for what is left. A retry is a read
  /// only: it neither wakes nor unpauses the marks.
  void _armRetry() {
    final retryAt = _retryAt;
    if (_paused || retryAt == null) return;
    _retryTimer = Timer(retryAt.difference(clock.now()), () {
      _retryAt = null;
      unawaited(_sync(trigger: false));
    });
  }

  /// Holds reads and writes for the `Retry-After` in [error], if any. A
  /// backoff of our own, or a 429 without one, holds only its own side.
  void _relayAsked(Object? error) {
    final wait = activityRetryAfter(error);
    if (wait <= Duration.zero) return;
    final until = clock.now().add(wait);
    final asked = _askedUntil;
    if (asked == null || until.isAfter(asked)) _askedUntil = until;
  }

  Duration _relayWait() {
    final asked = _askedUntil;
    if (asked == null) return Duration.zero;
    final left = asked.difference(clock.now());
    return left.isNegative ? Duration.zero : left;
  }

  Duration _writeRetryDelay(int failures, Object? error) {
    _relayAsked(error);
    return activityRetryDelay(failures, _random, error);
  }

  /// One read, applied unless [clear] or [dispose] came first. Returns
  /// whether [state] changed.
  Future<bool> _readAndApply() async {
    final epoch = _epoch;
    bool dropped() => _closed || epoch != _epoch;
    final before = _status;
    try {
      final (:list, :changes, :changed) = await _readOnce(_list, dropped);
      if (dropped()) return false;
      _list = list;
      _failures = 0;
      _retryAt = null;
      _retryTimer?.cancel();
      _status = ActivityStatus.ready;
      _listsApplied++;
      if (changed || _markerDue) _persist(changes);
      // Only the first answer can open the gate; later reads leave a paused
      // or backed-off queue alone.
      if (!_answered) {
        _answered = true;
        _queue.gateChanged();
      }
      return changed || before != _status;
    } on Object catch (error) {
      if (dropped()) return false;
      if (error is _Paused) {
        // The state stays as it was: a fill not finished still loads.
        _again = false;
        return false;
      }
      debugPrint('buzz_v1 activity read failed: $error');
      _failed(error);
      _again = false;
      return before != _status;
    }
  }

  /// Listeners hear only of a change: a `since` read that finds nothing new
  /// leaves [state] as it was.
  Future<void> _run() async {
    // A sync asked before [clear] reads nothing, as one in flight is dropped.
    final epoch = _epoch;
    await loaded;
    if (epoch != _epoch) return;
    do {
      _again = false;
      if (_status == ActivityStatus.empty) {
        _status = ActivityStatus.loading;
        _emit();
      }
      if (await _readAndApply()) _emit();
    } while (_again && !_closed && !_paused);
  }

  /// Reads `since` (or page one with no marker), as a start, resume,
  /// reconnect or join asks. Concurrent calls share one read, plus one more
  /// after it when asked meanwhile. It reads at once after a failure of the
  /// network or the relay, since whatever called may mean they are back, but
  /// still waits out a wait the relay asked for (429, `Retry-After`).
  Future<void> sync() {
    _queue.trigger();
    return _sync(trigger: true);
  }

  /// [trigger] false (a read after a write) waits out any backoff.
  Future<void> _sync({required bool trigger}) {
    final retryAt = _retryAt;
    final backingOff =
        !trigger && retryAt != null && clock.now().isBefore(retryAt);
    if (_paused && !trigger) _readAfterPause = true;
    if (_closed || _paused || backingOff) return Future.value();
    final asked = _relayWait();
    if (asked > Duration.zero) {
      // A write's wait holds reads too: read once it is over.
      if (!(_retryTimer?.isActive ?? false)) {
        _retryTimer = Timer(asked, () => unawaited(_sync(trigger: false)));
      }
      return Future.value();
    }
    if (_reading case final reading?) {
      _again = true;
      return reading;
    }
    // This read replaces any retry still waiting.
    _retryTimer?.cancel();
    // Held before the read starts, so a listener that syncs on the first
    // notification shares this read (and its one follow-up) instead of
    // running a second alongside it.
    final done = Completer<void>();
    _reading = done.future;
    unawaited(
      _run().whenComplete(() {
        _reading = null;
        done.complete();
      }),
    );
    return done.future;
  }

  /// The app went to the background: no new request starts. A retry's
  /// timer stops, though its wait still holds; marks not yet sent are held;
  /// a fill stopped part way keeps its rows and cursor for the next read
  /// after [unpause].
  void pause() {
    _paused = true;
    _retryTimer?.cancel();
  }

  /// Back in the foreground: held marks may go out again, and the next
  /// [sync] reads, once any wait the relay asked for has passed; a retry
  /// still waiting reads when it does.
  void unpause() {
    if (!_paused) return;
    _paused = false;
    final retryAt = _retryAt;
    if (retryAt != null && !clock.now().isBefore(retryAt)) _retryAt = null;
    // A read still out replaced the retry; if it fails it arms another.
    if (_reading == null) _armRetry();
    // A refusal's pause stays until the next trigger.
    _queue.gateOpened();
    if (_readAfterPause) {
      _readAfterPause = false;
      unawaited(_sync(trigger: false));
    }
  }

  /// Access changed: forget the list, saved copy included, and every mark
  /// not yet answered (they complete as unknown). A read in flight is
  /// dropped when it lands, and the next read starts from page one.
  void clear() {
    _epoch++;
    _answered = false;
    _queue.drop();
    _resume = null;
    _list = _ActivityList();
    _echoed.clear();
    _readAfterPause = false;
    _status = ActivityStatus.empty;
    _storage.clear();
    _failures = 0;
    _retryAt = null;
    _retryTimer?.cancel();
    _emit();
  }

  @override
  void dispose() {
    if (_closed) return;
    _closed = true;
    _retryTimer?.cancel();
    for (final gate in _gates) {
      gate.removeListener(_queue.gateChanged);
    }
    _queue.close();
    _storage.close();
    super.dispose();
  }
}
