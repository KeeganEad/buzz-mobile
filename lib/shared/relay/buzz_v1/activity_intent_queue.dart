import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'activity_api.dart';
import 'activity_backoff.dart';
import 'activity_client.dart' show BuzzV1Exception;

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
/// An intent whose outcome is unknown is sent again with the same operands
/// before any later one goes out, after the store's backoff, unless a later
/// intent for the same target has settled since: sending it then would undo
/// that one. A refusal pauses the queue until [trigger] or [gateChanged].
class ActivityIntentQueue {
  ActivityIntentQueue({
    required ActivityWrite write,
    required bool Function({required bool carry}) isOpen,
    required void Function(List<ActivityRow> rows) onRows,
    required void Function() onApplied,
    required void Function() onRefused,
    required Duration Function(int failures, Object? error) retryDelay,
  }) : _write = write,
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

  /// An intent is held, in flight, or owed a resend.
  bool get pending => _jobs.isNotEmpty || _carryJobs.isNotEmpty;

  /// Sends [intents], at most [activityMaxIntents] to a request, and returns
  /// each one's outcome in order, once all are known. An outcome that stays
  /// [IntentOutcome.unknown] (an answer that never names it after a few
  /// resends, a later intent that settled its target, or the queue closed
  /// first) is not sent again.
  /// With [carry], the job goes in the carry lane.
  Future<List<IntentOutcome>> send(
    List<ReadIntent> intents, {
    bool carry = false,
  }) {
    if (_closed || intents.isEmpty) return Future.value(_unknown(intents));
    final job = _Job(List.of(intents), carry: carry);
    (carry ? _carryJobs : _jobs).add(job);
    unawaited(_pump());
    return job.done.future;
  }

  /// The gate may have opened, or the relay may take writes again.
  void gateChanged() {
    _paused = false;
    unawaited(_pump());
  }

  /// A start, resume, reconnect or join: sends again now, cutting short a
  /// backoff that is only ours, but never a wait the relay asked for.
  void trigger() {
    if (!_sleepAsked) _wake();
    gateChanged();
  }

  /// Forgets every intent not yet answered: they complete as unknown and
  /// nothing already asked for is sent or applied afterwards.
  void drop() {
    _epoch++;
    _paused = false;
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
        if (lane == null) return;
        final job = lane.first;
        final step = await _run(job, _epoch);
        if (step == _Step.paused) return;
        if (step == _Step.done) {
          lane.remove(job);
          job.finish();
        }
      }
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

  /// The job's intents not yet settled, a request's worth at a time.
  Future<_Step> _run(_Job job, int epoch) async {
    final todo = job.unsettled;
    for (var start = 0; start < todo.length; start += activityMaxIntents) {
      final end = math.min(start + activityMaxIntents, todo.length);
      final step = await _runChunk(job, todo.sublist(start, end), epoch);
      if (step != _Step.done) return step;
    }
    return _stale(epoch) ? _Step.dropped : _Step.done;
  }

  /// One request's intents, by position in [job], until each is settled or
  /// given up on.
  Future<_Step> _runChunk(_Job job, List<int> positions, int epoch) async {
    var owed = positions;
    var failures = 0;
    var resends = 0;
    while (owed.isNotEmpty) {
      if (_stale(epoch)) return _Step.dropped;
      if (!_isOpen(carry: job.carry)) return _Step.paused;
      final attempt = await _attempt([for (final at in owed) job.intents[at]]);
      if (_stale(epoch)) return _Step.dropped;
      final answer = attempt.answer;
      final failure = attempt.failure;
      if (answer != null) {
        owed = _settle(job, owed, answer);
      } else if (failure is BuzzV1Exception &&
          !isTransientActivityFailure(failure)) {
        // Access may be gone: ask the store, and wait for the next trigger.
        _paused = true;
        _guard(_onRefused);
        return _Step.paused;
      }
      if (owed.isEmpty) break;
      failures++;
      final clears = failure != null && isTransientActivityFailure(failure);
      if (!clears && ++resends > _maxResends) {
        job.finished.addAll(owed);
        break;
      }
      await _sleep(
        _retryDelay(failures, failure),
        asked: failure != null && activityRetryAsked(failure),
      );
    }
    return _stale(epoch) ? _Step.dropped : _Step.done;
  }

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

  /// Records the known outcomes of [owed], applies the echoed rows, and
  /// returns the positions still to send again.
  List<int> _settle(_Job job, List<int> owed, IntentResponse answer) {
    _guard(() => _onRows(answer.rows));
    var applied = false;
    for (var i = 0; i < owed.length; i++) {
      final outcome = answer.outcomes[i];
      if (outcome == IntentOutcome.unknown) continue;
      job.outcomes[owed[i]] = outcome;
      job.finished.add(owed[i]);
      applied |= outcome == IntentOutcome.applied;
    }
    if (applied) _guard(_onApplied);
    final again = [
      for (final at in owed)
        if (!job.finished.contains(at)) at,
    ];
    // Sent again after a later one settled, it would undo that one.
    job.finished.addAll(again.where(job.supersededByLater));
    return [
      for (final at in again)
        if (!job.finished.contains(at)) at,
    ];
  }

  Future<void> _sleep(Duration wait, {required bool asked}) {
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
  _Job(this.intents, {required this.carry})
    : outcomes = [for (final _ in intents) IntentOutcome.unknown];

  final List<ReadIntent> intents;
  final bool carry;
  final List<IntentOutcome> outcomes;
  final done = Completer<List<IntentOutcome>>();

  /// Positions settled or given up on: not sent again.
  final finished = <int>{};

  List<int> get unsettled => [
    for (var at = 0; at < intents.length; at++)
      if (!finished.contains(at)) at,
  ];

  /// A later intent for the same target, of a kind that sending this one
  /// again would undo, has a known outcome.
  bool supersededByLater(int at) {
    final target = intents[at];
    final undone = _undoneBy(target.type);
    for (var later = at + 1; later < intents.length; later++) {
      final other = intents[later];
      if (outcomes[later] != IntentOutcome.unknown &&
          undone.contains(other.type) &&
          other.channelId == target.channelId &&
          other.rootId == target.rootId) {
        return true;
      }
    }
    return false;
  }

  /// The later kinds an intent of [type], sent again, would undo: a mark or
  /// flag moves the position or flag a later mark or unread set; a single
  /// read reads again a message a later unread from there unread; a state
  /// replaces a later state. Any other later intent leaves it to resend.
  static Set<ReadIntentType> _undoneBy(ReadIntentType type) => switch (type) {
    ReadIntentType.markThrough ||
    ReadIntentType.markUnread ||
    ReadIntentType.carryUnread => const {
      ReadIntentType.markThrough,
      ReadIntentType.markUnread,
    },
    ReadIntentType.markRead => const {ReadIntentType.markUnread},
    ReadIntentType.setState => const {ReadIntentType.setState},
  };

  void finish() {
    if (!done.isCompleted) done.complete(List.unmodifiable(outcomes));
  }
}
