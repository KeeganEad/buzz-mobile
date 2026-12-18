import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// iOS hands the app a `BGAppRefreshTask` over this channel, and expects an
/// answer when the refresh is done. Native calls `run` and `expire`; Dart
/// calls `attach` once its handler is installed, so a task that arrived first
/// is held natively until then.
const backgroundRefreshChannel = MethodChannel('buzz/background_refresh');

/// How long a background refresh runs before it reports what it has. iOS
/// gives a refresh task about 30 seconds in all, and ends it when they pass.
const backgroundRefreshSoftDeadline = Duration(seconds: 25);

/// How a background refresh ended.
enum BackgroundRefreshOutcome {
  /// The channel list and unread history are current.
  completed,

  /// Both settled, but reading unread history failed for some channels.
  incomplete,

  /// The soft deadline passed first.
  deadline,

  /// iOS ended the task first.
  expired,

  /// The app opened first, and its own refresh on open took over.
  opened,

  /// No one is signed in, the session may not connect (an age-restricted
  /// device), or no channel list is loaded, as after a launch in the
  /// background, so there is nothing to refresh.
  signedOut,
}

/// The same stop bounds both synchronous writes and outstanding downloads.
class RefreshStop {
  RefreshStop._(this._stop);
  final Completer<BackgroundRefreshOutcome> _stop;
  bool call() => _stop.isCompleted;
  Future<void> get whenStopped => _stop.future;
}

/// One read-only refresh bounded by the time iOS grants.
class BackgroundRefresh {
  BackgroundRefresh({
    required this.prepare,
    required this.refresh,
    this.softDeadline = backgroundRefreshSoftDeadline,
  });

  final Future<bool> Function() prepare;

  /// Completes when the channel list and unread history have settled, and
  /// returns whether reading the history succeeded throughout. Once
  /// `stopped` returns true the run has ended, and the refresh starts no
  /// further read.
  final Future<bool> Function(RefreshStop stopped) refresh;

  final Duration softDeadline;

  Completer<BackgroundRefreshOutcome>? _stop;

  /// Runs one refresh. [elapsed] is how long the task already ran before this
  /// call, which counts against the soft deadline.
  Future<BackgroundRefreshOutcome> run({
    Duration elapsed = Duration.zero,
  }) async {
    if (_stop != null) {
      throw StateError('A background refresh is already running');
    }
    final budget = softDeadline - elapsed;
    if (budget <= Duration.zero) return BackgroundRefreshOutcome.deadline;

    final stop = _stop = Completer<BackgroundRefreshOutcome>();
    void stopWith(BackgroundRefreshOutcome outcome) {
      if (!stop.isCompleted) stop.complete(outcome);
    }

    final deadline = Timer(
      budget,
      () => stopWith(BackgroundRefreshOutcome.deadline),
    );
    try {
      final outcome = await Future.any([_work(stop), stop.future]);
      stopWith(outcome);
      return outcome;
    } finally {
      stopWith(BackgroundRefreshOutcome.incomplete);
      deadline.cancel();
      _stop = null;
    }
  }

  /// iOS is ending the task: stops the refresh now. Does nothing when none
  /// is running.
  void expire() => _stopRunning(BackgroundRefreshOutcome.expired);

  /// The app opened: stops the refresh now, and the app's own refresh on
  /// open takes over. Does nothing when none is running.
  void appOpened() => _stopRunning(BackgroundRefreshOutcome.opened);

  void _stopRunning(BackgroundRefreshOutcome outcome) {
    final stop = _stop;
    if (stop != null && !stop.isCompleted) stop.complete(outcome);
  }

  Future<BackgroundRefreshOutcome> _work(
    Completer<BackgroundRefreshOutcome> stop,
  ) async {
    final signedIn = await prepare();
    if (stop.isCompleted) return stop.future;
    if (!signedIn) return BackgroundRefreshOutcome.signedOut;
    final complete = await refresh(RefreshStop._(stop));
    if (stop.isCompleted) return stop.future;
    return complete
        ? BackgroundRefreshOutcome.completed
        : BackgroundRefreshOutcome.incomplete;
  }
}

/// Answers native's calls with [refresh], and tells native it may deliver.
///
/// Native replies to iOS only when `run` returns. A run that throws answers
/// false, so the task still ends.
Future<void> attachBackgroundRefresh(BackgroundRefresh refresh) async {
  backgroundRefreshChannel.setMethodCallHandler(
    (call) => _handleCall(refresh, call),
  );
  try {
    await backgroundRefreshChannel.invokeMethod<void>('attach');
  } on MissingPluginException {
    // No native side to wait on, as in tests of widgets that build the app.
    debugPrint('[BackgroundRefresh] no native side to attach to');
  }
}

/// Stops answering native's calls.
void detachBackgroundRefresh() =>
    backgroundRefreshChannel.setMethodCallHandler(null);

Future<Object?> _handleCall(BackgroundRefresh refresh, MethodCall call) async {
  switch (call.method) {
    case 'run':
      final arguments = call.arguments as Map<Object?, Object?>;
      final elapsed = Duration(milliseconds: arguments['elapsedMs']! as int);
      try {
        final outcome = await refresh.run(elapsed: elapsed);
        debugPrint('[BackgroundRefresh] ${outcome.name}');
        return outcome == BackgroundRefreshOutcome.completed;
      } catch (error) {
        // Native treats an error reply as a protocol bug, so a refresh that
        // failed, for example on unreadable sign-in state, answers false.
        debugPrint('[BackgroundRefresh] failed: ${error.runtimeType}');
        return false;
      }
    case 'expire':
      refresh.expire();
      return null;
    default:
      throw MissingPluginException(call.method);
  }
}
