part of '../channel_messages_provider.dart';

/// A passive copy of the last published reference. Reading it never starts or
/// resumes the channel's history subscription. Null records an access denial.
final channelTimelineSnapshotProvider =
    Provider.family<ChannelTimelineSnapshot, String>(_createSnapshot);

/// Solo shares access status only. Its flat history must never replace
/// the channel preview or be restored by a regular timeline publication.
final soloAccessSnapshotProvider =
    Provider.family<ChannelTimelineSnapshot, String>(_createSnapshot);

ChannelTimelineSnapshot _createSnapshot(Ref ref, String _) {
  ref.watch(activeCommunityProvider.select((state) => state.value?.id));
  ref.watch(relayConfigProvider.select((config) => config.baseUrl));
  ref.watch(myPubkeyProvider);
  final snapshot = ChannelTimelineSnapshot();
  ref.onDispose(snapshot.dispose);
  return snapshot;
}

class ChannelTimelineSnapshot extends ValueNotifier<List<NostrEvent>?> {
  ChannelTimelineSnapshot() : super(const []);

  bool _retired = false;

  // The timeline can learn of a deletion on reconnect before unread
  // catch-up. Index just those targets from each incoming history page,
  // never the flattened conversation on live updates.
  final _deleted = <String>{};
  bool deleted(String id) => _deleted.contains(id);

  void _recordHistory(Iterable<NostrEvent> page) {
    if (_retired) return;
    var changed = false;
    for (final event in page) {
      if (event.kind != EventKind.deletion &&
          event.kind != EventKind.nip29DeleteEvent) {
        continue;
      }
      for (final tag in event.tags) {
        if (tag.length > 1 && tag.first == 'e' && _deleted.add(tag[1])) {
          changed = true;
        }
      }
    }
    while (_deleted.length > 8192) {
      _deleted.remove(_deleted.first);
    }
    // Solo publishes the same empty list on every successful load.
    if (changed) notifyListeners();
  }

  @override
  set value(List<NostrEvent>? events) {
    // The previous timeline can finish publishing after its scope changes.
    if (!_retired) super.value = events;
  }

  @override
  void dispose() {
    _retired = true;
    super.dispose();
  }
}
