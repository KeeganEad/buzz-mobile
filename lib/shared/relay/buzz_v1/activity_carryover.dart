import 'dart:async';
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

  /// NIP-RS stores no read position or unread at all, so nothing can be
  /// carried, whatever the evidence shows. Read from NIP-RS alone, as it is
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

/// One `carry_unread` per channel or DM the relay lists that NIP-RS shows
/// unread with stored state. Threads are not carried yet: their rule waits
/// for a follow-up.
List<ReadIntent> carryIntents(
  CarryInputs inputs,
  Set<String> muted,
  Map<String, ActivityRow> rows,
) => [
  for (final channel in inputs.channels)
    if (_listed(rows, channel.id) &&
        _channelStored(inputs, channel.id) &&
        _rowUnread(channel, muted.contains(channel.id)))
      ReadIntent.carryUnread(channel.id),
];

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

/// Each step's intents are sent this many times per pass, resending only
/// those with an unknown outcome, before the carryover backs off.
const _attempts = 3;

/// How many attempts in a row the carryover waits for the unread history
/// before carrying what it shows. Until it settles every mark is held, so
/// history that can't complete must not hold them for good: with the
/// backoff this is about 7 to 13 minutes.
const carryEvidenceAttempts = 10;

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

/// The one-time move from NIP-RS to the relay's read state, per block/buzz
/// `docs/buzz-v1-activity.md` "Moving over from NIP-RS": mutes first (one
/// `set_state` each), then one `carry_unread` per channel or DM NIP-RS
/// shows unread.
/// Every other mark waits in the store until both have a known outcome for
/// every intent and the flag saying so is saved.
///
/// A pass after a backoff resends only the intents whose outcome is still
/// unknown, with the same operands, as the relay doc asks: the carries are
/// listed once and kept, and the mutes are listed afresh (they can change
/// here meanwhile) less those already known. A pass whose flag failed to
/// save sends nothing and saves again.
///
/// It runs once the list has answered this start, NIP-RS has settled, the
/// mutes are known and the roster is confirmed, and once the unread history
/// is complete (or has stayed incomplete for [carryEvidenceAttempts]
/// attempts). Safe to call [run] on every trigger: one run at a time, none
/// once carried, and a run that stopped short waits out a backoff.
class ActivityCarryover {
  ActivityCarryover({
    required ActivityStore store,
    required CarryoverSource source,
    required ValueListenable<bool> settled,
    math.Random? random,
  }) : _store = store,
       _source = source,
       _settled = settled,
       _random = random ?? math.Random();

  final ActivityStore _store;
  final CarryoverSource _source;

  /// Whether NIP-RS has settled, now. Followed live, unlike the marks'
  /// gate: while NIP-RS reloads, what it shows is not what it holds.
  final ValueListenable<bool> _settled;
  final math.Random _random;
  Future<void>? _running;
  Timer? _waiting;
  int _failures = 0;
  int _unready = 0;
  bool _closed = false;

  /// Conversations whose `set_state muted` has a known outcome: the mute
  /// step lists the mutes afresh each pass, as they can change here during
  /// a backoff, and leaves these out. A mute's operands are the same each
  /// time.
  final _mutesKnown = <String>{};

  /// The carries whose outcome isn't known yet: null until first listed,
  /// then only what is left, as what NIP-RS shows is read once. The app
  /// drops the store and its carryover together when access changes, so a
  /// new list starts afresh.
  List<ReadIntent>? _carriesLeft;

  /// The mutes, once the carryover can run; null until then, and for good
  /// while the store's flags can't be read: they may say it has run.
  Set<String>? get _readyMutes {
    if (_closed || !_store.flagsKnown || _store.carried) return null;
    if (!_store.listLoaded) return null;
    if (!_settled.value) return null;
    return _source.muted();
  }

  Future<void> run() {
    if (_closed || _waiting != null) return Future.value();
    return _running ??= _attempt().whenComplete(() => _running = null);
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
      case null || _Stop.waiting:
        return;
      case _Stop.unknown:
        _later(oneTimeBackoff(_failures++, _random));
      case _Stop.evidence:
        _later(oneTimeBackoff(_unready - 1, _random));
    }
  }

  /// One pass. Null when the carryover settled.
  Future<_Stop?> _move() async {
    final muted = _readyMutes;
    if (muted == null) return _Stop.waiting;
    if (!_store.mutesMoved) {
      final mutes = [
        for (final intent in muteIntents(muted, _store.state.rows))
          if (!_mutesKnown.contains(intent.channelId)) intent,
      ];
      final left = await _settle(mutes);
      final unknown = {for (final intent in left) intent.channelId};
      _mutesKnown.addAll([
        for (final intent in mutes)
          if (!unknown.contains(intent.channelId)) intent.channelId,
      ]);
      if (_closed) return _Stop.waiting;
      if (left.isNotEmpty || !await _store.settleMutes()) return _Stop.unknown;
    }
    // NIP-RS may have started reloading while the mutes went out.
    if (!_settled.value) return _Stop.waiting;
    if (!_source.confirmed) return _Stop.waiting;
    if (_carriesLeft == null && !_evidenceReady()) return _Stop.evidence;
    final carries = _carriesLeft ??= carryIntents(
      _source.inputs(),
      muted,
      _store.state.rows,
    );
    final left = _carriesLeft = await _settle(carries);
    if (_closed) return _Stop.waiting;
    if (left.isNotEmpty || !await _store.settleCarryover()) {
      return _Stop.unknown;
    }
    return null;
  }

  /// Whether the unread history can be trusted to carry from, or has stayed
  /// incomplete for long enough that the carryover goes with what it shows.
  bool _evidenceReady() {
    final ready = _source.evidenceReady || _source.storesNothing;
    _unready = ready ? 0 : _unready + 1;
    return ready || _unready >= carryEvidenceAttempts;
  }

  /// Sends [intents], resending only those whose outcome is unknown, until
  /// every outcome is known or the attempts run out. Returns those still
  /// unknown: none when all are known.
  Future<List<ReadIntent>> _settle(List<ReadIntent> intents) async {
    var left = intents;
    for (var attempt = 0; attempt < _attempts && left.isNotEmpty; attempt++) {
      final outcomes = await _store.carry(left);
      if (_closed) return left;
      left = [
        for (var i = 0; i < left.length; i++)
          if (outcomes[i] == IntentOutcome.unknown) left[i],
      ];
    }
    return left;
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
