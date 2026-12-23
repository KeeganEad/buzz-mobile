import 'dart:async';
import 'dart:collection' show UnmodifiableMapView;
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';

import '../../hosted/builderlab_account.dart' show AccountFailure;
import '../../hosted/hosted_relay_auth.dart' show HostedRequestExpired;
import 'activity_api.dart';
import 'activity_client.dart';
import 'activity_storage.dart';
import 'activity_flags.dart';
import 'activity_mute_edits.dart';

export 'activity_storage.dart';

/// `empty`: never loaded. `stale`: the last read failed; the rows held are
/// the last good ones. `failed`: the first read failed without cached rows.
enum ActivityStatus { empty, loading, ready, stale, failed }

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

/// The list read: page one, the page after `before`, or changes `since`.
typedef ActivityRead =
    Future<ActivityPage> Function({String? since, String? before});

// The relay limits changed rows and removals separately on a since read.
const _maxSinceRows = 1000;

/// The first-page fill stops after this many pages; a list this long is
/// still useful, and `since` keeps what it holds current.
const activityFillPages = 20;
const _backoffBase = Duration(seconds: 1);
const _backoffMax = Duration(minutes: 5);

/// The longest `Retry-After` honoured, so a huge one can't overflow a timer.
const _retryAfterMax = Duration(hours: 1);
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

  /// The conversations [keys] name.
  static Set<String> _conversationsOf(Iterable<String> keys) => {
    for (final key in keys) ?_conversationId(key),
  };

  /// Removals first: a row the same page lists is the relay's current one.
  /// The exception is a thread in a conversation the page removes and
  /// doesn't list again: the relay's doc says a removed conversation takes
  /// its threads with it, whether or not its own row is held. Threads go in
  /// one pass over the rows, however many conversations the page removes.
  /// Returns the keys it removed.
  Set<String> apply(ActivityPage page, {bool keepMeta = false}) {
    final removed = <String>{};
    for (final key in page.removed) {
      if (rows.remove(key) != null) removed.add(key);
    }
    for (final row in page.rows) {
      rows[row.key] = row;
    }
    _dropThreads(page, removed);
    if (!keepMeta) {
      totals = page.totals ?? totals;
      marker = page.marker ?? marker;
    }
    return removed;
  }

  /// Rank existing keys off the UI isolate without copying message previews.
  /// Only an unpublished list is mutated across the await.
  Future<void> trim(Set<String> removed) async {
    if (rows.length <= maxActivitySavedRows + maxActivitySavedRows ~/ 4) return;
    final evicted = await _oldestKeys([
      for (final entry in rows.entries) (entry.key, entry.value.at),
    ]);
    for (final key in evicted) {
      rows.remove(key);
      removed.add(key);
    }
  }

  static Future<List<String>> _oldestKeys(List<(String, int)> ranks) =>
      runBuzzV1OffIsolate(() {
        ranks.sort((a, b) {
          final time = b.$2.compareTo(a.$2);
          return time != 0 ? time : a.$1.compareTo(b.$1);
        });
        return ranks.skip(maxActivitySavedRows).map((r) => r.$1).toList();
      });

  /// Drops the threads of the conversations [page] removes, adding their
  /// keys to [removed]: every one, for a conversation the page doesn't list
  /// again, and those the page doesn't list, for one it does.
  void _dropThreads(ActivityPage page, Set<String> removed) {
    final touched = _conversationsOf(page.removed);
    if (touched.isEmpty) return;
    final gone = _conversationsOf(
      page.removed.where((key) => !rows.containsKey(key)),
    );
    final listed = {for (final row in page.rows) row.key};
    rows.removeWhere((key, row) {
      if (row.kind != ActivityRowKind.thread) return false;
      final conversation = row.channelId;
      final drop =
          gone.contains(conversation) ||
          (touched.contains(conversation) && !listed.contains(key));
      if (drop) removed.add(key);
      return drop;
    });
  }

  /// Whether removing [keys] would drop a held row: its own, or a thread of
  /// a conversation one names. One pass over the rows at most.
  bool _holdsAny(List<String> keys) {
    if (keys.any(rows.containsKey)) return true;
    final conversations = _conversationsOf(keys);
    return conversations.isNotEmpty &&
        rows.values.any(
          (row) =>
              row.kind == ActivityRowKind.thread &&
              conversations.contains(row.channelId),
        );
  }

  /// The list with a `since` [page] applied, what changed, and whether a
  /// row or total did. A since read repeats rows changed in the 30 seconds
  /// before the marker, so the page is compared with the held rows first:
  /// one that changes nothing shares them, and a change copies them once.
  Future<({_ActivityList list, ActivityChanges changes, bool changed})> after(
    ActivityPage page,
  ) async {
    final totals = page.totals ?? this.totals;
    final marker = page.marker ?? this.marker;
    final totalsChanged = !mapEquals(totals?.toWire(), this.totals?.toWire());
    ({_ActivityList list, ActivityChanges changes, bool changed}) same() => (
      list: _ActivityList.of(rows, totals: totals, marker: marker),
      changes: ActivityChanges.none,
      changed: totalsChanged,
    );
    final mayChange =
        page.rows.any((row) => rows[row.key] != row) || _holdsAny(page.removed);
    if (!mayChange) return same();
    final next = _ActivityList.of(Map.of(rows), totals: totals, marker: marker);
    final removed = next.apply(page, keepMeta: true);
    await next.trim(removed);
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

/// Exponential backoff with jitter after [failures] in a row, or the relay's
/// `Retry-After` when that is longer.
Duration buzzV1RetryDelay(Object? error, int failures, math.Random random) {
  final exponent = math.min(failures - 1, 20);
  final backoff = math.min(
    _backoffMax.inMilliseconds,
    _backoffBase.inMilliseconds * (1 << exponent),
  );
  final jittered = (backoff * (0.5 + random.nextDouble() / 2)).round();
  final asked = error is BuzzV1Exception
      ? math.min(
          error.retryAfter?.inMilliseconds ?? 0,
          _retryAfterMax.inMilliseconds,
        )
      : 0;
  return Duration(milliseconds: math.max(asked, jittered));
}

/// A failure that may clear by itself: the network, a timeout (including
/// 408), the relay busy (429) or failing (5xx), or sign-in that couldn't
/// reach its server. Any other refusal, an account signed out or denied,
/// or a malformed answer won't, so it waits for the next start, resume,
/// reconnect or join instead.
bool buzzV1Transient(Object error) => switch (error) {
  BuzzV1Exception(:final status) =>
    status == 408 || status == 429 || status >= 500,
  AccountFailure.unavailable => true,
  AccountFailure() || FormatException() => false,
  // Includes a request not asked for while paused: the fill resumes after it.
  _ => true,
};

/// Thrown in place of a request asked for while the store is paused.
class _Paused implements Exception {
  const _Paused();
}

/// One community's `/buzz/v1` activity list for one person, following
/// block/buzz `docs/buzz-v1-activity.md` "What a client does": page one
/// fills the list, a `since` read keeps it current, and the list and marker
/// survive restarts so a start is a `since` read. The saved copy loads
/// first, off the UI isolate; [loaded] completes once it has. While
/// [pause]d, as in the background, it starts no request. Read only: marks
/// arrive in a later change.
class ActivityStore extends ChangeNotifier {
  ActivityStore({
    required ActivityRead read,
    this.onRead,
    this.onReadIdle,
    this.muteEdits,
    ActivityFlagStorage? flags,
    this.onRefused,
    required ActivityStorage storage,
    math.Random? random,
  }) : _read = read,
       _storage = storage,
       _random = random ?? math.Random() {
    _flagStorage = flags;
    final saved = flags?.load();
    _flagsKnown = saved != null;
    _flags = saved ?? const ActivityFlags();
    loaded = _load();
  }

  Map<String, dynamic> get migrationJournal => _flags.journal;
  Future<bool> checkpoint(String progress) =>
      _saveFlags(ActivityFlags(progress: progress));

  bool get mutesMoved => _flags.mutesMoved;
  bool get carried => _flags.carried;

  /// The flags were readable when the store was made: unknown flags run
  /// neither one-time step.
  bool get flagsKnown => _flagsKnown;

  /// A list read has answered since this store was made or last cleared:
  /// its rows are the relay's now, not only the saved copy.
  bool get listLoaded => _answered;

  Object get access => _access;
  Object _access = Object();

  Future<bool> settleCarryover() =>
      _saveFlags(const ActivityFlags(carried: true));
  final ActivityMuteEdits? muteEdits;
  late final ActivityFlagStorage? _flagStorage;
  late final bool _flagsKnown;
  late ActivityFlags _flags;
  bool _answered = false;

  /// Every mute the carryover sent has a known outcome: saves [mutesMoved].
  /// False when the save failed.
  Future<bool> settleMutes() =>
      _saveFlags(const ActivityFlags(mutesMoved: true));

  /// Saves the flags with [set] added, apart from the list: a clear, a close
  /// or a list the caches directory lost leaves them. They change here only
  /// once the save succeeded. Flags that couldn't be read are never saved
  /// over, as they may say a step has run.
  Future<bool> _saveFlags(ActivityFlags set) async {
    if (_closed || !_flagsKnown) return false;
    final next = _flags.merge(set);
    if (next == _flags) return true;
    if (!await _flagStorage!.save(next) || _closed) return false;
    _flags = next;
    return true;
  }

  /// Only a network answer can release transfers, never a saved marker.
  final VoidCallback? onRead;

  /// Once after the last successful pass, including an automatic retry.
  final VoidCallback? onReadIdle;

  // A ready list may still be from a previous pass or from disk.
  bool _readSucceeded = false;
  bool get readyForFollows =>
      _reading == null &&
      _readSucceeded &&
      !paused &&
      _retryAt == null &&
      _status == ActivityStatus.ready;

  final void Function(int)? onRefused;
  DateTime? _blockedUntil;
  Duration? get remainingWait {
    final remaining = _blockedUntil?.difference(clock.now());
    return remaining != null && remaining > Duration.zero ? remaining : null;
  }

  DateTime? get blockedUntil => _blockedUntil;

  bool get canSend =>
      !paused &&
      (_blockedUntil == null || !clock.now().isBefore(_blockedUntil!));

  /// A relay wait applies to both routes, including requests awaiting auth.
  void requestFailed(BuzzV1Exception error) {
    if (error.status == 401 ||
        error.status == 403 ||
        error.status == 404 ||
        error.status == 410) {
      _answered = false;
      _epoch++;
      _again = false;
      _resume = null;
      _retryAt = null;
      _retryTimer?.cancel();
      onRefused?.call(error.status);
    } else {
      _respectWait(error);
    }
  }

  void _respectWait(BuzzV1Exception error) {
    if (buzzV1Transient(error) && error.retryAfter != null) {
      final until = clock.now().add(
        Duration(
          milliseconds: math.min(
            error.retryAfter!.inMilliseconds,
            _retryAfterMax.inMilliseconds,
          ),
        ),
      );
      if (_blockedUntil == null || until.isAfter(_blockedUntil!)) {
        _blockedUntil = until;
      }
    }
  }

  final ActivityRead _read;
  final ActivityStorage _storage;
  final math.Random _random;
  _ActivityList _list = _ActivityList();

  /// Loading until the saved copy has loaded: a pending load never shows
  /// as an empty list.
  ActivityStatus _status = ActivityStatus.loading;

  /// Completes once the saved copy has loaded, or proved missing or
  /// unusable. Reads wait for it.
  late final Future<void> loaded;

  /// A fill a transient failure stopped part way: the rows staged so far,
  /// the next cursor (null when only the final refresh remains), the page
  /// count and the original start time.
  ({_ActivityList list, String? cursor, int pages, DateTime at})? _resume;
  ActivityState? _state;
  int _failures = 0;
  DateTime? _retryAt;
  Timer? _retryTimer;
  Future<void>? _reading;
  bool _again = false;
  bool _closed = false;

  /// Set by [pause]: no request starts, and a failed read arms no retry.
  bool _paused = false;

  /// [pause]d and not yet [unpause]d.
  bool get paused => _paused || _closed;

  int _readsStarted = 0;
  int get readsStarted => _readsStarted;

  // Only the latest successful delta can cover a follow read.
  ({int after, int next})? _unchangedFollows;
  ({int after, int next})? get unchangedFollows => _unchangedFollows;

  /// Whether the store holds a valid `since` marker from cache or a completed
  /// read, so cached rows are already available and a `since` read suffices.
  bool get hasMarker => _list.marker != null;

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
      marker: validActivityMarker(saved.marker) ? saved.marker : null,
    );
    _status = _list.marker == null
        ? ActivityStatus.stale
        : ActivityStatus.ready;
    _emit();
  }

  /// Saves the list; [changes] says what changed since the last save, or
  /// null after a fill, which replaces it.
  void _persist(ActivityChanges? changes) {
    if (_closed) return;
    final saved = _list.toSaved();
    if (saved == null) return;
    _storage.save(saved, changes: changes);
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

  bool _recoveredMarker = false;

  Future<ActivityPage> _readPage(String? since, String? before) async {
    if (since == null) {
      final page = await _read(before: before);
      if (page.reset ||
          page.removed.isNotEmpty ||
          page.rows.length > activityPageLimit) {
        throw const ActivityFormatException();
      }
      return page;
    }
    final epoch = _epoch;
    final ActivityPage page;
    try {
      page = await _read(since: since);
      if (page.rows.length > _maxSinceRows ||
          page.removed.length > _maxSinceRows) {
        throw const ActivityFormatException();
      }
    } on BuzzV1Exception catch (error) {
      // Only one invalid_request recovery until a delta succeeds.
      if (_closed ||
          epoch != _epoch ||
          _recoveredMarker ||
          error.status != 400 ||
          error.code != 'invalid_request') {
        rethrow;
      }
      _recoveredMarker = true;
      _retireMarker(since);
      return const ActivityPage(rows: [], removed: [], reset: true);
    }
    if (!_closed && epoch == _epoch) {
      if (page.reset) {
        _retireMarker(since);
      } else {
        _recoveredMarker = false;
      }
    }
    return page;
  }

  void _retireMarker(String since) {
    if (_list.marker != since) return;
    // Keep stale rows across a failed refill and a restart. Empty is
    // never a wire marker and fits the existing non-null SQLite column.
    _list.marker = null;
    _storage.save(
      SavedActivity.keyed(_list.rows, marker: '', totals: _list.totals),
      changes: ActivityChanges.none,
    );
  }

  /// One request, unless paused: a read stops before its next request, and
  /// a fill keeps its place for the next resume.
  /// A hosted request still waiting for its sign-in headers when the store
  /// paused is dropped unsent ([HostedRequestExpired]), and counts as paused
  /// too.
  Future<ActivityPage> _request({String? since, String? before}) async {
    if (!canSend) throw const _Paused();
    try {
      if (before == null) _readsStarted++;
      return await _readPage(since, before);
    } on HostedRequestExpired {
      throw const _Paused();
    }
  }

  /// Page one and its followers into a fresh list, or the rest of a fill a
  /// transient failure or a pause stopped. Stops paging once [dropped]:
  /// nothing would keep what the rest returned. A page that fails
  /// transiently, or isn't asked for while paused, keeps the pages read so
  /// far for the next read to resume from, rather than reading them again.
  Future<_ActivityList> _fill(bool Function() dropped) async {
    if (dropped()) throw const _Paused();
    final stopped = _resume;
    _resume = null;
    final now = clock.now();
    final age = stopped == null ? null : now.difference(stopped.at);
    final resume = age != null && !age.isNegative && age < _resumeMaxAge
        ? stopped
        : null;
    final started = resume?.at ?? now;
    final _ActivityList list;
    String? next;
    int pages;
    if (resume != null) {
      list = resume.list;
      next = resume.cursor;
      pages = resume.pages;
    } else {
      final page = await _request();
      if (page.totals == null || page.marker == null) {
        throw const ActivityFormatException();
      }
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
        if (buzzV1Transient(error)) {
          _resume = (list: list, cursor: next, pages: pages, at: started);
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
    // Page one predates the interruption. Refresh its marker before the
    // resumed read settles, including removals during the pause.
    if (resume != null && !dropped()) {
      final ActivityPage delta;
      try {
        delta = await _request(since: list.marker);
      } on Object catch (error) {
        if (!dropped() && buzzV1Transient(error)) {
          _resume = (list: list, cursor: null, pages: pages, at: started);
        }
        rethrow;
      }
      if (delta.reset) return _fill(dropped);
      list.apply(delta);
    }
    await list.trim(<String>{});
    return list;
  }

  /// The relay refused a cursor it no longer takes, rather than the request.
  static bool _refusedCursor(Object error) =>
      error is BuzzV1Exception && (error.status == 400 || error.status == 410);

  /// The list after one read, what changed (null for a fresh list from
  /// page one), and whether its rows or totals changed.
  Future<({_ActivityList list, ActivityChanges? changes, bool changed})>
  _readOnce(_ActivityList list, bool Function() dropped) async {
    _unchangedFollows = null;
    // A fill stopped part way resumes before anything is read `since`.
    if (list.marker case final marker? when _resume == null) {
      final page = await _request(since: marker);
      if (!page.reset) {
        final result = await list.after(page);
        if (!dropped()) {
          _unchangedFollows = page.unchangedFollows;
        }
        return result;
      }
    }
    return (list: await _fill(dropped), changes: null, changed: true);
  }

  void _failed(Object error) {
    final known = _list.rows.isNotEmpty || _list.marker != null;
    _status = known ? ActivityStatus.stale : ActivityStatus.failed;
    _retryTimer?.cancel();
    // A refusal sets no wait, even with `Retry-After`: the next start,
    // foreground, reconnect or join is what reads again, and access that
    // came back is read at once.
    if (!buzzV1Transient(error)) {
      _retryAt = null;
      _failures = 0;
      return;
    }
    _failures++;
    _retryAt = clock.now().add(buzzV1RetryDelay(error, _failures, _random));
    _armRetry();
  }

  /// Reads again once [_retryAt] passes. While paused the wait is kept but
  /// no timer runs: [unpause] arms it for what is left.
  void _armRetry() {
    final retryAt = _retryAt;
    if (paused || retryAt == null) return;
    _retryTimer?.cancel();
    _retryTimer = Timer(retryAt.difference(clock.now()), () {
      _retryAt = null;
      unawaited(sync());
    });
  }

  /// A write returns rows without a new marker or totals. Keep reading deltas
  /// from the previous marker. A racing list read wins, as does a newer preview.
  Future<bool> applyWriteRows(
    List<ActivityRow> rows,
    int started,
    bool Function() isolated,
  ) async {
    final before = _list;
    bool current() =>
        !_closed &&
        !paused &&
        _reading == null &&
        _resume == null &&
        isolated() &&
        started == readsStarted &&
        identical(before, _list);
    if (!current()) return false;
    for (final row in rows) {
      final old = before.rows[row.key];
      if (old == null) continue;
      if (old.at > row.at ||
          (old.at == row.at && old.preview?.id != row.preview?.id) ||
          (old.preview != null && row.preview == null)) {
        return false;
      }
    }
    final (:list, :changes, :changed) = await before.after(
      ActivityPage(rows: rows, removed: const []),
    );
    if (!current() || rows.any((row) => list.rows[row.key] != row)) {
      return false;
    }
    if (changed) {
      _list = list;
      _persist(changes);
      _emit();
    }
    return true;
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
      _status = ActivityStatus.ready;
      if (changed || _markerDue) _persist(changes);
      _answered = true;
      if (changed || before != _status) _state = null;
      _readSucceeded = !paused;
      onRead?.call();
      return changed || before != _status;
    } on Object catch (error) {
      if (dropped()) {
        if (!_closed && error is BuzzV1Exception) _respectWait(error);
        return false;
      }
      if (error is _Paused) {
        // A simultaneous write may have blocked a later page during auth.
        if (!paused && !canSend) _deferRead();
        _again = false;
        return false;
      }
      debugPrint('buzz_v1 activity read failed: $error');
      _failed(error);
      if (error is BuzzV1Exception) requestFailed(error);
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
    if (_closed || _paused || epoch != _epoch) return;
    do {
      _again = false;
      if (_status == ActivityStatus.empty) {
        _status = ActivityStatus.loading;
        _emit();
      }
      _readSucceeded = false;
      if (await _readAndApply()) _emit();
    } while (_again && !_closed && !_paused);
  }

  void _deferRead() {
    _retryAt = _blockedUntil;
    _armRetry();
  }

  /// Reads `since` (or page one with no marker). Concurrent calls share one
  /// read, plus one more after it when asked meanwhile. Waits out a backoff.
  Future<void> sync() {
    final retryAt = _retryAt;
    final waiting = retryAt != null && clock.now().isBefore(retryAt);
    if (paused || waiting) return Future.value();
    if (!canSend) {
      _deferRead();
      return Future.value();
    }
    if (_reading case final reading?) {
      _again = true;
      return reading;
    }
    // Held before the read starts, so a listener that syncs on the first
    // notification shares this read (and its one follow-up) instead of
    // running a second alongside it.
    final done = Completer<void>();
    _reading = done.future;
    unawaited(
      _run().whenComplete(() {
        _reading = null;
        done.complete();
        if (readyForFollows) onReadIdle?.call();
      }),
    );
    return done.future;
  }

  /// The app went to the background: no new request starts, and a retry's
  /// timer stops, though its wait still holds. A fill stopped part way keeps
  /// its rows and cursor for the next read after [unpause].
  void pause() {
    _paused = true;
    _readSucceeded = false;
    _retryTimer?.cancel();
  }

  /// Back in the foreground: the next [sync] reads, once any wait the relay
  /// asked for has passed; a retry still waiting reads when it does.
  void unpause() {
    if (!_paused) return;
    _paused = false;
    final retryAt = _retryAt;
    if (retryAt != null && !clock.now().isBefore(retryAt)) _retryAt = null;
    _armRetry();
  }

  /// Access changed: forget the list, saved copy included. A read in flight
  /// is dropped when it lands, and the next read starts from page one.
  void clear() {
    _access = Object();
    _answered = false;
    _epoch++;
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
    _storage.close();
    super.dispose();
  }
}
