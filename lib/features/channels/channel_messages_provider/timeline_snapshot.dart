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

  // Only relay-confirmed window rows are evidence. A partial refresh
  // says nothing about rows outside its cursors or about thread replies.
  final _confirmed = <String, ChannelPageCursor>{};

  void _recordWindow(ChannelWindowPage page) {
    if (_retired) return;
    final start = page.startCursor;
    final end = page.nextCursor;
    final returned = {for (final row in page.rows) row.event.id};
    final missing = {
      for (final entry in _confirmed.entries)
        if ((start == null || isChannelCursorOlder(entry.value, start)) &&
            (end == null || !isChannelCursorOlder(entry.value, end)) &&
            !returned.contains(entry.key))
          entry.key,
    };
    for (final id in missing) {
      _confirmed.remove(id);
    }
    for (final row in page.rows) {
      final event = row.event;
      _confirmed[event.id] = ChannelPageCursor(
        createdAt: event.createdAt,
        eventId: event.id,
      );
    }
    while (_confirmed.length > 8192) {
      _confirmed.remove(_confirmed.keys.first);
    }
    recordRemoved(missing);
    _recordHistory(page.aux);
  }

  void _recordHistory(Iterable<NostrEvent> page) {
    if (_retired) return;
    recordRemoved({
      for (final event in page)
        if (event.kind == EventKind.deletion ||
            event.kind == EventKind.nip29DeleteEvent)
          for (final tag in event.tags)
            if (tag.length > 1 && tag.first == 'e') tag[1],
    });
  }

  /// Only publish removals verified for this channel and query scope.
  void recordRemoved(Set<String> targets) {
    if (_retired || targets.isEmpty) return;
    final before = _deleted.length;
    _deleted.addAll(targets);
    final changed = _deleted.length != before;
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
