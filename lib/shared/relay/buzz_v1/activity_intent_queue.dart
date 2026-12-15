import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import 'activity_api.dart';
import 'activity_backoff.dart';
import 'activity_client.dart' show BuzzV1Exception;
import '../../hosted/builderlab_account.dart' show AccountFailure;
import '../../hosted/hosted_relay_auth.dart' show HostedRequestExpired;

/// One `POST /me/read-state` of at most [activityMaxIntents] intents.
typedef ActivityWrite =
    Future<IntentResponse> Function(List<ReadIntent> intents);

/// Resends after an unknown outcome that the relay answered, or a refusal,
/// before the intent is left unknown. A failure that may clear by itself
/// (the network, 408, 429, 5xx) is retried for as long as it takes, since
/// nothing later may overtake an intent whose outcome is not known.
const _maxResends = 3;

/// Read-state intents from `send`, held until the relay may take them, then
/// sent one request at a time in the order asked.
///
/// The relay starts a person's unread tracking at their first list read, so
/// nothing goes out while [isOpen] is false for a job's lane, checked before
/// every request: intents wait, in order, and a job stopped part way resumes
/// where it was. Carry jobs (the one-time carryover and mute changes) have
/// their own lane, sent ahead of every other job whenever it is open, since
/// the relay's doc says nothing may go ahead of a `carry_unread`.
/// An intent waits while an earlier one touching its scope has no known
/// outcome, across requests and pauses, so a resend (same operands, after
/// the store's backoff) never lands after a later mark for that scope. A
/// refusal pauses the queue until [trigger] or [gateChanged]; a wait the
/// relay asked for, of a read or a write, holds every request.
class ActivityIntentQueue {
  ActivityIntentQueue({
    required ActivityWrite write,
    required bool Function({required bool carry}) isOpen,
    required void Function(List<ActivityRow> rows) onRows,
    required void Function() onApplied,
    required void Function() onRefused,
    required Duration Function(int failures, Object? error) retryDelay,
    Duration Function()? relayWait,
  }) : _write = write,
       _relayWait = relayWait ?? (() => Duration.zero),
       _isOpen = isOpen,
       _onRows = onRows,
       _onApplied = onApplied,
       _onRefused = onRefused,
       _retryDelay = retryDelay;

  final ActivityWrite _write;
  final bool Function({required bool carry}) _isOpen;
  final void Function(List<ActivityRow> rows) _onRows;
  final void Function() _onApplied;
  final void Function() _onRefused;
  final Duration Function(int failures, Object? error) _retryDelay;

  /// What is left of a wait the relay asked for, of a read or a write.
  final Duration Function() _relayWait;

  /// In each lane, the job being sent is first, until it is done.
  final _jobs = Queue<_Job>();
  final _carryJobs = Queue<_Job>();
  bool _running = false;
  bool _closed = false;

  /// The relay refused a write: nothing more goes until a trigger.
  bool _paused = false;

  /// Bumped by [drop], so a request begun before it is not acted on after.
  int _epoch = 0;
  Timer? _timer;
  Completer<void>? _sleeping;

  /// The wait being slept is one the relay asked for.
  bool _sleepAsked = false;

  /// An intent applied since [onApplied] last ran: it runs once nothing
  /// more can go out, rather than after every request.
  bool _owesRead = false;

  /// An intent is held, in flight, or owed a resend.
  bool get pending => _jobs.isNotEmpty || _carryJobs.isNotEmpty;

  /// Sends [intents], at most [activityMaxIntents] to a request, and returns
  /// each one's outcome in order, once all are known. An outcome that stays
  /// [IntentOutcome.unknown] (an answer that never names it after a few
  /// resends, or the queue closed first) is not sent again.
  ///
  /// With [carry], the job goes in the carry lane. With [refresh] false, its
  /// applied intents don't run [onApplied]. With [resendAnswered] false, an
  /// intent the relay answered without naming its outcome, or answered
  /// malformed, is left unknown at once rather than resent in place, so
  /// what is queued behind it goes next; only a failure that may clear by
  /// itself is still retried.
  Future<List<IntentOutcome>> send(
    List<ReadIntent> intents, {
    bool carry = false,
    bool refresh = true,
    bool resendAnswered = true,
  }) {
    if (_closed || intents.isEmpty) return Future.value(_unknown(intents));
    final job = _Job(
      List.of(intents),
      carry: carry,
      refresh: refresh,
      resendAnswered: resendAnswered,
    );
    (carry ? _carryJobs : _jobs).add(job);
    unawaited(_pump());
    return job.done.future;
  }

  /// The gate may have opened: sends what it now lets out, leaving a
  /// refusal's pause in place until [trigger]. A gate that closes and opens
  /// again in the background is no reason to try a refused write again.
  void gateOpened() => unawaited(_pump());

  /// A start, resume, reconnect or join: the relay may take writes again.
  /// Sends now, cutting short a backoff that is only ours, but never a wait
  /// the relay asked for.
  void trigger() {
    if (!_sleepAsked) _wake();
    _paused = false;
    unawaited(_pump());
  }

