import '../relay/nostr_models.dart';
import '../relay/channel_event_order.dart';

/// Union two event lists by id, newest-wins, in timeline order.
///
/// The thread view needs this to fold the channel's live socket events into its
/// own one-shot query result: the query returns the reactions, edits, and
/// deletions that existed when it ran, so ones that land while a thread is
/// open never reach it on their own.
List<NostrEvent> mergeThreadEvents(
  Iterable<NostrEvent> first,
  Iterable<NostrEvent> second,
) => mergeThreadEventLists([first, second]);

/// Union ordered event sources by id, later-source-wins, sorted once in
/// chronological thread order.
List<NostrEvent> mergeThreadEventLists(Iterable<Iterable<NostrEvent>> sources) {
  final byId = <String, NostrEvent>{};
  for (final source in sources) {
    for (final event in source) {
      byId[event.id] = event;
    }
  }
  return byId.values.toList()..sort(compareThreadRepliesChronologically);
}
