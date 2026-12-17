import 'dart:async';

import 'push_wake_resolver.dart';

/// Runs wakes one at a time in this process. A wake that arrives while one is
/// running does not start a second run: it sets a rerun flag, and the running
/// wake looks again when it finishes, so a message that arrived after its
/// fetch is still found. Every caller waiting gets one result, with the
/// notifications of every pass.
///
/// All passes of a run share one [budget], which stays inside the native
/// watchdog, so wakes that keep arriving can't extend a run past it. A rerun
/// starts only when at least [minimumPass] of the budget is left; otherwise the
/// run returns what it has, and a message it skipped is found by the next
/// wake, which fetches from before the newest shown message.
class PushWakeRunner {
  PushWakeRunner(
    this._resolve, {
    this.budget = const Duration(seconds: 5),
    this.minimumPass = const Duration(seconds: 1),
    this.groupStage,
  });

  /// The optional group mention stage, run once the passes are done and found
  /// nothing (see [withPushWakeGroupMentions]). A wake that joins while it
  /// runs preempts it and gets a run of its own, as on main, where the run
  /// would already have ended: the run in progress answers at once with what
  /// it has, so the caller's alert window for it starts afresh.
  final PushWakeGroupStage? groupStage;

  /// Runs one pass within [PushWakeTimeouts.total], which also says when the
  /// generic notification shows and how much of the pass to leave for a
  /// rerun.
  final Future<PushWakeResult> Function(PushWakeTimeouts timeouts) _resolve;

  /// The longest a run may take, over all its passes.
  final Duration budget;

  /// The least time worth starting a rerun with.
  final Duration minimumPass;

  Future<PushWakeResult>? _running;
  bool _rerun = false;
  Completer<void>? _preempt;

  /// The run a wake that preempted the group stage gets, which starts once the
  /// run in progress has answered. Wakes until then join it.
  Future<PushWakeResult>? _next;

  /// Runs a wake, or joins the one in progress. [remaining] is the time the
  /// caller has left, when it started counting before this call (the native
  /// handler's watchdog runs from the push, not from when this engine became
  /// ready). A new run takes the shorter of it and [budget]; a joined call
  /// changes nothing, since the run in progress already ends inside it.
  /// [untilGeneric] is how long the caller waits before its generic
  /// notification, which a pass's avatar read never runs past.
  Future<PushWakeResult> wake({Duration? remaining, Duration? untilGeneric}) {
    final next = _next;
    if (next != null) return next;
    final running = _running;
    if (running != null) {
      final preempt = _preempt;
      if (preempt != null && !preempt.isCompleted) {
        // Only group work is left, which main doesn't have: there the run
        // would have answered already and this wake would start its own. So
        // it does, once the stage stops and the run answers with what it has.
        preempt.complete();
        final since = Stopwatch()..start();
        return _next = running.then<void>((_) {}, onError: (Object _) {}).then((
          _,
        ) {
          _next = null;
          return wake(
            remaining: remaining == null ? null : remaining - since.elapsed,
            // The caller's generic notification was for the run that
            // answered.
          );
        });
      }
      _rerun = true;
      return running;
    }
    final runBudget = remaining != null && remaining < budget
        ? remaining
        : budget;
    return _running = _loop(
      runBudget,
      untilGeneric,
    ).whenComplete(() => _running = null);
  }

  Future<PushWakeResult> _loop(Duration budget, Duration? untilGeneric) async {
    final elapsed = Stopwatch()..start();
    // What the ordinary passes found, apart from what the group stage found,
    // so the generic fallback is decided from the ordinary passes alone.
    final notifications = <PushWakeNotification>[];
    final groupFound = <PushWakeNotification>[];
    final failed = <String>{};
    var first = true;
    var interrupted = false;
    var lastInterrupted = false;
    var unreported = false;
    var relayBusy = false;
    do {
      _rerun = false;
      final PushWakeResult result;
      try {
        final total = budget - elapsed.elapsed;
        result = await _resolve(
          PushWakeTimeouts(
            total: total,
            untilGeneric: untilGeneric == null
                ? null
                : untilGeneric - elapsed.elapsed,
            // Only a pass a rerun could follow keeps time for one.
            reserve: total > minimumPass ? minimumPass : Duration.zero,
          ),
        );
      } on Object {
        // A rerun that fails must not discard what earlier passes claimed,
        // since those messages are already recorded as shown. The run is
        // still incomplete: the rerun was for a message it never looked for,
        // so the caller falls back to its generic notification when nothing
        // else was found.
        if (first) rethrow;
        interrupted = true;
        break;
      }
      first = false;
      notifications.addAll(result.notifications);
      // A message claimed but not returned stays lost whatever later passes
      // find, so any pass reports it.
      unreported = unreported || result.unreported;
      // Only the last pass says what is still unread, because a community
      // that failed once may have been read by the next, and a pass that ran
      // out of time may have been followed by one that finished.
      lastInterrupted = result.interrupted;
      // A pass that read everything settles it; one that didn't may simply
      // not have reached the busy community again, so an earlier pass's
      // report stands.
      relayBusy = result.relayBusy || (relayBusy && result.incomplete);
      failed
        ..clear()
        ..addAll(result.failedCommunityIds);
      if (!_rerun && groupStage != null && !interrupted) {
        // The passes are done: the optional group stage, which a wake that
        // joins now preempts, so its rerun keeps the time main gives it.
        final preempt = _preempt = Completer<void>();
        final staged = await withPushWakeGroupMentions(
          PushWakeResult(
            notifications: capPushWakeNotifications([
              ...notifications,
              ...groupFound,
            ]),
            failedCommunityIds: failed.toList()..sort(),
            interrupted: lastInterrupted,
            unreported: unreported,
            relayBusy: relayBusy,
          ),
          stage: groupStage,
          budget: pushWakeGroupStageBudget(
            left: budget - elapsed.elapsed,
            untilGeneric: untilGeneric == null
                ? null
                : untilGeneric - elapsed.elapsed,
            reserve: minimumPass,
          ),
          preempted: preempt.future,
        );
        _preempt = null;
        groupFound
          ..clear()
          ..addAll(staged.notifications.where((n) => n.group));
        unreported = staged.unreported;
      }
    } while (_rerun && budget - elapsed.elapsed >= minimumPass);
    // A wake that arrived during the last pass and got no rerun for lack of
    // budget was never looked up, so the caller must fall back for it.
    final incomplete =
        interrupted || lastInterrupted || _rerun || failed.isNotEmpty;
    return PushWakeResult(
      notifications: capPushWakeNotifications([
        ...notifications,
        ...groupFound,
      ]),
      failedCommunityIds: failed.toList()..sort(),
      interrupted: interrupted || lastInterrupted || _rerun,
      unreported: unreported,
      relayBusy: relayBusy,
      // Decided from the ordinary passes alone, as main decides its generic
      // fallback: a group mention found earlier in the run doesn't stand in
      // for it.
      ordinaryIncomplete: incomplete && notifications.isEmpty,
    );
  }
}
