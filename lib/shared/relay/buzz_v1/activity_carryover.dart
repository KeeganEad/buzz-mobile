import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'activity_api.dart';
import 'activity_backoff.dart';
import 'activity_store.dart';

/// How a member channel the list shows looks under NIP-RS now.
@immutable
class CarryChannel {
  const CarryChannel({
    required this.id,
    required this.dm,
    this.rowUnread = false,
    this.attention = false,
    this.forced = false,
    this.unreadThreads = const {},
    this.reopened = false,
  });

  final String id;
  final bool dm;

  /// The row shows unread messages (bold), as the channel list does: a
  /// hand-made unread bolds it too.
  final bool rowUnread;

  /// An unread mention, DM message or followed thread reply (the dot).
  final bool attention;

  /// Marked unread by hand: the channel, or a message in it.
  final bool forced;

  /// Roots with stored read evidence or a live Activity override.
  final Set<String> unreadThreads;

  /// Activity reopened the conversation even if NIP-RS has no position.
  final bool reopened;
}

/// What NIP-RS holds and shows, read when the carryover asks.
@immutable
class CarryInputs {
  const CarryInputs({
    required this.contexts,
    required this.overridden,
    required this.channels,
  });

  /// NIP-RS read positions as loaded, keyed `<channel>` or `thread:<root>`.
  final Map<String, int> contexts;

  /// Channels with a synced unread in force.
  final Set<String> overridden;

  final List<CarryChannel> channels;
}

/// What the carryover reads of this device.
abstract interface class CarryoverSource {
  /// Muted conversations, or null until the mute preferences are known.
  Set<String>? muted();

  /// A complete channel list read has confirmed membership this session,
  /// so [inputs] lists the channels the person is in, not a saved copy.
  bool get confirmed;

  /// The unread history read since connecting covers every member channel,
  /// so a channel that shows no unread has none.
  bool get evidenceReady;

  /// Neither NIP-RS nor Activity stores any state, so nothing can be
  /// carried, whatever the evidence shows. Read from stored markers alone, as it is
  /// asked on every pass while the unread history is incomplete: never by
  /// walking the channel list's unread events, as [inputs] does.
  bool get storesNothing;

  /// What NIP-RS holds and shows. Walks every member channel's unread
  /// events, so the carryover reads it once per store, to build the carries.
  CarryInputs inputs();
}

const _conversationKinds = [
  ActivityRowKind.channel,
  ActivityRowKind.dm,
  ActivityRowKind.solo,
];

bool _listed(Map<String, ActivityRow> rows, String channelId) =>
    _conversationKinds.any(
      (kind) => rows.containsKey(activityRowKey(kind, channelId)),
    );

/// A channel with no stored state shows unread under NIP-RS, and must never
/// be carried.
bool _channelStored(CarryInputs inputs, String channelId) =>
    inputs.contexts.containsKey(channelId) ||
    inputs.overridden.contains(channelId);

/// Whether the row shows unread under NIP-RS. A muted channel's plain
/// unread hides; its mentions and a DM's messages don't.
bool _rowUnread(CarryChannel channel, bool muted) =>
    channel.forced ||
    ((channel.rowUnread || channel.attention) &&
        (channel.dm || !muted || channel.attention));

/// A thread and its parent can both be unread. Match each independently.
List<ReadIntent> carryIntents(
  CarryInputs inputs,
  Set<String> muted,
  Map<String, ActivityRow> rows,
) => [
  for (final channel in inputs.channels) ...[
    if (_listed(rows, channel.id) &&
        (channel.reopened ||
            (_channelStored(inputs, channel.id) &&
                _rowUnread(channel, muted.contains(channel.id)))))
      ReadIntent.carryUnread(channel.id),
    for (final root in channel.unreadThreads)
      if (rows[activityRowKey(ActivityRowKind.thread, root)]?.channelId ==
          channel.id)
        ReadIntent.carryUnread(channel.id, rootId: root),
  ],
];

// Keep existing channel keys. Neither validated identifier admits a colon.
String _carryKey(ReadIntent intent) => intent.rootId == null
    ? intent.channelId
    : '${intent.channelId}:${intent.rootId}';

ReadIntent _restoreCarry(String key) {
  final separator = key.indexOf(':');
  return separator < 0
      ? ReadIntent.carryUnread(key)
      : ReadIntent.carryUnread(
          key.substring(0, separator),
          rootId: key.substring(separator + 1),
        );
}

/// `set_state muted` for each conversation muted here that the relay lists
/// and doesn't show muted yet.
List<ReadIntent> muteIntents(
  Set<String> muted,
  Map<String, ActivityRow> rows,
) => [
  for (final row in rows.values)
    if (row.kind != ActivityRowKind.thread &&
        muted.contains(row.channelId) &&
        !row.muted)
      ReadIntent.setState(row.channelId, muted: true),
];

