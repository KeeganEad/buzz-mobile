import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:clock/clock.dart';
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
  const SavedActivity({required this.rows, required this.marker, this.totals});

  final List<ActivityRow> rows;
  final String marker;
  final ActivityTotals? totals;
}

/// Where one community's list and marker survive restarts.
abstract interface class ActivityStorage {
  /// The saved list, or null when there is none or it is unusable.
  Future<SavedActivity?> load();

  /// Replaces the saved list. Saves run in call order, after any [load] or
  /// [clear] asked before them; one still waiting when a newer one arrives
  /// is skipped.
  void save(SavedActivity saved);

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

/// The file [key]'s list is saved in under [root].
File activityStorageFile(Directory root, String key) => File(
  p.join(
    activityStorageDirectory(root).path,
    '${Uri.encodeComponent(key)}.json',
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
/// `OpenChannelDirectoryStorage` does. While the file's place isn't known in
/// time, each load reads as no saved list and each save is skipped; later
/// ones still use it once it is.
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

  /// Bumped by every [save] and [clear]: a save whose number is no longer
  /// the latest was replaced before it started, and is skipped.
  int _ticket = 0;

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
    final Uint8List raw;
    try {
      if (!await file.exists()) return null;
      if (await file.length() > maxBytes) {
        await _discard(file);
        return null;
      }
      raw = await file.readAsBytes();
    } on FileSystemException catch (error) {
      debugPrint('buzz_v1 activity storage read failed: $error');
      return null;
    }
    final saved = await _decodeOffIsolate(raw);
    if (saved == null) await _discard(file);
    return _closed ? null : saved;
  }).catchError((Object _) => null);

  @override
  void save(SavedActivity saved) {
    final ticket = ++_ticket;
    unawaited(
      _then(() async {
        if (ticket == _ticket) await _write(saved);
      }).catchError((Object _) {}),
    );
  }

