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
import 'activity_client.dart';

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
    if (utf8.encode(raw).length > maxBytes) return clear();
    unawaited(_prefs.setString(_key, raw));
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
const _backoffBase = Duration(seconds: 1);
const _backoffMax = Duration(minutes: 5);

/// The longest `Retry-After` honoured, so a huge one can't overflow a timer.
const _retryAfterMax = Duration(hours: 1);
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

/// The saved list, parsed again as a relay page, or null when it is missing,
/// from another version, or unreadable: the next read is page one.
ActivityPage? _loadSaved(ActivityStorage storage) {
  try {
    final raw = storage.load();
    if (raw is! Map || raw['v'] != _savedVersion || raw['marker'] is! String) {
      return null;
    }
    return parseActivityPage({
      'rows': raw['rows'],
      'totals': raw['totals'],
      'marker': raw['marker'],
    });
  } on FormatException {
    return null;
  }
}

/// One community's `/buzz/v1` activity list for one person, following
/// block/buzz `docs/buzz-v1-activity.md` "What a client does": page one
/// fills the list, a `since` read keeps it current, and the list and marker
/// survive restarts so a start is a `since` read. Read only: marks arrive
/// in a later change.
class ActivityStore extends ChangeNotifier {
  ActivityStore({
    required ActivityRead read,
    required ActivityStorage storage,
    math.Random? random,
  }) : _read = read,
       _storage = storage,
       _random = random ?? math.Random() {
    final saved = _loadSaved(storage);
    _list = _ActivityList(saved);
    _status = saved == null ? ActivityStatus.empty : ActivityStatus.ready;
  }

  final ActivityRead _read;
  final ActivityStorage _storage;
  final math.Random _random;
  late _ActivityList _list;
  late ActivityStatus _status;
  ActivityState? _state;
  int _failures = 0;
  DateTime? _retryAt;
  Timer? _retryTimer;
  Future<void>? _reading;
  bool _again = false;
  bool _closed = false;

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

  void _emit() {
    _state = null;
    if (!_closed) notifyListeners();
  }

  void _persist() {
    if (_closed || _list.marker == null) return;
    _storage.save(_list.toSaved());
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

  /// Exponential backoff with jitter, or the relay's `Retry-After` when
  /// that is longer.
  Duration _retryDelay(Object error) {
    final exponent = math.min(_failures - 1, 20);
    final backoff = math.min(
      _backoffMax.inMilliseconds,
      _backoffBase.inMilliseconds * (1 << exponent),
    );
    final jittered = (backoff * (0.5 + _random.nextDouble() / 2)).round();
    final asked = error is BuzzV1Exception
        ? math.min(
            error.retryAfter?.inMilliseconds ?? 0,
            _retryAfterMax.inMilliseconds,
          )
        : 0;
    return Duration(milliseconds: math.max(asked, jittered));
  }

  /// A failure that may clear by itself: the network, a timeout (including
  /// 408), the relay busy (429) or failing (5xx). Any other refusal or a
  /// malformed answer won't, so it waits for the next start, resume,
  /// reconnect or join instead.
  static bool _transient(Object error) => switch (error) {
    BuzzV1Exception(:final status) =>
      status == 408 || status == 429 || status >= 500,
    FormatException() => false,
    _ => true,
  };

  void _failed(Object error) {
    final known = _list.rows.isNotEmpty || _list.marker != null;
    _status = known ? ActivityStatus.stale : ActivityStatus.empty;
    _retryTimer?.cancel();
    // A refusal sets no wait, even with `Retry-After`: the next start,
    // foreground, reconnect or join is what reads again, and access that
    // came back is read at once.
    if (!_transient(error)) {
      _retryAt = null;
      _failures = 0;
      return;
    }
    _failures++;
    final wait = _retryDelay(error);
    _retryAt = clock.now().add(wait);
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
      _status = ActivityStatus.ready;
      if (changed || _markerDue) _persist();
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

  /// Reads `since` (or page one with no marker). Concurrent calls share one
  /// read, plus one more after it when asked meanwhile. Waits out a backoff.
  Future<void> sync() {
    final retryAt = _retryAt;
    if (_closed || (retryAt != null && clock.now().isBefore(retryAt))) {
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
      }),
    );
    return done.future;
  }

  /// Access changed: forget the list, saved copy included. A read in flight
  /// is dropped when it lands, and the next read starts from page one.
  void clear() {
    _epoch++;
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
    super.dispose();
  }
}
