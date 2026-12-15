import 'dart:async';
import 'dart:collection' show UnmodifiableMapView;
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';

import '../../hosted/hosted_relay_auth.dart' show HostedRequestExpired;
import 'activity_api.dart';
import 'activity_backoff.dart';
import 'activity_client.dart';
import 'activity_intent_queue.dart';
import 'activity_storage.dart';

export 'activity_storage.dart';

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
        page.rows.any((row) => rows[row.key] != row) || _holdsAny(page.removed);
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
  SavedActivity? toSaved(_Flags flags) {
    final marker = this.marker;
    if (marker == null) return null;
    return SavedActivity.keyed(
      rows,
      marker: marker,
      totals: totals,
      mutesMoved: flags.mutesMoved,
      carried: flags.carried,
      healed: flags.healed,
    );
  }
}

/// The records whose carryover settled in this process, whichever store did
/// it: a store built again over one (a community switched away and back, a
/// reconnect after the relay went dark) is still in the start that carried.
final _carriedThisProcess = <String>{};

/// Makes the next store built see the carryovers settled so far as earlier
/// starts', as a restart does.
@visibleForTesting
void debugSimulateProcessRestart() => _carriedThisProcess.clear();

/// The one-time steps that have settled on this installation, saved with
/// the list. An older record without one reads it as unset.
@immutable
class _Flags {
  const _Flags({
    this.mutesMoved = false,
    this.carried = false,
    this.healed = false,
  });

  _Flags.of(SavedActivity? saved)
    : mutesMoved = saved?.mutesMoved ?? false,
      carried = saved?.carried ?? false,
      healed = saved?.healed ?? false;

  /// Mutes went to the relay as `set_state`, the carryover's first step.
  final bool mutesMoved;
  final bool carried;
  final bool healed;

  bool get any => mutesMoved || carried || healed;

  _Flags merge(_Flags other) => _Flags(
    mutesMoved: mutesMoved || other.mutesMoved,
    carried: carried || other.carried,
    healed: healed || other.healed,
  );

  @override
  bool operator ==(Object other) =>
      other is _Flags &&
      other.mutesMoved == mutesMoved &&
      other.carried == carried &&
      other.healed == healed;

  @override
  int get hashCode => Object.hash(mutesMoved, carried, healed);
}

/// Thrown in place of a request asked for while the store is paused.
class _Paused implements Exception {
  const _Paused();
}

/// Thrown in place of a read request asked for inside a wait the relay
/// asked for (429, `Retry-After`).
class _Held implements Exception {
  const _Held();
}