  @override
  void clear() {
    _ticket++;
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

  Future<void> _write(SavedActivity saved) async {
    final file = await _file;
    if (file == null || _closed) return;
    final raw = await _encodeOffIsolate(
      saved,
      maxRows: maxRows,
      maxBytes: maxBytes,
    );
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
      if (!_closed) await pending.rename(file.path);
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

// Top level, so the closure sent to the other isolate holds only its
// arguments: one made inside a [FileActivityStorage] method would carry the
// storage, whose futures can't be sent.
Future<SavedActivity?> _decodeOffIsolate(Uint8List raw) =>
    runBuzzV1OffIsolate(() => _decodeSaved(raw));

Future<Uint8List?> _encodeOffIsolate(
  SavedActivity saved, {
  required int maxRows,
  required int maxBytes,
}) => runBuzzV1OffIsolate(
  () => _encodeSaved(saved, maxRows: maxRows, maxBytes: maxBytes),
);

/// The file's UTF-8 JSON, keeping the [maxRows] most recent rows, or null
/// when even that exceeds [maxBytes].
Uint8List? _encodeSaved(
  SavedActivity saved, {
  required int maxRows,
  required int maxBytes,
}) {
  var rows = saved.rows;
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

/// The rows, marker and totals as the relay last sent them.
class _ActivityList {
  _ActivityList([ActivityPage? page])
    : rows = {
        for (final row in page?.rows ?? const <ActivityRow>[]) row.key: row,
      },
      totals = page?.totals,
      marker = page?.marker;

  final Map<String, ActivityRow> rows;
  ActivityTotals? totals;
  String? marker;

  static const _conversations = {
    ActivityRowKind.channel,
    ActivityRowKind.dm,
    ActivityRowKind.solo,
  };

  /// A removed conversation takes its threads with it, whether or not its
  /// own row is held.
  void _drop(String key) {
    rows.remove(key);
    final [kind, id] = key.split(':');
    if (!_conversations.any((conversation) => conversation.name == kind)) {
      return;
    }
    rows.removeWhere(
      (_, row) => row.kind == ActivityRowKind.thread && row.channelId == id,
    );
  }

  /// Removals first: a row the same page lists is the relay's current one.
  /// The exception is a thread in a conversation the page removes and
  /// doesn't list again: the relay's doc says a removed conversation takes
  /// its threads with it.
  void apply(ActivityPage page, {bool keepMeta = false}) {
    page.removed.forEach(_drop);
    for (final row in page.rows) {
      rows[row.key] = row;
    }
    page.removed.where((key) => !rows.containsKey(key)).forEach(_drop);
    if (keepMeta) return;
    totals = page.totals ?? totals;
    marker = page.marker ?? marker;
  }

  /// Whether any row or total differs from [other]'s.
  bool differsFrom(_ActivityList other) =>
      rows.length != other.rows.length ||
      rows.entries.any((entry) => other.rows[entry.key] != entry.value) ||
      !mapEquals(totals?.toWire(), other.totals?.toWire());

  /// The list as saved, or null without a marker: nothing to read `since`.
  SavedActivity? toSaved() {
    final marker = this.marker;
    if (marker == null) return null;
    return SavedActivity(
      rows: List.of(rows.values),
      marker: marker,
      totals: totals,
    );
  }
}

/// One community's `/buzz/v1` activity list for one person, following
/// block/buzz `docs/buzz-v1-activity.md` "What a client does": page one
/// fills the list, a `since` read keeps it current, and the list and marker
/// survive restarts so a start is a `since` read. The saved copy loads
/// first, off the UI isolate; [loaded] completes once it has. [send] queues
/// read-state marks, which go out once a list read has answered and every
/// one of [gates] is true.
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
      isOpen: () => _answered && _gates.every((gate) => gate.value),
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
  Timer? _retryTimer;
  Future<void>? _reading;
  bool _again = false;
  bool _closed = false;

  /// A list read has answered since this store was made or last cleared:
  /// the relay has begun tracking unreads, and its rows are no longer only
  /// the saved copy.
  bool _answered = false;

  /// When this run last saved the list; null before its first save.
  DateTime? _savedAt;

  /// Bumped by [clear], so a read begun before it is dropped when it lands.
  int _epoch = 0;

  /// A new value per change, so listeners can compare by identity.
  ActivityState get state => _state ??= ActivityState(
    status: _status,
    rows: Map.unmodifiable(_list.rows),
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
  /// applied write brings the row instead. Not saved: the saved marker
  /// predates the write, so the next `since` read returns the row anyway.
  void _applyEchoed(List<ActivityRow> rows) {
    if (_closed || _listsApplied != _listsAtSend) return;
    var changed = false;
    for (final row in rows) {
      if (_list.rows[row.key] == row) continue;
      _list.rows[row.key] = row;
      changed = true;
    }
    if (!changed) return;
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
    _list = _ActivityList()
      ..rows.addAll({for (final row in saved.rows) row.key: row})
      ..totals = saved.totals
      ..marker = saved.marker;
    _status = ActivityStatus.ready;
    _emit();
  }

  void _persist() {
    if (_closed) return;
    final saved = _list.toSaved();
    if (saved == null) return;
    _storage.save(saved);
    _savedAt = clock.now();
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

  /// Page one and its followers into a fresh list, or the rest of a fill a
  /// transient failure stopped. Stops paging once [dropped]: nothing would
  /// keep what the rest returned. A page that fails transiently keeps the
  /// pages read so far for the next read to resume from, rather than reading
  /// them again.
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
      final page = await _read();
      list = _ActivityList(page);
      next = page.next;
      pages = 1;
    }
    while (next != null && pages < activityFillPages && !dropped()) {
      final ActivityPage page;
      try {
        page = await _read(before: next);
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

  /// The list after one read, and whether its rows or totals changed:
  /// [list] with a `since` page applied, or a fresh one from page one.
  Future<({_ActivityList list, bool changed})> _readOnce(
    _ActivityList list,
    bool Function() dropped,
  ) async {
    // A fill stopped part way resumes before anything is read `since`.
    if (list.marker case final marker? when _resume == null) {
      final page = await _read(since: marker);
      if (!page.reset) {
        final next = _ActivityList()
          ..rows.addAll(list.rows)
          ..totals = list.totals
          ..marker = list.marker
          ..apply(page);
        // A since read repeats rows changed in the 30 seconds before the
        // marker, so only a row or total that differs from the held one is
        // a change.
        return (list: next, changed: next.differsFrom(list));
      }
    }
    return (list: await _fill(dropped), changed: true);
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
    final wait = activityRetryDelay(_failures, _random, error);
    _retryAt = clock.now().add(wait);
    _relayAsked(error);
    // A retry is a read only: it neither wakes nor unpauses the marks.
    _retryTimer = Timer(wait, () {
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
      final (:list, :changed) = await _readOnce(_list, dropped);
      if (dropped()) return false;
      _list = list;
      _failures = 0;
      _retryAt = null;
      _retryTimer?.cancel();
      _status = ActivityStatus.ready;
      _listsApplied++;
      if (changed || _markerDue) _persist();
      // Only the first answer can open the gate; later reads leave a paused
      // or backed-off queue alone.
      if (!_answered) {
        _answered = true;
        _queue.gateChanged();
      }
      return changed || before != _status;
    } on Object catch (error) {
      if (dropped()) return false;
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
    } while (_again && !_closed);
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
    if (_closed || backingOff) return Future.value();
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

  /// Access changed: forget the list, saved copy included, and every mark
  /// not yet answered (they complete as unknown). A read in flight is
  /// dropped when it lands, and the next read starts from page one.
  void clear() {
    _epoch++;
    _answered = false;
    _queue.drop();
    _resume = null;
    _list = _ActivityList();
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
