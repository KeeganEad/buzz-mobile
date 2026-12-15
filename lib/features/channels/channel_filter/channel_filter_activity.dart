import 'package:flutter/foundation.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import '../channels_provider.dart';

/// When anyone last posted in each channel the channel list's reads have
/// covered, for the Active filter.
@immutable
class ChannelFilterActivities {
  const ChannelFilterActivities(this._known);

  // Activity time by channel, null for a covered channel with no messages.
  final Map<String, int?> _known;

  /// Loading until the channel list's latest-message read covers
  /// [channelId]; data (null when it has no messages) after that.
  AsyncValue<int?> of(String channelId) {
    final at = _known[channelId];
    return at != null || _known.containsKey(channelId)
        ? AsyncData(at)
        : const AsyncLoading();
  }

  @override
  bool operator ==(Object other) =>
      other is ChannelFilterActivities && mapEquals(_known, other._known);

  @override
  int get hashCode => Object.hashAllUnordered(_known.keys);
}

/// Every channel's activity as one value, so a list of channels watches one
/// provider however many it shows. It comes from the list's own reads and
/// live delivery, so it sends no relay requests of its own. It is read once
/// per flush in which the channel list published, however many times it
/// published, and changes only when some channel's activity has.
final channelFilterActivitiesProvider =
    Provider.autoDispose<ChannelFilterActivities>((ref) {
      // Activity is not part of the channel list's state, so no slice of the
      // list says whether it changed. A selector would have to read every
      // channel on each publish to find out. Watching the whole list only
      // marks this stale, and it is read once when next flushed.
      ref.watch(channelsProvider);
      return ChannelFilterActivities(
        ref.watch(channelsProvider.notifier).knownActivity(),
      );
    });

/// One channel's [ChannelFilterActivities.of]. While watched, the reconnect
/// catch-up also reads the channel's activity gap.
final channelFilterActivityProvider = Provider.autoDispose
    .family<AsyncValue<int?>, String>((ref, channelId) {
      ref.watch(_activityWatchProvider(channelId));
      return ref.watch(cachedChannelFilterActivityProvider(channelId));
    });

/// Reads existing activity without adding channels to reconnect gap queries.
final cachedChannelFilterActivityProvider = Provider.autoDispose
    .family<AsyncValue<int?>, String>(
      (ref, channelId) => ref.watch(
        channelFilterActivitiesProvider.select((all) => all.of(channelId)),
      ),
    );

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