/// One community's `/buzz/v1` activity list for one person, following
/// block/buzz `docs/buzz-v1-activity.md` "What a client does": page one
/// fills the list, a `since` read keeps it current, and the list and marker
/// survive restarts so a start is a `since` read. The saved copy loads
/// first, off the UI isolate; [loaded] completes once it has. [send] queues
/// read-state marks, which go out once a list read has answered, every one
/// of [gates] is true and the carryover has settled; [carry] queues the
/// carryover's own intents, which go ahead of them and wait only for the
/// first two. While [pause]d, as in the background, it starts no request:
/// reads wait for [unpause], and marks are held until then.
///
/// [awaitCarryover] false sends marks without waiting for the carryover, for
/// tests of the list and queue alone.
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
    bool awaitCarryover = true,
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
      isOpen: ({required carry}) =>
          !_paused &&
          _answered &&
          _gates.every((gate) => gate.value) &&
          (carry || _flags.carried || !awaitCarryover),
      onRows: _applyEchoed,
      onApplied: _wantRefresh,
      onRefused: () => _onRefused?.call(),
      retryDelay: _writeRetryDelay,
      relayWait: _relayWait,
    );
    for (final gate in _gates) {
      gate.addListener(_queue.gateOpened);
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
  /// the cursor of the page that failed, where the next read resumes, when
  /// it stopped, and the refreshes its page one covered.
  ({_ActivityList list, String cursor, int pages, DateTime at, int covers})?
  _resume;

  /// A `since` read answered `reset`: the next read is a fill, whether or
  /// not the list still has a marker.
  bool _fillDue = false;
  ActivityState? _state;
  int _failures = 0;
  DateTime? _retryAt;

  /// The end of the latest wait the relay asked for (429 or `Retry-After`),
  /// of a read or a write: its quota is per person, so reads and writes
  /// both wait it out, and no trigger cuts it short.
  DateTime? _askedUntil;

  /// The end of a bare 429's backoff on a read: no trigger cuts it short,
  /// though writes don't wait for it.
  DateTime? _readAskedUntil;

  /// The read loop's one pending-refresh state. Each trigger and each
  /// applied write asks for a refresh ([_wanted] goes up). A `since` read or
  /// page one captures [_wanted] as it goes out, and commits it to
  /// [_covered] when its result applies, so a refresh asked while a read is
  /// out is still owed after it lands. A read that never went out (paused,
  /// held by a wait) or failed covers nothing.
  int _wanted = 0;
  int _covered = 0;

  /// What the read now out will cover once it applies.
  int _covers = 0;

  /// A refresh is owed.
  bool get _owed => _covered < _wanted;

  /// The relay refused a read: what is still owed waits for
  /// [accessConfirmed] or the next [sync].
  bool _awaitingAccess = false;

  @visibleForTesting
  bool get awaitingAccess => _awaitingAccess;

  /// Wakes the read loop once a wait or backoff that holds an owed refresh
  /// is over.
  Timer? _wake;

  /// List reads applied, and how many had been when the latest write went
  /// out: a write's echo is older than a list read applied after it left.
  int _listsApplied = 0;
  int _listsAtSend = 0;

  /// Rows a write echoed since the last save: the next save carries them.
  final _echoed = <String>{};
  Future<void>? _reading;
  bool _closed = false;

  /// A list read has answered since this store was made or last cleared:
  /// the relay has begun tracking unreads, and its rows are no longer only
  /// the saved copy.
  bool _answered = false;

  /// The one-time steps settled on this installation: mutes moved, the
  /// carryover from NIP-RS, the heal. Read from the saved copy as it loads.
  _Flags _flags = const _Flags();

  /// The saved copy has loaded, or proved missing: saves may now replace
  /// it.
  bool _loadDone = false;

  /// Set by [pause]: no request starts, and nothing wakes the read loop.
  bool _paused = false;

  /// [pause]d and not yet [unpause]d.
  bool get paused => _paused;

  /// Whether a request may go out now: not [paused], and no `Retry-After`
  /// the relay sent is still running. The client checks it once sign-in
  /// headers are ready, so a request that waited on them while a wait
  /// arrived is dropped unsent, as a paused one is.
  bool get sending => !_paused && _relayWait() == Duration.zero;

  /// When this run last saved the list; null before its first save.
  DateTime? _savedAt;

  /// Bumped by [clear], so a read begun before it is dropped when it lands.
  int _epoch = 0;

  /// The carryover had settled when the saved copy loaded, and in an
  /// earlier start of the app, not this process (even by another store).
  bool get carriedBefore => _carriedBefore;
  bool _carriedBefore = false;

  bool get mutesMoved => _flags.mutesMoved;
  bool get carried => _flags.carried;
  bool get healed => _flags.healed;

  /// A list read has answered since this store was made or last cleared:
  /// its rows are the relay's now, not only the saved copy.
  bool get listLoaded => _answered;

  /// The carryover's outcome is known for every mark it sent: saves
  /// [carried], which [carriedBefore] reads from the next start on.
  /// Opens [send]'s marks, held until now.
  void settleCarryover() {
    if (_closed || _flags.carried) return;
    _carriedThisProcess.add(_storage.scope);
    _setFlags(const _Flags(carried: true));
    _queue.gateOpened();
  }

  /// Every mute the carryover sent has a known outcome.
  void settleMutes() => _setFlags(const _Flags(mutesMoved: true));

  /// The heal's outcome is known for every mark it sent.
  void settleHeal() => _setFlags(const _Flags(healed: true));

  void _setFlags(_Flags set) {
    final next = _flags.merge(set);
    if (_closed || next == _flags) return;
    _flags = next;
    // Before the saved copy loads, a save would replace it: [_load] merges
    // the flag in and saves it then.
    if (_loadDone) _persist(ActivityChanges.none);
  }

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
  ///
  /// With [refresh] false, an applied mark asks for no `since` read: the
  /// caller asks once for many with [refresh].
  Future<List<IntentOutcome>> send(
    List<ReadIntent> intents, {
    bool refresh = true,
  }) => _queue.send(intents, refresh: refresh);

  /// A refresh is asked and no read has applied that covers it: held by a
  /// wait, a pause or an access check, or failed.
  bool get refreshOwed => _owed;

  /// Reads `since` once, as an applied write sent with `refresh: true`
  /// asks; completes when that read has run, or at once while it is held,
  /// paused included ([refreshOwed] then stays true).
  Future<void> refresh() {
    if (_closed) return Future.value();
    _wantRefresh();
    return _reading ?? Future.value();
  }

  /// As [send], for the carryover's own `set_state` and `carry_unread`
  /// intents: these go ahead of every mark from [send], and don't wait for
  /// the carryover to settle.
  Future<List<IntentOutcome>> carry(List<ReadIntent> intents) =>
      _queue.send(intents, carry: true);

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
    if (_closed) return;
    _loadDone = true;
    final savedFlags = _Flags.of(saved);
    _carriedBefore =
        savedFlags.carried && !_carriedThisProcess.contains(_storage.scope);
    // A flag settled while it loaded is newer than the saved copy.
    final flagsAhead = _flags.merge(savedFlags) != savedFlags;
    _flags = _flags.merge(savedFlags);
    // Cleared while it loaded: the list goes, the one-time flags stay.
    if (epoch != _epoch) return _saveFlags();
    final marker = saved?.marker;
    if (saved == null || marker == null) {
      _status = ActivityStatus.empty;
      if (flagsAhead) _saveFlags();
      return _emit();
    }
    _list = _ActivityList.of(saved.byKey, totals: saved.totals, marker: marker);
    _status = ActivityStatus.ready;
    if (flagsAhead) _persist(ActivityChanges.none);
    _emit();
  }

  /// Saves the list; [changes] says what changed since the last save, or
  /// null after a fill, which replaces it.
  void _persist(ActivityChanges? changes) {
    if (_closed) return;
    final saved = _list.toSaved(_flags);
    if (saved == null) return _saveFlags();
    _storage.save(saved, changes: _withEchoed(changes));
    _echoed.clear();
    _savedAt = clock.now();
  }

  /// With no list to save, the flags alone.
  void _saveFlags() {
    if (!_flags.any) return;
    _storage.save(
      SavedActivity.flags(
        mutesMoved: _flags.mutesMoved,
        carried: _flags.carried,
        healed: _flags.healed,
      ),
    );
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
  /// A hosted request still waiting for its sign-in headers when the store
  /// paused is dropped unsent ([HostedRequestExpired]), and counts as paused
  /// too.
  /// A read inside a wait the relay asked for isn't sent either: it waits,
  /// and a fill keeps its place. A `since` read or page one records the
  /// refreshes it covers as it goes out.
  Future<ActivityPage> _request({String? since, String? before}) async {
    if (_paused) throw const _Paused();
    if (_readWait() > Duration.zero) throw const _Held();
    if (before == null) _covers = _wanted;
    try {
      return await _read(since: since, before: before);
    } on HostedRequestExpired {
      throw _paused ? const _Paused() : const _Held();
    }
  }

  /// Page one and its followers into a fresh list, or the rest of a fill a
  /// transient failure or a pause stopped. Stops paging once [dropped]:
  /// nothing would keep what the rest returned. A page that fails
  /// transiently, or isn't asked for while paused, keeps the pages read so
  /// far for the next read to resume from, rather than reading them again.
  /// A resumed fill covers only the refreshes its page one did: one asked
  /// since, as a mark applied meanwhile, is owed a `since` read after it.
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
      _covers = resume.covers;
    } else {
      final page = await _request();
      list = _ActivityList(page);
      next = page.next;
      pages = 1;
    }
    final covers = _covers;
    while (next != null && pages < activityFillPages && !dropped()) {
      final ActivityPage page;
      try {
        page = await _request(before: next);
      } on Object catch (error) {
        if (dropped()) rethrow;
        final stoppedHere = error is _Paused || error is _Held;
        if (stoppedHere || isTransientActivityFailure(error)) {
          _resume = (
            list: list,
            cursor: next,
            pages: pages,
            at: clock.now(),
            covers: covers,
          );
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
    // A fill stopped part way, or owed after a `reset`, runs before
    // anything is read `since`.
    if (list.marker case final marker? when _resume == null && !_fillDue) {
      final page = await _request(since: marker);
      // Applied to the list as it is now: a write's echo may have replaced
      // it while the read was out.
      if (!page.reset) return _list.after(page);
      _fillDue = true;
    }
    final filled = await _fill(dropped);
    _fillDue = false;
    return (list: filled, changes: null, changed: true);
  }

  void _failed(Object error) {
    final known = _list.rows.isNotEmpty || _list.marker != null;
    _status = known ? ActivityStatus.stale : ActivityStatus.empty;
    // A refusal sets no wait, even with `Retry-After`, and settles only
    // what the refused read was to cover. A refresh asked since (a write
    // that applied while it was out) is still owed: after the relay's own
    // refusal, once discovery says it still offers `buzz_v1`
    // ([accessConfirmed]) or the next trigger, so a real 403 isn't asked
    // again first; after any other (a malformed page), at once. A second
    // refusal with nothing newer owed stops it.
    if (!isTransientActivityFailure(error)) {
      _retryAt = null;
      _failures = 0;
      if (_covers > _covered) _covered = _covers;
      if (error is BuzzV1Exception) {
        _awaitingAccess = true;
        _onRefused?.call();
      }
      return;
    }
    _failures++;
    final retryAt = clock.now().add(
      activityRetryDelay(_failures, _random, error),
    );
    _retryAt = retryAt;
    _relayAsked(error);
    // A bare 429 names no wait, but holds reads for its backoff all the
    // same, as it holds writes.
    if (activityRetryAsked(error)) _readAskedUntil = retryAt;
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

  Duration _relayWait() => _left(_askedUntil);

  /// How long reads wait: the relay's wait, or a bare 429's backoff on a
  /// read.
  Duration _readWait() {
    final relay = _relayWait();
    final read = _left(_readAskedUntil);
    return relay > read ? relay : read;
  }

  /// How long an owed refresh waits: for the relay, and for our own backoff
  /// after a failed read, which only a trigger cuts short.
  Duration _holdFor() {
    final wait = _readWait();
    final retry = _left(_retryAt);
    return wait > retry ? wait : retry;
  }

  static Duration _left(DateTime? until) {
    if (until == null) return Duration.zero;
    final left = until.difference(clock.now());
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
      if (_covers > _covered) _covered = _covers;
      _failures = 0;
      _retryAt = null;
      _status = ActivityStatus.ready;
      _listsApplied++;
      if (changed || _markerDue) _persist(changes);
      // Only the first answer can open the gate; later reads leave a paused
      // or backed-off queue alone.
      if (!_answered) {
        _answered = true;
        _queue.gateOpened();
      }
      return changed || before != _status;
    } on Object catch (error) {
      if (dropped()) return false;
      // Paused, or held by the relay's wait: the state stays as it was, a
      // fill not finished still loads, and the refresh is still owed.
      if (error is _Paused || error is _Held) return false;
      debugPrint('buzz_v1 activity read failed: $error');
      _failed(error);
      return before != _status;
    }
  }

  /// Reads while a refresh is owed and nothing holds it. Listeners hear only
  /// of a change: a `since` read that finds nothing new leaves [state] as it
  /// was.
  Future<void> _run() async {
    // A sync asked before [clear] reads nothing, as one in flight is dropped.
    final epoch = _epoch;
    await loaded;
    while (_mayRead && epoch == _epoch) {
      if (_status == ActivityStatus.empty) {
        _status = ActivityStatus.loading;
        _emit();
      }
      if (await _readAndApply()) _emit();
    }
  }

  bool get _mayRead =>
      _owed &&
      !_closed &&
      !_paused &&
      !_awaitingAccess &&
      _holdFor() == Duration.zero;

  /// Starts the read loop when a refresh is owed and nothing holds it, or
  /// wakes it when what holds it is over. Every wake comes here: a trigger,
  /// an applied write, a wait or backoff ending, a read loop finishing.
  void _pump() {
    _wake?.cancel();
    if (_closed || _paused || _awaitingAccess || !_owed) return;
    if (_reading != null) return;
    final hold = _holdFor();
    if (hold > Duration.zero) {
      _wake = Timer(hold, _pump);
      return;
    }
    final done = Completer<void>();
    _reading = done.future;
    unawaited(
      _run().whenComplete(() {
        _reading = null;
        done.complete();
        _pump();
      }),
    );
  }

  /// A write applied: the read that follows it brings the relay's rows. It
  /// waits out any backoff; while paused, the resume's trigger is the read.
  void _wantRefresh() {
    _wanted++;
    _pump();
  }

  /// Reads `since` (or page one with no marker), as a start, resume,
  /// reconnect or join asks. Concurrent calls share one read, plus one more
  /// after it when asked meanwhile. It reads at once after a failure of the
  /// network or the relay, since whatever called may mean they are back, but
  /// still waits out a wait the relay asked for (429, `Retry-After`).
  Future<void> sync() {
    _queue.trigger();
    if (_closed || _paused) return Future.value();
    _wanted++;
    _retryAt = null;
    _awaitingAccess = false;
    _pump();
    return _reading ?? Future.value();
  }

  /// Discovery after the relay refused a read says it still offers
  /// `buzz_v1`: a refresh asked while that read was out reads now.
  void accessConfirmed() {
    if (!_awaitingAccess) return;
    _awaitingAccess = false;
    _pump();
  }

  /// The app went to the background: no new request starts, and nothing
  /// wakes the read loop, though a wait or backoff still holds; marks not
  /// yet sent are held; a fill stopped part way keeps its rows and cursor.
  void pause() {
    _paused = true;
    _wake?.cancel();
  }

  /// Back in the foreground: held marks may go out again. It reads nothing
  /// itself: every resume ends in a [sync], which reads once for whatever
  /// is owed, a mark's follow-up included.
  void unpause() {
    if (!_paused) return;
    _paused = false;
    // A refusal's pause stays until the next trigger.
    _queue.gateOpened();
  }

  /// Access changed: forget the list, saved copy included, and every mark
  /// not yet answered (they complete as unknown). A read in flight is
  /// dropped when it lands, and the next read starts from page one. Whether
  /// the carryover and the heal ran is kept, saved too: they are already on
  /// the relay, and running them again would carry or heal stale unread.
  /// Only removing the community or account, which drops the saved record
  /// (see [removeOrphanActivityLists]), runs them again once it is back.
  /// That second carryover changes nothing on the relay, but the NIP-RS
  /// journal is not dropped with the record, so the second heal can mark
  /// through a row marked unread on the relay since its old reads.
  void clear() {
    _epoch++;
    _answered = false;
    _queue.drop();
    _resume = null;
    _fillDue = false;
    _list = _ActivityList();
    _echoed.clear();
    _covered = _wanted;
    _awaitingAccess = false;
    _status = ActivityStatus.empty;
    _storage.clear();
    _saveFlags();
    _failures = 0;
    _retryAt = null;
    _wake?.cancel();
    _emit();
  }

  @override
  void dispose() {
    if (_closed) return;
    _closed = true;
    _wake?.cancel();
    for (final gate in _gates) {
      gate.removeListener(_queue.gateOpened);
    }
    _queue.close();
    _storage.close();
    super.dispose();
  }
}