/// Why an attempt stopped short of settling the carryover.
enum _Stop {
  /// Waiting for a trigger: the list, NIP-RS, the mutes or the roster.
  waiting,

  /// An outcome stayed unknown, or a flag failed to save: back off and try
  /// again.
  unknown,

  /// The unread history isn't complete yet: back off and look again.
  evidence,
}

/// One-time move from NIP-RS per docs/buzz-v1-activity.md. Apply the
/// current mutes first when supported. Once the roster and history are ready, freeze the
/// unread conversations and threads. Checkpoint each response before retrying only
/// unknown outcomes or sending another batch. A failed save retries first.
class ActivityCarryover {
  ActivityCarryover({
    required ActivityStore store,
    required Future<List<IntentOutcome>> Function(List<ReadIntent>) send,
    this.canTransfer,
    required CarryoverSource source,
    this.onCompleted,
    required ValueListenable<bool> settled,
    math.Random? random,
  }) : _send = send,
       _store = store,
       _source = source,
       _settled = settled,
       _random = random ?? math.Random() {
    _store.muteEdits?.addListener(_editAdded);
  }

  void _editAdded() => unawaited(run());

  bool carryStateAdvertised = false;
  final ActivityStore _store;
  final Future<List<IntentOutcome>> Function(List<ReadIntent>) _send;
  final bool Function()? canTransfer;
  Future<List<IntentOutcome>> send(List<ReadIntent> batch) async {
    final result = await _send(batch);
    // During rollout an older replica can reject a protected import.
    // Retry the same operands with normal backoff, never as set_state.
    final outcomes = batch.first.type == ReadIntentType.carryState
        ? [
            for (final outcome in result)
              outcome == IntentOutcome.invalid
                  ? IntentOutcome.unknown
                  : outcome,
          ]
        : result;
    if (outcomes.isNotEmpty && !outcomes.contains(IntentOutcome.unknown)) {
      _failures = 0;
    }
    return outcomes;
  }

  // Only an unsent import may be replanned. Once a request could have
  // reached the relay, retries must resolve those exact operands first.
  Set<String>? _newImport;
  bool _importing = false;
  bool _withheld = false;

  bool get _matchesImport {
    final current = _readyMutes;
    return current != null &&
        (_newImport == null || setEquals(_newImport, current));
  }

  bool allowDispatch() {
    if (_store.carried) return true;
    if (!_importing && (!_deferred || _unreadsSaved)) return _ready;
    // A pending import can coexist with unread and explicit writes.
    // Only the import needs the extension on this connection.
    if (_importing && !carryStateAdvertised) return false;
    if (!_matchesImport) return false;
    _newImport = null;
    return true;
  }

  // A timeout obtaining credentials can expire the request before the
  // hosted client even asks for permission to send it.
  void transferFailed() {
    if (_newImport != null) _withheld = true;
  }

  final VoidCallback? onCompleted;
  final CarryoverSource _source;

  /// Migration waits while NIP-RS reloads.
  final ValueListenable<bool> _settled;
  final math.Random _random;
  Future<void>? _running;
  Timer? _waiting;
  bool _waitingForEvidence = false;
  int _failures = 0;
  int _unready = 0;
  bool _closed = false;
  bool _drainRequested = false;

  late final _journal = _store.migrationJournal;
  // For carry_state, applied can mean a newer choice won. These channels
  // may only be reversed with another protected import, never a live edit.
  late final _owned = Set<String>.from(_journal['owned'] ?? []);
  late final _pending = Map<String, bool>.from(_journal['pending'] ?? {});
  late final _known = Map<String, bool>.from(_journal['known'] ?? {});
  late Set<String>? _plan = _journal['plan'] == null
      ? _store.muteEdits?.cutoff?.toSet()
      : Set<String>.from(_journal['plan']);
  late bool _deferred = _journal['deferred'] == true;
  // A cutoff restored from SQLite is not a completed journal checkpoint.
  late bool _unreadsSaved = switch (_journal['plan']) {
    [] => true,
    _ => false,
  };
  bool _dirty = false;
  Future<bool> _checkpoint() async {
    _dirty = true;
    final saved = await _store.checkpoint(
      jsonEncode({
        if (_pending.isNotEmpty || _known.isNotEmpty) 'carryState': true,
        if (_deferred) 'deferred': true,
        'owned': _owned.toList(),
        'pending': _pending,
        'known': _known,
        if (_plan != null) 'plan': _plan!.toList(),
      }),
    );
    if (saved) _unreadsSaved = _plan?.isEmpty == true;
    _dirty = !saved;
    return saved;
  }