  /// Forgets every intent not yet answered: they complete as unknown and
  /// nothing already asked for is sent or applied afterwards.
  void drop() {
    _epoch++;
    _paused = false;
    _owesRead = false;
    final jobs = [..._carryJobs, ..._jobs];
    _carryJobs.clear();
    _jobs.clear();
    _wake();
    for (final job in jobs) {
      job.finish();
    }
  }

  void close() {
    _closed = true;
    drop();
  }

  static List<IntentOutcome> _unknown(List<ReadIntent> intents) => [
    for (final _ in intents) IntentOutcome.unknown,
  ];

  bool _stale(int epoch) => _closed || epoch != _epoch;

  void _readOwed() {
    if (!_owesRead || _closed) return;
    _owesRead = false;
    _guard(_onApplied);
  }

  /// A callback of the store that fails must not strand the head job.
  void _guard(void Function() callback) {
    try {
      callback();
    } on Object catch (error) {
      debugPrint('buzz_v1 read-state callback failed: $error');
    }
  }

  Future<void> _pump() async {
    if (_running) return;
    _running = true;
    try {
      while (!_closed && !_paused) {
        final lane = _openLane();
        if (lane == null) break;
        final job = lane.first;
        final step = await _run(job, _epoch);
        // Paused: the loop's condition decides, as a gate may have opened
        // again meanwhile.
        if (step == _Step.done) {
          lane.remove(job);
          job.finish();
        }
      }
      // Nothing more can go out now: one read for every mark applied.
      _readOwed();
    } finally {
      _running = false;
    }
  }

  /// The carry lane while it has a job and is open, else the other lane on
  /// the same terms.
  Queue<_Job>? _openLane() {
    if (_carryJobs.isNotEmpty && _isOpen(carry: true)) return _carryJobs;
    if (_jobs.isNotEmpty && _isOpen(carry: false)) return _jobs;
    return null;
  }

  /// The job's intents, a request at a time, until each is settled or given
  /// up on. Resends are counted per intent, so one that becomes sendable
  /// part way through starts at none. Progress (a response that settles any)
  /// starts the resend and backoff counts again, so a batch the relay
  /// commits a prefix of per request keeps going.
  Future<_Step> _run(_Job job, int epoch) async {
    var failures = 0;
    final resends = <int, int>{};
    while (true) {
      if (_stale(epoch)) return _Step.dropped;
      final owed = job.sendable();
      if (owed.isEmpty) return _Step.done;
      if (!_isOpen(carry: job.carry)) return _Step.paused;
      final asked = _relayWait();
      if (asked > Duration.zero) {
        await _sleep(asked, asked: true);
        continue;
      }
      final attempt = await _attempt([for (final at in owed) job.intents[at]]);
      if (_stale(epoch)) return _Step.dropped;
      final failure = attempt.failure;
      // Dropped unsent at a pause: nothing went out, so nothing counts.
      if (failure is HostedRequestExpired) return _Step.paused;
      if (attempt.answer case final answer? when _settle(job, owed, answer)) {
        failures = 0;
        resends.clear();
      } else if (failure != null && _refusal(failure)) {
        // Access may be gone: ask the store, and wait for the next trigger.
        _paused = true;
        if (failure is BuzzV1Exception) _guard(_onRefused);
        return _Step.paused;
      }
      final left = [
        for (final at in owed)
          if (!job.finished.contains(at)) at,
      ];
      if (left.isEmpty) continue;
      failures++;
      final clears = failure != null && isTransientActivityFailure(failure);
      if (!clears && _giveUp(job, left, resends)) {
        // The next intent to go out starts its own backoff.
        failures = 0;
        continue;
      }
      await _sleep(
        _retryDelay(failures, failure),
        asked: failure != null && activityRetryAsked(failure),
      );
    }
  }

  /// Counts a resend for each of [left], the intents just sent and still
  /// unsettled, and gives up on those past the limit. Returns whether it
  /// gave up on all of them.
  static bool _giveUp(_Job job, List<int> left, Map<int, int> resends) {
    final limit = job.resendAnswered ? _maxResends : 0;
    for (final at in left) {
      final count = resends[at] = (resends[at] ?? 0) + 1;
      if (count > limit) job.finished.add(at);
    }
    return left.every(job.finished.contains);
  }

  /// A refusal that resending won't change: the relay's, or an account
  /// signed out or denied. A malformed answer is resent instead.
  static bool _refusal(Object failure) =>
      (failure is BuzzV1Exception || failure is AccountFailure) &&
      !isTransientActivityFailure(failure);

  Future<({IntentResponse? answer, Object? failure})> _attempt(
    List<ReadIntent> intents,
  ) async {
    try {
      return (answer: await _write(intents), failure: null);
    } on Object catch (error) {
      debugPrint('buzz_v1 read-state write failed: $error');
      return (answer: null, failure: error);
    }
  }

