import 'package:flutter_hooks/flutter_hooks.dart';
import '../channels_provider.dart';

/// Holds an Active section's interest in each of [channelIds] while the
/// calling widget shows them, so the reconnect catch-up also reads those
/// channels' activity gaps.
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
