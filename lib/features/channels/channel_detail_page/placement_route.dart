part of '../channel_detail_page.dart';

/// Explicit destination identity; generic entries allow ordinary sending.
enum ChannelRoutePlacement { lookup, ordinary, solo, unresolved }

/// Resolves Solo placement at the destination, including Activity/deep links.
class ChannelDetailPage extends HookConsumerWidget {
  final Channel channel;
  final bool personalChat;

  /// Caller identity; known Solo organization always takes precedence.
  final ChannelRoutePlacement placement;
  final String? initialAssistant;
  final String? initialMessageId;
  final String? initialThreadRootId;

  /// Whether [initialMessageId] opens a thread with news, highlighted in place
  /// of opening it. See [ConversationTarget.highlightThreadOpener].
  final bool highlightThreadOpener;
  final bool focusComposer;

  /// Reads targets only once the newest window is current, which usually
  /// holds them, as for a Search hit. A page closed first reads nothing.
  final bool targetsAwaitWindow;
  final InitialThreadRouteBehavior initialThreadRouteBehavior;

  const ChannelDetailPage({
    super.key,
    required this.channel,
    this.personalChat = false,
    this.placement = ChannelRoutePlacement.lookup,
    this.initialAssistant,
    this.initialMessageId,
    this.highlightThreadOpener = false,
    this.focusComposer = false,
    this.initialThreadRootId,
    this.targetsAwaitWindow = false,
    this.initialThreadRouteBehavior = InitialThreadRouteBehavior.push,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final details = ref.watch(channelDetailsProvider(channel.id)).value;
    final current = details == null ? channel : channel.mergeDetails(details);
    // A forum reply opened from Home shows the post's thread, not the channel.
    final forumThread =
        current.isForum && focusComposer && initialThreadRootId != null;
    final (
      :messageTarget,
      :pendingTarget,
      :timelineHosted,
    ) = useOpenChannelRoute(
      ref,
      channel.id,
      registers: !forumThread,
      initialMessageId: initialMessageId,
      initialThreadRootId: initialThreadRootId,
    );
    // A resolved initial thread takes over this page, keeping its route. The
    // channel is unmounted, so it stops following and formatting its timeline.
    final inPlaceThread = useState<Widget?>(null);
    final thread = inPlaceThread.value;
    // Keeps the channel's huddle stream while a thread shows in place, so
    // opening the channel from the thread's title reads no history again. A
    // Home forum reply never shows the channel, so it opens no stream.
    if (!forumThread) {
      ref.listen(huddleLifecycleProvider(channel.id), (_, _) {});
    }
    if (thread != null) return CoveredRouteKeyboardInsets(child: thread);
    if (forumThread) {
      return CoveredRouteKeyboardInsets(
        child: ForumThreadPage(
          channelId: current.id,
          postEventId: initialThreadRootId!,
          currentPubkey: ref.watch(myPubkeyProvider),
          isMember: current.isMember,
          isArchived: current.isArchived,
          focusComposer: true,
        ),
      );
    }
    final groups = ref.watch(meGroupsProvider).value;
    // A forum shows its posts, not a timeline, so it places no target.
    if (current.isForum) pendingTarget?.placed = true;
    final placed =
        current.isPersonalChat(
          ref.watch(myPubkeyProvider),
          groups?.channels ?? const [],
        ) ||
        personalChat ||
        placement == ChannelRoutePlacement.solo;
    final lookup = ref.watch(meSearchPlacementProvider(channel.id));
    if (!placed &&
        placement != ChannelRoutePlacement.ordinary &&
        groups == null &&
        lookup.isLoading) {
      return FrostedScaffold(
        appBar: FrostedAppBar(title: Text(channel.name)),
        body: const Center(child: BuzzLoadingIndicator()),
      );
    }
    return CoveredRouteKeyboardInsets(
      child: _ResolvedChannelDetailPage(
        key: ValueKey((channel.id, placed)),
        channel: current,
        personalChat: placed,
        welcomeAgent: current.isDm
            ? ref.watch(bestieWelcomeProvider(channel.id))
            : null,
        placementKnown:
            placed ||
            groups != null ||
            placement != ChannelRoutePlacement.unresolved,
        initialAssistant: initialAssistant,
        initialMessageId: initialMessageId,
        highlightThreadOpener: highlightThreadOpener,
        initialThreadRootId: initialThreadRootId,
        messageTarget: messageTarget,
        pendingTarget: pendingTarget,
        showThreadInPlace: (thread) {
          timelineHosted.value = false;
          inPlaceThread.value = thread;
        },
        targetsAwaitWindow: targetsAwaitWindow,
        initialThreadRouteBehavior: initialThreadRouteBehavior,
        focusComposer: focusComposer,
      ),
    );
  }
}

Channel? _watchListedChannel(
  WidgetRef ref,
  String channelId, {
  required bool ignoreStreamActivity,
}) {
  Channel? findChannel(AsyncValue<List<Channel>> channels) =>
      channels.value?.where((channel) => channel.id == channelId).firstOrNull;

  if (!ignoreStreamActivity) {
    return ref.watch(channelsProvider.select(findChannel));
  }
  ref.watch(
    channelsProvider.select(
      (channels) => findChannel(channels)?.detailPageMetadata,
    ),
  );
  return findChannel(ref.read(channelsProvider));
}
