part of '../channel_messages_provider.dart';

/// A passive copy of the last published reference. Reading it never starts or
/// resumes the channel's history subscription. Null records an access denial.
final channelTimelineSnapshotProvider =
    Provider.family<ValueNotifier<List<NostrEvent>?>, String>(_snapshot);
final personalTimelineSnapshotProvider =
    Provider.family<ValueNotifier<List<NostrEvent>?>, String>(_snapshot);

ValueNotifier<List<NostrEvent>?> _snapshot(Ref ref, String _) {
  ref.watch(activeCommunityProvider.select((state) => state.value?.id));
  ref.watch(relayConfigProvider.select((config) => config.baseUrl));
  ref.watch(myPubkeyProvider);
  final snapshot = _ChannelTimelineSnapshot();
  ref.onDispose(snapshot.dispose);
  return snapshot;
}

class _ChannelTimelineSnapshot extends ValueNotifier<List<NostrEvent>?> {
  _ChannelTimelineSnapshot() : super(const []);

  bool _retired = false;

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
