import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import '../channels_provider.dart';

/// When anyone last posted in a channel, for the Active filter. Loading until
/// the channel list's latest-message read covers the channel; data (null when
/// it has no messages) after that. It comes from the list's own reads and
/// live delivery, so it sends no relay requests of its own. While watched, the
/// reconnect catch-up also reads the channel's activity gap.
final channelFilterActivityProvider = Provider.autoDispose
    .family<AsyncValue<int?>, String>((ref, channelId) {
      ref.watch(_activityWatchProvider(channelId));
      return ref.watch(cachedChannelFilterActivityProvider(channelId));
    });

/// Reads existing activity without adding channels to reconnect gap queries.
final cachedChannelFilterActivityProvider = Provider.autoDispose
    .family<AsyncValue<int?>, String>((ref, channelId) {
      final notifier = ref.watch(channelsProvider.notifier);
      final (:known, :at) = ref.watch(
        channelsProvider.select((_) => notifier.activityFor(channelId)),
      );
      return known ? AsyncData(at) : const AsyncLoading();
    });

/// Holds the Active section's interest in a channel for as long as anything
/// watches its activity, across the rebuilds each activity change causes.
final _activityWatchProvider = Provider.autoDispose.family<void, String>((
  ref,
  channelId,
) {
  ref.onDispose(ref.watch(channelsProvider.notifier).watchActivity(channelId));
});

/// Holds an Active section's interest in each of [channelIds] while the
/// calling widget shows them, as watching [channelFilterActivityProvider] for
/// each would, without a provider per channel.
void useChannelActivityInterest(
  ChannelsNotifier notifier,
  Set<String> channelIds,
) {
  final held = useRef(<String, void Function()>{});
  final holder = useRef(notifier);
  void releaseAll() {
    for (final release in held.value.values) {
      release();
    }
    held.value.clear();
  }

  if (!identical(holder.value, notifier)) {
    releaseAll();
    holder.value = notifier;
  }
  held.value.removeWhere((channelId, release) {
    if (channelIds.contains(channelId)) return false;
    release();
    return true;
  });
  for (final channelId in channelIds) {
    held.value[channelId] ??= notifier.watchActivity(channelId);
  }
  useEffect(() => releaseAll, const []);
}
