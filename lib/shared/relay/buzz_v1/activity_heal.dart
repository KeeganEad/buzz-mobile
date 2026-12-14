import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../../read_state/read_state_format.dart' show threadContextKey;
import 'activity_api.dart';
import 'activity_backoff.dart';
import 'activity_store.dart';

/// The longest the heal waits before its first write, so installations
/// that upgrade together spread their bursts, as reconnects do.
const healJitter = Duration(seconds: 10);

/// What the heal reads of this device's NIP-RS state.
abstract interface class HealSource {
  /// NIP-RS has settled: its newest snapshot read succeeded, or the relay
  /// refused it for good. A failed read or a load still pending is not.
  bool get settled;

  /// The read positions this installation wrote itself, keyed as NIP-RS keys
  /// them (`<channel>`, `thread:<root>`); never a peer's merged in.
  Map<String, int> own();

  /// A hand-made unread is in force on the channel, or on the thread
  /// [rootId] in it.
  bool marked(String channelId, String? rootId);
}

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
List<ReadIntent> healIntents(Iterable<ActivityRow> rows, HealSource source) {
  final own = source.own();
  return [for (final row in rows) ?_intentFor(row, own, source)];
}

ReadIntent? _intentFor(
  ActivityRow row,
  Map<String, int> own,
  HealSource source,
) {
  final preview = row.preview;
  if (preview == null || !(row.unread || row.muted)) return null;
  final rootId = row.rootId;
  final read = own[rootId == null ? row.channelId : threadContextKey(rootId)];
  if (read == null || read < preview.createdAt) return null;
  if (source.marked(row.channelId, rootId)) return null;
  return ReadIntent.markThrough(row.channelId, preview.id, rootId: rootId);
}

/// The one-time self-heal. After the carryover, a read made only in NIP-RS
/// (on a build that had not moved to the relay yet, or while this one
/// waited to) never reaches the relay, so its row stays unread there. On the
/// first start after this installation's carryover settled, [healIntents]
/// are sent as `mark_through` for each row's listed newest message, and the
/// heal is saved as done once every outcome is known.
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
    if (retry) _later(oneTimeBackoff(_failures++, _random));
  }

  /// One pass: saves the heal as done when every outcome is known, and
  /// returns whether to try again later.
  Future<bool> _pass() async {
    // A mark still in flight or owed a resend may leave its row read:
    // wait until the relay has answered it rather than count it done.
    if (_store.marksPending) return true;
    final intents = healIntents(_store.state.rows.values, _source);
    final outcomes = await _store.send(intents);
    if (!_due) return false;
    if (outcomes.contains(IntentOutcome.unknown)) return true;
    _store.settleHeal();
    return false;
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
