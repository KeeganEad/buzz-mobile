import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../../read_state/read_state_format.dart' show threadContextKey;
import 'activity_api.dart';
import 'activity_store.dart';

/// The longest the heal waits before its first write, so installations
/// that upgrade together spread their bursts, as reconnects do.
const healJitter = Duration(seconds: 10);

/// The marks one pass sends before the `since` read that brings their
/// rows. The relay answers `reset` to a `since` read with more than 1,000
/// changed rows or 1 MiB: 450 thread rows with 256-character CJK previews
/// come to about 550 KB, which leaves room for other changes in the same
/// window.
const healPassIntents = 450;

const _backoffBase = Duration(seconds: 2);
const _backoffMax = Duration(minutes: 5);

/// What the heal reads of this device's NIP-RS state.
abstract interface class HealSource {
  /// NIP-RS has settled: its newest snapshot read succeeded, or the relay
  /// refused it for good. A failed read or a load still pending is not.
  bool get settled;

  /// The read positions this installation wrote itself, keyed as NIP-RS keys
  /// them (`<channel>`, `thread:<root>`); never a peer's merged in.
  Map<String, int> own();

  /// The hand-made unreads in force now, read once for a whole scan: the
  /// returned test says whether one is in force on the channel, or on the
  /// thread `rootId` in it.
  HandMarks marks();
}

/// Whether a hand-made unread is in force on a channel or a thread in it.
typedef HandMarks = bool Function(String channelId, String? rootId);

/// One `mark_through` per row the relay lists unread or muted (a mute hides
/// unread, and marking it reads its mentions) whose newest message this
/// device's own NIP-RS reads show read, and that has no hand-made unread in
/// force.
///
/// Only [HealSource.own] counts: a thread row needs its own `thread:` read,
/// never a channel-wide one. A tie heals, since NIP-RS stores a read as the
/// read message's own `created_at` and counts a message unread only when it
/// is later. The row's `preview.createdAt` is that clock; [ActivityRow.at]
/// is the relay's arrival time and is never compared.
///
/// Mobile marks a DM or Solo conversation read when it is opened, so its own
/// reads cover more of them than a channel's, and the heal clears more DM
/// rows than channel rows. That matches what mobile shows today.
///
/// At most [limit] intents, leaving out any whose [healKey] is in [skip].
List<ReadIntent> healIntents(
  Iterable<ActivityRow> rows,
  HealSource source, {
  Set<String> skip = const {},
  int? limit,
}) => [
  for (final (:intent, row: _) in healRows(
    rows,
    source,
    skip: skip,
    limit: limit,
  ))
    intent,
];

/// [healIntents] with each one's [ActivityRow.key]. A row in [held] (by
/// key) sends its held intent again, as it was, while the row still needs
/// one: listed unread or muted, with no hand-made unread in force. A held
/// row that no longer does is passed to [onDropped].
List<({String row, ReadIntent intent})> healRows(
  Iterable<ActivityRow> rows,
  HealSource source, {
  Map<String, ReadIntent> held = const {},
  void Function(String row)? onDropped,
  Set<String> skip = const {},
  int? limit,
}) {
  final own = source.own();
  final marked = source.marks();
  final slice = <({String row, ReadIntent intent})>[];
  for (final row in rows) {
    if (limit != null && slice.length >= limit) break;
    final ReadIntent? intent;
    if (held[row.key] case final kept?) {
      intent = _stillNeeded(row, marked) ? kept : null;
      if (intent == null) onDropped?.call(row.key);
    } else {
      intent = _intentFor(row, own, marked);
    }
    if (intent != null && !skip.contains(healKey(intent))) {
      slice.add((row: row.key, intent: intent));
    }
  }
  return slice;
}

bool _stillNeeded(ActivityRow row, HandMarks marked) =>
    (row.unread || row.muted) && !marked(row.channelId, row.rootId);

/// One heal mark's identity across passes: its target and message.
String healKey(ReadIntent intent) =>
    '${intent.channelId}\n${intent.rootId ?? ''}\n${intent.messageId}';

ReadIntent? _intentFor(
  ActivityRow row,
  Map<String, int> own,
  HandMarks marked,
) {
  final preview = row.preview;
  if (preview == null || !(row.unread || row.muted)) return null;
  final rootId = row.rootId;
  final read = own[rootId == null ? row.channelId : threadContextKey(rootId)];
  if (read == null || read < preview.createdAt) return null;
  if (marked(row.channelId, rootId)) return null;
  return ReadIntent.markThrough(row.channelId, preview.id, rootId: rootId);
}

/// The wait before retry [failures] (from 0): doubling from 2 s up to
/// 5 minutes, with jitter so many clients don't retry together.
Duration healBackoff(int failures, math.Random random) {
  final wait = math.min(
    _backoffMax.inMilliseconds,
    _backoffBase.inMilliseconds * (1 << math.min(failures, 20)),
  );
  return Duration(
    milliseconds: (wait * (0.5 + random.nextDouble() / 2)).round(),
  );
}