  /// The mutes, once the carryover can run; null until then, and for good
  /// while the store's flags can't be read: they may say it has run.
  Set<String>? get _readyMutes {
    if (!_ready || !_store.flagsKnown || _store.carried) return null;
    return _source.muted();
  }

  /// Recovery and resume can interrupt evidence waits only. They must never
  /// shorten a failed write's backoff or a wait requested by the relay.
  void evidenceChanged() {
    if (_closed || !_waitingForEvidence) return;
    _waiting?.cancel();
    _waiting = null;
    _waitingForEvidence = false;
    unawaited(run());
  }

  Future<void> run() {
    if (_closed || (_store.carried && _store.muteEdits?.hasWork != true)) {
      return Future.value();
    }
    if (_waiting != null) return Future.value();
    // A reconnect can arrive as the offline attempt finishes. Coalesce it
    // with edits received during the attempt and recheck pending work once.
    final running = _running;
    if (running != null) {
      _drainRequested = true;
      return running;
    }
    return _running = _attempt().whenComplete(() {
      _running = null;
      if (_drainRequested) {
        _drainRequested = false;
        if (!_store.carried || _store.muteEdits?.hasWork == true) {
          unawaited(run());
        }
      }
    });
  }

  Future<void> _attempt() async {
    _Stop? stop;
    try {
      stop = await _move();
    } on Object catch (error) {
      // As an unknown outcome. Only the type is logged.
      debugPrint('buzz_v1 carryover failed: ${error.runtimeType}');
      stop = _Stop.unknown;
    }
    switch (stop) {
      case null:
        _failures = 0;
        return;
      case _Stop.waiting:
        // A relay deadline expires without a connection or lifecycle event.
        final wait = _store.remainingWait;
        if (wait != null && !_store.paused) _later(wait);
        return;
      case _Stop.unknown:
        _later(oneTimeBackoff(_failures++, _random));
      case _Stop.evidence:
        _waitingForEvidence = true;
        _later(oneTimeBackoff(_unready - 1, _random));
    }
  }

  // A refusal blocks new sends but does not undo a write already applied.
  // A clear or disposal retires the identity that submitted the write.
  bool get _ready =>
      !_closed &&
      !_store.paused &&
      _settled.value &&
      _store.listLoaded &&
      (canTransfer?.call() ?? true);

  /// One pass. Null when the carryover settled.
  Future<_Stop?> _move() async {
    if (_dirty && !await _checkpoint()) return _Stop.unknown;
    if (_store.carried) return _drainEdits();
    final edits = _store.muteEdits;
    if (edits != null && !await edits.flush()) return _Stop.unknown;
    if (_plan != null && (!_deferred || !_unreadsSaved)) {
      return _ready ? _finishPlan() : _Stop.waiting;
    }
    while (true) {
      final current = _readyMutes;
      if (current == null) {
        // A possibly sent import still has priority while advertised.
        if (carryStateAdvertised && _pending.isNotEmpty) return _Stop.waiting;
        if (_ready && _deferred && _unreadsSaved) return _drainEdits();
        return _Stop.waiting;
      }
      final muted = Set.of(current);
      // Replay unresolved writes before reversing them. An already-muted
      // relay row alone never gives this installation ownership.
      final fresh = _pending.isEmpty;
      if (fresh) {
        for (final intent in muteIntents(muted, _store.state.rows)) {
          final id = intent.channelId;
          if (!_owned.contains(id) && _known[id] != true) _pending[id] = true;
        }
        for (final id in muted) {
          if (_known[id] == false) _pending[id] = true;
        }
        for (final id in _owned.difference(muted)) {
          if (_known[id] != false) _pending[id] = false;
        }
        // Journal only the batch that might be sent. Later batches are
        // recalculated from current mutes after the first answer.
        var count = 0;
        _pending.removeWhere((_, _) => ++count > activityMaxIntents);
      }
      if (_pending.isNotEmpty) {
        // Never upgrade a passive preference to an explicit choice.
        // Leave nothing unsent in the journal during a support gap.
        if (!carryStateAdvertised) {
          if (fresh) _pending.clear();
          if (_plan != null) return _drainEdits();
          if (!_deferred) {
            // Save the order before a tap can persist a fallback cutoff.
            _deferred = true;
            if (!await _checkpoint()) return _Stop.unknown;
            continue;
          }
          return _snapshot(muted);
        }
        if (!await _checkpoint()) {
          if (fresh) _pending.clear();
          return _Stop.unknown;
        }

        final writes = [
          for (final e in _pending.entries.take(activityMaxIntents))
            ReadIntent.carryState(e.key, muted: e.value),
        ];
        final access = _store.access;
        _newImport = fresh ? muted : null;
        _withheld = !carryStateAdvertised || !_matchesImport;
        final List<IntentOutcome> outcomes;
        try {
          _importing = true;
          outcomes = _withheld ? const [] : await send(writes);
        } finally {
          _importing = false;
          _newImport = null;
        }
        if (_closed || access != _store.access) return _Stop.waiting;
        if (_withheld) {
          if (fresh) {
            _pending.clear();
            if (!await _checkpoint()) return _Stop.unknown;
          }
          if (outcomes.isNotEmpty) return _Stop.unknown;
          continue;
        }
        for (var i = 0; i < writes.length; i++) {
          if (outcomes[i] == IntentOutcome.unknown) continue;
          final id = writes[i].channelId;
          final target = _pending.remove(id);
          if (target == null) continue;
          _known[id] = target;
          if (outcomes[i] != IntentOutcome.applied) continue;
          if (target) {
            _owned.add(id);
          } else {
            _owned.remove(id);
          }
        }
        if (!await _checkpoint() || outcomes.contains(IntentOutcome.unknown)) {
          return _Stop.unknown;
        }
        if (_pending.isNotEmpty) continue;
        if (setEquals(muted, _source.muted()) &&
            !_store.mutesMoved &&
            !await _store.settleMutes()) {
          return _Stop.unknown;
        }
        continue;
      }
      if (!_store.mutesMoved) {
        if (!await _store.settleMutes()) return _Stop.unknown;
        continue;
      }
      _deferred = false;
      return _plan == null ? _snapshot(muted) : _finishPlan();
    }
  }

