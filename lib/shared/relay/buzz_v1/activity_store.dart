import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../theme/theme_provider.dart' show savedPrefsProvider;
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

/// Where one community's list and marker survive restarts.
abstract interface class ActivityStorage {
  /// Names the record, so a settled carryover is known across the stores one
  /// process builds over it.
  String get scope;

  Object? load();
  void save(Object value);
  void clear();
}

const _keyPrefix = 'buzz.activity.v2';

/// The most a saved list may take in preferences, which load whole at every
/// start. A longer list isn't saved, and the next start reads page one.
const maxActivitySavedBytes = 1024 * 1024;

/// The saved list's key: one per person per relay, as the relay keeps one
/// list per person. `wss://` folds to `https://` as in [RelayConfig.baseUrl],
/// so a community stored either way has one key.
String activityStorageKey(String pubkey, String relayUrl) {
  final relay = normalizeCommunityRelayUrl(
    RelayConfig(baseUrl: normalizeCommunityRelayUrl(relayUrl)).baseUrl,
  );
  return '$_keyPrefix:${pubkey.toLowerCase()}:${Uri.encodeComponent(relay)}';
}

/// Deletes every saved list whose key isn't in [retained]: those of
/// communities removed and accounts signed out.
Future<void> removeOrphanActivityLists(
  SharedPreferences prefs,
  Set<String> retained,
) => Future.wait([
  for (final key in prefs.getKeys())
    if (key.startsWith('$_keyPrefix:') && !retained.contains(key))
      prefs.remove(key),
]);

/// Preferences for saved lists, or null where none were provided (isolated
/// tests): nothing to read, write or remove.
final activityPrefsProvider = Provider<SharedPreferences?>((ref) {
  try {
    return ref.watch(savedPrefsProvider);
  } catch (_) {
    // The unprovided override throws, wrapped by Riverpod.
    return null;
  }
});

/// [SharedPreferences] under [activityStorageKey]. Rows are saved without
/// preview text, which this client never parses.
class PrefsActivityStorage implements ActivityStorage {
  PrefsActivityStorage(
    this._prefs,
    this._key, {
    this.maxBytes = maxActivitySavedBytes,
  });

  final SharedPreferences _prefs;
  final String _key;
  final int maxBytes;

  @override
  String get scope => _key;

  @override
  Object? load() {
    final raw = _prefs.getString(_key);
    if (raw == null) return null;
    try {
      return jsonDecode(raw);
    } on FormatException {
      return null;
    }
  }

  @override
  void save(Object value) {
    final raw = jsonEncode(value);
    if (utf8.encode(raw).length <= maxBytes) {
      return unawaited(_prefs.setString(_key, raw));
    }
    // Too long to keep the list, but not the one-time flags: forgetting
    // those would run the carryover or the heal again.
    final flags = value is Map ? _onlyFlags(value) : null;
    if (flags == null) return clear();
    unawaited(_prefs.setString(_key, jsonEncode(flags)));
  }

  @override
  void clear() => unawaited(_prefs.remove(_key));
}

/// The list read: page one, the page after `before`, or changes `since`.
typedef ActivityRead =
    Future<ActivityPage> Function({String? since, String? before});

/// The first-page fill stops after this many pages; a list this long is
/// still useful, and `since` keeps what it holds current.
const activityFillPages = 20;
const _markerSaveInterval = Duration(days: 1);
const _savedVersion = 1;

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

  Map<String, Object?> toSaved() => {
    'v': _savedVersion,
    'marker': marker,
    'rows': [for (final row in rows.values) row.toWire()],
    'totals': totals?.toWire(),
  };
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

  _Flags.fromSaved(Map<Object?, Object?> saved)
    : mutesMoved = saved['mutesMoved'] == true,
      carried = saved['carried'] == true,
      healed = saved['healed'] == true;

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

  Map<String, Object?> toSaved() => {
    'mutesMoved': mutesMoved,
    'carried': carried,
    'healed': healed,
  };
}

/// What was saved: the list (null when missing, from another version or
/// unreadable, so the next read is page one) and the one-time flags.
typedef _Saved = ({ActivityPage? page, _Flags flags});

const _nothingSaved = (page: null, flags: _Flags());

_Saved _loadSaved(ActivityStorage storage) {
  final raw = storage.load();
  if (raw is! Map || raw['v'] != _savedVersion) return _nothingSaved;
  ActivityPage? page;
  try {
    if (raw['marker'] is String) {
      page = parseActivityPage({
        'rows': raw['rows'],
        'totals': raw['totals'],
        'marker': raw['marker'],
      });
    }
  } on FormatException {
    page = null;
  }
  return (page: page, flags: _Flags.fromSaved(raw));
}

/// [saved] reduced to its flags, or null when none is set.
Map<String, Object?>? _onlyFlags(Map<Object?, Object?> saved) {
  final flags = _Flags.fromSaved(saved);
  return flags.any ? {'v': _savedVersion, ...flags.toSaved()} : null;
}