/// The one-time self-heal. After the carryover, a read made only in NIP-RS
/// (on a build that had not moved to the relay yet, or while this one
/// waited to) never reaches the relay, so its row stays unread there. On the
/// first start after this installation's carryover settled, [healIntents]
/// are sent as `mark_through` for each row's listed newest message, and the
/// heal is saved as done once every outcome is known.
///
/// The marks go out [activityMaxIntents] at a time, one request after
/// another, rows chosen again before each, so a row read or marked unread
/// since is left out. A slice is chosen only while no mark the person made
/// is pending: one made meanwhile goes out, and is answered, first. They
/// don't ask for the `since` read each applied write does: one read follows
/// each pass of up to [healPassIntents], and the next pass waits until a
/// read that covers it has applied. An intent whose outcome the relay named
/// is not sent again on a later pass. One the relay answered without an
/// outcome isn't resent in place, holding the person's marks behind it: a
/// later pass sends it again as it was, until its outcome is known or its
/// row no longer needs it.
///
/// Safe to call [run] on every trigger: one run at a time, none once
/// healed, and a run with an unknown outcome waits out a backoff and looks
/// again (a mark that landed meanwhile leaves its row read).
class ActivityHeal {
  ActivityHeal({
    required ActivityStore store,
    required HealSource source,
    math.Random? random,
  }) : _store = store,
       _source = source,
       _random = random ?? math.Random();

  final ActivityStore _store;
  final HealSource _source;
  final math.Random _random;
  Future<void>? _running;
  Timer? _waiting;
  bool _jittered = false;
  int _failures = 0;
  bool _closed = false;

  /// The intents whose outcome the relay named, by [healKey].
  final _settled = <String>{};

  /// The intents the relay answered without an outcome, by row key: sent
  /// again as they were, never replaced by a mark for a newer message.
  final _unresolved = <String, ReadIntent>{};

  /// The [ActivityStore.refresh] ticket of the last pass that applied a
  /// mark, until a list read that covers it has applied.
  int? _readOwed;

  /// The heal has not run, and can now: the carryover settled in an earlier
  /// start, a list read has answered this start, and NIP-RS has settled.
  bool get _due =>
      !_closed &&
      _store.carriedBefore &&
      !_store.healed &&
      _store.listLoaded &&
      _source.settled;

  Future<void> run() {
    if (_closed || _waiting != null) return Future.value();
    return _running ??= _attempt().whenComplete(() => _running = null);
  }

  Future<void> _attempt() async {
    if (!_due) return;
    if (!_jittered) {
      _jittered = true;
      return _later(
        Duration(
          milliseconds: (_random.nextDouble() * healJitter.inMilliseconds)
              .round(),
        ),
      );
    }
    var retry = true;
    try {
      retry = await _pass();
    } on Object catch (error) {
      // As an unknown outcome: back off and look again. Only the type is
      // logged, never what the source or a row held.
      debugPrint('buzz_v1 heal failed: ${error.runtimeType}');
    }
    if (retry) _later(healBackoff(_failures++, _random));
  }

  /// Passes until nothing is left to send: saves the heal as done when
  /// every outcome is known, and returns whether to try again later.
  Future<bool> _pass() async {
    while (true) {
      // A mark still in flight or owed a resend may leave its row read:
      // wait until the relay has answered it rather than count it done.
      if (_store.marksPending) return true;
      // A read held, refused or failed hasn't covered the last pass: back
      // off rather than put more than [healPassIntents] marks in one
      // `since` window.
      if (_readOwed case final ticket? when !_store.readCovered(ticket)) {
        // Asked again: a refusal or failure retired it, and one still held
        // reads once when the hold ends.
        final again = _readOwed = await _store.refresh();
        if (!_store.readCovered(again)) return true;
        if (!_due) return false;
      }
      _readOwed = null;
      if (_store.refreshOwed) return true;
      final (:full, :unknown, :held, :applied) = await _sendPass();
      // Waited for, so the next pass's writes come after it in the window
      // the next `since` read covers.
      if (applied) _readOwed = await _store.refresh();
      if (!_due) return false;
      if (unknown || held) return true;
      if (!full) break;
    }
    _store.settleHeal();
    return false;
  }

  /// Sends up to [healPassIntents] marks, a request at a time, stopping
  /// after a request that left a mark unknown, or before choosing a slice
  /// while a mark the person made is pending ([held]). [full] when it
  /// stopped at that limit, with rows perhaps left.
  Future<({bool full, bool unknown, bool held, bool applied})>
  _sendPass() async {
    final tried = Set.of(_settled);
    var sent = 0;
    var unknown = false;
    var held = false;
    var applied = false;
    while (sent < healPassIntents) {
      // Chosen from the rows as the person's mark leaves them, not before.
      if (_store.marksPending) {
        held = true;
        break;
      }
      final slice = healRows(
        _store.state.rows.values,
        _source,
        held: _unresolved,
        onDropped: _unresolved.remove,
        skip: tried,
        limit: math.min(activityMaxIntents, healPassIntents - sent),
      );
      if (slice.isEmpty) break;
      final outcomes = await _store.send(
        [for (final (:intent, row: _) in slice) intent],
        refresh: false,
        resendAnswered: false,
      );
      if (!_due) break;
      sent += slice.length;
      for (final (index, (:row, :intent)) in slice.indexed) {
        final key = healKey(intent);
        tried.add(key);
        final outcome = outcomes[index];
        if (outcome == IntentOutcome.unknown) {
          unknown = true;
          _unresolved[row] = intent;
          continue;
        }
        _unresolved.remove(row);
        _settled.add(key);
        applied |= outcome == IntentOutcome.applied;
      }
      // The relay left a mark unknown: send no more until it has answered.
      if (unknown) break;
    }
    return (
      full: sent >= healPassIntents,
      unknown: unknown,
      held: held,
      applied: applied,
    );
  }

  void _later(Duration wait) {
    if (_closed) return;
    _waiting = Timer(wait, () {
      _waiting = null;
      unawaited(run());
    });
  }

  void dispose() {
    _closed = true;
    _waiting?.cancel();
    _waiting = null;
  }
}