  /// Records the known outcomes of [owed] and applies the echoed rows.
  /// Returns whether any outcome became known.
  bool _settle(_Job job, List<int> owed, IntentResponse answer) {
    _guard(() => _onRows(answer.rows));
    var applied = false;
    var settled = false;
    for (var i = 0; i < owed.length; i++) {
      final outcome = answer.outcomes[i];
      if (outcome == IntentOutcome.unknown) continue;
      job.outcomes[owed[i]] = outcome;
      job.finished.add(owed[i]);
      settled = true;
      applied |= outcome == IntentOutcome.applied;
    }
    _owesRead |= applied && job.refresh;
    return settled;
  }

  /// Before any wait, the read owed for marks applied so far runs, so a
  /// later mark's backoff never holds it back.
  Future<void> _sleep(Duration wait, {required bool asked}) {
    _readOwed();
    final sleeping = Completer<void>();
    _sleeping = sleeping;
    _sleepAsked = asked;
    _timer = Timer(wait, _wake);
    return sleeping.future;
  }

  void _wake() {
    _timer?.cancel();
    _timer = null;
    _sleepAsked = false;
    final sleeping = _sleeping;
    _sleeping = null;
    if (sleeping != null && !sleeping.isCompleted) sleeping.complete();
  }
}

enum _Step { done, paused, dropped }

class _Job {
  _Job(
    this.intents, {
    required this.carry,
    required this.refresh,
    required this.resendAnswered,
  }) : outcomes = [for (final _ in intents) IntentOutcome.unknown];

  /// An applied intent asks for the store's `since` read.
  final bool refresh;

  /// An answered intent with no named outcome is resent in place.
  final bool resendAnswered;

  final List<ReadIntent> intents;
  final bool carry;
  final List<IntentOutcome> outcomes;
  final done = Completer<List<IntentOutcome>>();

  /// Positions settled or given up on: not sent again.
  final finished = <int>{};

  /// The positions to send next, at most [activityMaxIntents] and in
  /// order: each unsettled intent that no earlier unsettled one it doesn't
  /// commute with shares a scope with. A conversation-wide intent shares one
  /// with every thread in that conversation (a broadcast reply is in both),
  /// and a thread intent with its conversation's and its own thread's. Only
  /// reads commute: a read position moves forward only, and reading a
  /// message twice reads it once, so a resent read can't undo a later read;
  /// it can undo an unread, a carryover or a mute. The relay closes
  /// carryover for the whole account at the first applied mark, so an
  /// unsettled carry holds every later intent that isn't one.
  List<int> sendable() {
    final scopes = _HeldScopes();
    final next = <int>[];
    for (var at = 0; at < intents.length; at++) {
      if (finished.contains(at)) continue;
      final intent = intents[at];
      if (!scopes.holds(intent)) {
        next.add(at);
        if (next.length == activityMaxIntents) break;
      }
      scopes.add(intent);
    }
    return next;
  }

  void finish() {
    if (!done.isCompleted) done.complete(List.unmodifiable(outcomes));
  }
}

/// The scopes earlier unsettled intents touch, each by the kinds of intent
/// that touched it.
class _HeldScopes {
  bool _carry = false;

  /// Scopes by the kinds of the earlier intents in them: any kind, any but
  /// a read, any but a carry. Reads commute with reads, and carries with
  /// carries: neither undoes the other, so a resend of one can't.
  final _channels = _ByKind<String>();
  final _wholeChannels = _ByKind<String>();
  final _threads = _ByKind<(String, String)>();

  /// Whether an earlier intent [intent] doesn't commute with shares its
  /// scope.
  bool holds(ReadIntent intent) {
    final carry = _isCarry(intent);
    if (_carry && !carry) return true;
    final channel = intent.channelId;
    final root = intent.rootId;
    if (root == null) return _channels.against(intent).contains(channel);
    return _wholeChannels.against(intent).contains(channel) ||
        _threads.against(intent).contains((channel, root));
  }

  void add(ReadIntent intent) {
    _carry |= _isCarry(intent);
    final channel = intent.channelId;
    _channels.add(channel, intent);
    final root = intent.rootId;
    if (root == null) {
      _wholeChannels.add(channel, intent);
    } else {
      _threads.add((channel, root), intent);
    }
  }
}

bool _isRead(ReadIntent intent) =>
    intent.type == ReadIntentType.markThrough ||
    intent.type == ReadIntentType.markRead;

bool _isCarry(ReadIntent intent) => intent.type == ReadIntentType.carryUnread;

/// One kind of scope, kept by which earlier intents touched it.
class _ByKind<T> {
  final _any = <T>{};
  final _notRead = <T>{};
  final _notCarry = <T>{};

  /// The scopes whose earlier intents [intent] doesn't commute with.
  Set<T> against(ReadIntent intent) {
    if (_isRead(intent)) return _notRead;
    if (_isCarry(intent)) return _notCarry;
    return _any;
  }

  void add(T scope, ReadIntent intent) {
    _any.add(scope);
    if (!_isRead(intent)) _notRead.add(scope);
    if (!_isCarry(intent)) _notCarry.add(scope);
  }
}