/// One community's `/buzz/v1` activity list for one person, following
/// block/buzz `docs/buzz-v1-activity.md` "What a client does": page one
/// fills the list, a `since` read keeps it current, and the list and marker
/// survive restarts so a start is a `since` read. [send] queues read-state
/// marks, which go out once a list read has answered, every one of [gates]
/// is true and the carryover has settled; [carry] queues the carryover's own
/// intents, which go ahead of them and wait only for the first two.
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
    final saved = _loadSaved(storage);
    _list = _ActivityList(saved.page);
    _status = saved.page == null ? ActivityStatus.empty : ActivityStatus.ready;
    _flags = saved.flags;
    carriedBefore =
        saved.flags.carried && !_carriedThisProcess.contains(storage.scope);
    _queue = ActivityIntentQueue(
      write: write,
      isOpen: ({required carry}) =>
          _answered &&
          _gates.every((gate) => gate.value) &&
          (carry || _flags.carried || !awaitCarryover),
      onRows: _applyEchoed,
      onApplied: () => unawaited(_sync(trigger: false)),
      onRefused: () => _onRefused?.call(),
      retryDelay: (failures, error) =>
          activityRetryDelay(failures, _random, error),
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
  late _ActivityList _list;
  late ActivityStatus _status;
  ActivityState? _state;
  int _failures = 0;
  DateTime? _retryAt;

  /// The wait [_retryAt] ends came from the relay (429 or `Retry-After`).
  bool _retryAsked = false;
  Timer? _retryTimer;
  Future<void>? _reading;
  bool _again = false;
  bool _closed = false;

  /// A list read has answered since this store was made or last cleared:
  /// the relay has begun tracking unreads, and its rows are no longer only
  /// the saved copy.
  bool _answered = false;

  /// The one-time steps settled on this installation: mutes moved, the
  /// carryover from NIP-RS, the heal.
  late _Flags _flags;

  /// When this run last saved the list; null before its first save.
  DateTime? _savedAt;

  /// Bumped by [clear], so a read begun before it is dropped when it lands.
  int _epoch = 0;

  /// The carryover had settled when this store was made, and in an earlier
  /// start of the app, not this process (even by another store).
  late final bool carriedBefore;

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
    _queue.gateChanged();
  }

  /// Every mute the carryover sent has a known outcome.
  void settleMutes() => _setFlags(const _Flags(mutesMoved: true));

  /// The heal's outcome is known for every mark it sent.
  void settleHeal() => _setFlags(const _Flags(healed: true));

  void _setFlags(_Flags set) {
    final next = _flags.merge(set);
    if (_closed || next == _flags) return;
    _flags = next;
    _persist();
  }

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

  /// As [send], for the carryover's own `set_state` and `carry_unread`
  /// intents: these go ahead of every mark from [send], and don't wait for
  /// the carryover to settle.
  Future<List<IntentOutcome>> carry(List<ReadIntent> intents) =>
      _queue.send(intents, carry: true);

  /// The relay's current rows for applied targets, as a write echoed them.
  void _applyEchoed(List<ActivityRow> rows) {
    if (_closed) return;
    var changed = false;
    for (final row in rows) {
      if (_list.rows[row.key] == row) continue;
      _list.rows[row.key] = row;
      changed = true;
    }
    if (!changed) return;
    _persist();
    _emit();
  }

  void _emit() {
    _state = null;
    if (!_closed) notifyListeners();
  }

  void _persist() {
    if (_closed) return;
    if (_list.marker == null) return _saveFlags();
    _storage.save({..._list.toSaved(), ..._flags.toSaved()});
    _savedAt = clock.now();
  }

  /// With no list to save, the flags alone.
  void _saveFlags() {
    final flags = _onlyFlags(_flags.toSaved());
    if (flags != null) _storage.save(flags);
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

  /// Page one and its followers into a fresh list. Stops paging once
  /// [dropped]: nothing would keep what the rest returned.
  Future<_ActivityList> _fill(bool Function() dropped) async {
    var page = await _read();
    final list = _ActivityList(page);
    for (
      var pages = 1;
      page.next != null && pages < activityFillPages && !dropped();
      pages++
    ) {
      page = await _read(before: page.next);
      list.apply(page, keepMeta: true);
    }
    return list;
  }

  /// The list after one read, and whether its rows or totals changed:
  /// [list] with a `since` page applied, or a fresh one from page one.
  Future<({_ActivityList list, bool changed})> _readOnce(
    _ActivityList list,
    bool Function() dropped,
  ) async {
    if (list.marker case final marker?) {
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
    _retryAsked = activityRetryAsked(error);
    _retryTimer = Timer(wait, () {
      _retryAt = null;
      unawaited(sync());
    });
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
      if (changed || _markerDue) _persist();
      _answered = true;
      _queue.gateChanged();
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
    final waiting =
        retryAt != null &&
        clock.now().isBefore(retryAt) &&
        (!trigger || _retryAsked);
    if (_closed || waiting) return Future.value();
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
      }),
    );
    return done.future;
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
    _list = _ActivityList();
    _status = ActivityStatus.empty;
    _storage.clear();
    _saveFlags();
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
    super.dispose();
  }
}