  Future<_Stop?> _snapshot(Set<String> muted) async {
    if (!_source.confirmed) return _Stop.waiting;
    if (!_evidenceReady()) return _Stop.evidence;
    _plan = {
      for (final intent in carryIntents(
        _source.inputs(),
        muted,
        _store.state.rows,
      ))
        _carryKey(intent),
    };
    final edits = _store.muteEdits;
    if (edits != null && !await edits.freeze(_plan!.toList())) {
      return _Stop.unknown;
    }
    if (!_ready) return _Stop.waiting;
    return _finishPlan();
  }

  /// Decided: freeze unread decisions once. Later mute changes are ordered
  /// writes and never cause a second scan of the old unread history.
  Future<_Stop?> _finishPlan() async {
    if (!await _checkpoint()) return _Stop.unknown;
    _store.muteEdits?.cutoff = null;
    final remaining = _plan!;
    while (remaining.isNotEmpty) {
      if (_deferred ? _readyMutes == null : !_ready) return _Stop.waiting;
      final writes = [
        for (final id in remaining.take(activityMaxIntents)) _restoreCarry(id),
      ];
      final access = _store.access;
      final answers = await send(writes);
      if (_closed || access != _store.access) return _Stop.waiting;
      for (var i = 0; i < writes.length; i++) {
        if (answers[i] != IntentOutcome.unknown) {
          remaining.remove(_carryKey(writes[i]));
        }
      }
      if (!await _checkpoint() || answers.contains(IntentOutcome.unknown)) {
        return _Stop.unknown;
      }
    }
    if (!_ready) return _Stop.waiting;
    if (_deferred) {
      // An empty saved plan completes unread transfer across restarts.
      // A later protected import cannot override an explicit edit.
      if (carryStateAdvertised) _drainRequested = true;
      return _drainEdits();
    }
    if (!await _store.settleCarryover()) return _Stop.unknown;
    onCompleted?.call();
    return _drainEdits();
  }

  Future<_Stop?> _drainEdits() async {
    final edits = _store.muteEdits;
    if (edits == null) return null;
    while (edits.hasWork) {
      if (!_ready) return _Stop.waiting;
      final batch = await edits.savedBatch();
      if (batch.isEmpty) {
        if (edits.hasWork) return _Stop.unknown;
        break;
      }
      if (!_ready) return _Stop.waiting;
      final access = _store.access;
      // A mark closes unread carryover for the entire account.
      if (!_store.carried && !_unreadsSaved) return _Stop.waiting;
      final answer = await send(batch);
      if (_closed || access != _store.access) return _Stop.waiting;
      if (!await edits.checkpointBatch(batch, answer) ||
          answer.contains(IntentOutcome.unknown)) {
        return _Stop.unknown;
      }
    }

    return null;
  }

  /// Never commit a partial history as a completed migration.
  bool _evidenceReady() {
    final ready = _source.storesNothing || _source.evidenceReady;
    _unready = ready ? 0 : _unready + 1;
    return ready;
  }

  void _later(Duration wait) {
    if (_closed) return;
    _waiting = Timer(wait, () {
      _waitingForEvidence = false;
      _waiting = null;
      unawaited(run());
    });
  }

  void dispose() {
    _store.muteEdits?.removeListener(_editAdded);
    _closed = true;
    _waiting?.cancel();
    _waiting = null;
  }
}
