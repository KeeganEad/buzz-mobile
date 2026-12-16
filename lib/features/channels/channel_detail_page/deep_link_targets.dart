part of '../channel_detail_page.dart';

/// Holds the page's link and unread targets loaded, even outside the window.
/// Returns the targets whose read answered without finding them.
Set<String> _useDeepLinkTargets({
  required Channel channel,
  required ChannelMessagesNotifier notifier,
  required bool targetsAwaitWindow,
  required ChannelMessageTarget? messageTarget,
  required String? initialMessageId,
  required String? initialThreadRootId,
  required String? initialOldestOrdinaryUnreadMessageId,
  required Set<String> initialForcedUnreadMessageIds,
}) {
  // Rebuilds follow the window's load, so this latches once it is current.
  final targetsDue = useRef(!targetsAwaitWindow);
  targetsDue.value |= !notifier.windowRefreshDue;
  final missing = useState<Set<String>>(const {});
  useEffect(
    () {
      if (channel.isForum || (!targetsDue.value && messageTarget == null)) {
        return null;
      }
      final eventIds = {
        ?initialMessageId,
        ?initialThreadRootId,
        ?initialOldestOrdinaryUnreadMessageId,
        ...initialForcedUnreadMessageIds,
      };
      if (eventIds.isEmpty) return null;
      var current = true;
      unawaited(
        _loadDeepLinkEvents(notifier, eventIds).then((loaded) {
          if (!current || !loaded) return;
          missing.value = {
            for (final id in eventIds)
              if (!notifier.hasDeepLinkEvent(id)) id,
          };
        }),
      );
      return () {
        current = false;
        notifier.releaseDeepLinkEvents(eventIds);
      };
    },
    [
      channel.id,
      targetsDue.value,
      messageTarget,
      initialMessageId,
      initialThreadRootId,
      initialOldestOrdinaryUnreadMessageId,
      initialForcedUnreadMessageIds,
    ],
  );
  return missing.value;
}

/// Fetch deep-link targets that may be outside the loaded channel window.
/// Completes true once the relay has answered.
Future<bool> _loadDeepLinkEvents(
  ChannelMessagesNotifier notifier,
  Set<String> eventIds,
) async {
  try {
    await notifier.loadEventsById(eventIds);
    return true;
  } catch (error) {
    debugPrint('deep-link: failed to load target messages: $error');
    return false;
  }
}
