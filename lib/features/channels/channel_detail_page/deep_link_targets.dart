part of '../channel_detail_page.dart';

/// Holds the page's link and unread targets loaded, even outside the window.
void _useDeepLinkTargets({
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
      unawaited(_loadDeepLinkEvents(notifier, eventIds));
      return () => notifier.releaseDeepLinkEvents(eventIds);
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
}

/// Fetch deep-link targets that may be outside the loaded channel window.
Future<void> _loadDeepLinkEvents(
  ChannelMessagesNotifier notifier,
  Set<String> eventIds,
) async {
  try {
    await notifier.loadEventsById(eventIds);
  } catch (error) {
    debugPrint('deep-link: failed to load target messages: $error');
  }
}
