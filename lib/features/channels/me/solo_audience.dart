import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../../shared/relay/channel_event_order.dart';
import '../../../shared/relay/relay.dart';

/// The agents a Solo chat's toolbar addresses once the viewer has picked them,
/// in the stack, the header or by sending. Null until then: the toolbar
/// follows [seedSoloToolbar]. Kept while the chat is open.
final soloToolbarPickProvider = NotifierProvider.autoDispose
    .family<SoloToolbarPick, List<String>?, String>(SoloToolbarPick.new);

class SoloToolbarPick extends Notifier<List<String>?> {
  SoloToolbarPick(this.channelId);
  final String channelId;

  @override
  List<String>? build() => null;

  void set(List<String> agents) {
    final next = List<String>.unmodifiable(agents.toSet());
    final current = state;
    if (current != null &&
        current.length == next.length &&
        current.indexed.every((entry) => next[entry.$1] == entry.$2)) {
      return;
    }
    state = next;
  }
}

/// The toolbar before the viewer picks, matching desktop Solo: every agent the
/// viewer's latest message tagged, else the chat's main agent, else the first
/// of the viewer's agents in the chat.
List<String> seedSoloToolbar({
  required List<NostrEvent> messages,
  required String viewer,
  required Set<String> available,
  required String? main,
}) {
  final latest = _latestTagged(messages, viewer, available);
  if (latest != null) {
    return {
      for (final tag in latest.tags)
        if (tag.length > 1 && tag[0] == 'p' && available.contains(tag[1]))
          tag[1],
    }.toList();
  }
  if (main != null && available.contains(main)) return [main];
  return [?available.firstOrNull];
}

NostrEvent? _latestTagged(
  List<NostrEvent> messages,
  String viewer,
  Set<String> available, {
  int start = 0,
  NostrEvent? latest,
}) {
  for (var i = start; i < messages.length; i++) {
    final event = messages[i];
    if (event.pubkey != viewer ||
        !EventKind.channelMessageEventKinds.contains(event.kind)) {
      continue;
    }
    final tagged = event.tags.any(
      (tag) => tag.length > 1 && tag[0] == 'p' && available.contains(tag[1]),
    );
    if (!tagged) continue;
    if (latest == null ||
        compareChannelTimelineEventsChronologically(event, latest) > 0) {
      latest = event;
    }
  }
  return latest;
}

/// Scope to one viewer, channel and available agent set. Timeline appends
/// retain existing event objects. Reloads, edits and backfills reset the scan.
class SoloRecipientHistory {
  List<NostrEvent> _previous = const [];
  NostrEvent? _latest;
  List<NostrEvent> update(
    List<NostrEvent> messages,
    String viewer,
    Set<String> available,
  ) {
    if (!identical(messages, _previous)) {
      final count = _previous.length;
      final appended =
          count > 0 &&
          messages.length > count &&
          identical(messages.first, _previous.first) &&
          identical(messages[count - 1], _previous.last);
      _latest = _latestTagged(
        messages,
        viewer,
        available,
        start: appended ? count : 0,
        latest: appended ? _latest : null,
      );
      _previous = messages;
    }
    return [?_latest];
  }
}
