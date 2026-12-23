import 'dart:async';

import 'package:flutter/foundation.dart';

import 'activity_api.dart';
import 'activity_store.dart';

/// Mark and follow writers share one timer. Only exact signals are covered.
class ActivitySignals {
  ActivitySignals({
    required this.delay,
    required this.reads,
    required this.refresh,
  });

  final Duration Function() delay;
  final int Function() reads;
  final VoidCallback refresh;
  Timer? _timer;
  int _writers = 0;
  bool _overlap = false;
  final _covered = <String>{};
  String? _candidate;
  int? _atRead;
  bool _unmatched = false;

  /// Decided: overlapping writes share a refresh. A signal arriving after
  /// that refresh may cause one more read. Only isolated writes update previews.
  /// An earlier GET can install a deletion before a delayed POST returns.
  Future<IntentResponse> write(
    List<ReadIntent> intents,
    ActivityStore store,
    Future<IntentResponse> Function(List<ReadIntent>) send,
    bool Function() active,
  ) async {
    final started = store.readsStarted;
    if (++_writers > 1 || !store.readyForFollows) _overlap = true;
    try {
      final result = await send(intents);
      if (!_overlap && active()) {
        await _cover(result, intents, store, started, active);
      }
      return result;
    } finally {
      if (--_writers == 0) {
        _overlap = false;
        if (_timer != null && !_timer!.isActive) _flush();
        if (_candidate != null) _unmatched = true;
        _candidate = null;
      }
    }
  }

  void receive(String content) {
    if (_covered.contains(content)) return;
    final started = reads();
    if (_atRead != started) {
      _candidate = null;
      _unmatched = false;
      _atRead = started;
    }
    // One outstanding write can cover at most one distinct signal.
    // A second distinct signal guarantees this burst needs a read.
    if (_writers == 0 ||
        content.isEmpty ||
        content.length > 256 ||
        (_candidate != null && _candidate != content)) {
      _unmatched = true;
    } else {
      _candidate = content;
    }
    _timer ??= Timer(delay(), _flush);
  }

  Future<void> _cover(
    IntentResponse result,
    List<ReadIntent> intents,
    ActivityStore store,
    int started,
    bool Function() active,
  ) async {
    final signal = result.signal;
    if (signal == null ||
        !result.outcomes.contains(IntentOutcome.applied) ||
        result.outcomes.contains(IntentOutcome.unknown)) {
      return;
    }
    final targets = {
      for (final row in result.rows) (row.channelId, row.rootId),
    };
    final cached = store.state.rows;
    for (final (i, intent) in intents.indexed) {
      final id = intent.channelId;
      final root = intent.rootId;
      if (result.outcomes[i] != IntentOutcome.applied ||
          targets.contains((id, root))) {
        continue;
      }
      // An explicit empty list is complete for an unlisted target only.
      if (root != null
          ? cached.containsKey('thread:$root')
          : cached.containsKey('channel:$id') ||
                cached.containsKey('dm:$id') ||
                cached.containsKey('solo:$id')) {
        return;
      }
    }
    try {
      if (!await store.applyWriteRows(
        result.rows,
        started,
        () => !_overlap && active(),
      )) {
        return;
      }
    } on Object catch (error) {
      // A cache failure must never turn committed writes into retries.
      debugPrint('Activity write rows failed: ${error.runtimeType}');
      return;
    }
    if (_candidate == signal) _candidate = null;
    _covered.add(signal);
    if (_covered.length > 32) _covered.remove(_covered.first);
  }

  void _flush() {
    if (_writers > 0 && (_overlap || (!_unmatched && _candidate != null))) {
      return;
    }
    final needed = _atRead == reads() && (_unmatched || _candidate != null);
    clear();
    if (needed) refresh();
  }

  void clear() {
    _timer?.cancel();
    _timer = null;
    _candidate = null;
    _atRead = null;
    _unmatched = false;
  }
}
