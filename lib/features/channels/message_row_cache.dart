import 'package:flutter/widgets.dart';
import 'package:flutter_hooks/flutter_hooks.dart';

import '../../shared/widgets/use_clock.dart';
import 'timeline_message.dart';

/// Stable closure returning the latest messages at tap time, so cached rows
/// do not capture the message list in their inputs.
List<TimelineMessage> Function() useLatestMessagesReader(
  List<TimelineMessage> messages,
) {
  final latest = useRef(messages);
  latest.value = messages;
  return useMemoized(
    () =>
        () => latest.value,
    const [],
  );
}

/// Built message rows, kept for reuse.
///
/// A rebuild of a message list (a new bottom inset as the composer grows or
/// the keyboard moves, a live event arriving on another row, or a page
/// dependency settling after a reconnect) builds new row widgets, and Flutter
/// rebuilds every visible row for them. Returning the previous widget instead
/// skips that work. Anything a row reads from providers still rebuilds it
/// through its own watch.
MessageRowCache useMessageRowCache(List<Object?> sharedInputs) {
  final cache = useMemoized(MessageRowCache.new);
  // The day decides the Today and Yesterday dividers, and an idle open chat
  // has nothing else to rebuild it at midnight.
  cache.retainFor([...sharedInputs, useToday()]);
  return cache;
}

class MessageRowCache {
  static const _limit = 400;

  // Dart's default Map preserves insertion order, so remove+reinsert tracks
  // recency for O(1) LRU eviction.
  final Map<String, _BuiltRow> _rows = {};
  List<Object?> _shared = const [];

  /// Starts over when anything every row is built from has changed.
  void retainFor(List<Object?> sharedInputs) {
    if (sameRowInputs(_shared, sharedInputs)) return;
    _rows.clear();
    _shared = sharedInputs;
  }

  /// The row built for [message] from the same [inputs], if any.
  Widget? reuse(TimelineMessage message, List<Object?> inputs) {
    final row = _rows[message.id];
    if (row == null || !identical(row.message, message)) return null;
    if (!sameRowInputs(row.inputs, inputs)) return null;
    _rows.remove(message.id);
    _rows[message.id] = row;
    return row.widget;
  }

  Widget keep(TimelineMessage message, List<Object?> inputs, Widget widget) {
    _rows.remove(message.id);
    while (_rows.length >= _limit) {
      _rows.remove(_rows.keys.first);
    }
    _rows[message.id] = (message: message, inputs: inputs, widget: widget);
    return widget;
  }
}

typedef _BuiltRow = ({
  TimelineMessage message,
  List<Object?> inputs,
  Widget widget,
});

bool sameRowInputs(List<Object?> a, List<Object?> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (!identical(a[i], b[i]) && a[i] != b[i]) return false;
  }
  return true;
}
