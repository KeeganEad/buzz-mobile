import 'package:buzz/shared/widgets/adaptive_conversation_pane.dart';
import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import 'channel.dart';
import 'channel_detail_page.dart';
import 'channels_provider.dart';
import 'membership_authority_store.dart';
import 'package:buzz/shared/channels/open_channel_routes.dart';

/// What a tap on a message, notification or search result opens.
class ConversationTarget {
  const ConversationTarget({
    required this.channel,
    this.threadRootId,
    this.messageId,
    this.focusComposer = false,
    this.placement = ChannelRoutePlacement.lookup,
    this.personalChat = false,
    this.awaitsWindow = false,
  });

  final Channel channel;

  /// The thread's root, when the target is a reply in a thread.
  final String? threadRootId;

  /// The message to land on, in the thread or the channel.
  final String? messageId;
  final bool focusComposer;
  final ChannelRoutePlacement placement;
  final bool personalChat;

  /// Reads the target once the channel's newest window is current, as for a
  /// Search hit that window usually holds.
  final bool awaitsWindow;

  /// Whether this opens somewhere specific, not just the channel.
  bool get isAnchored => threadRootId != null || messageId != null;

  Widget buildPage([MembershipAuthorityStore? scope]) => ChannelDetailPage(
    openingAuthorities: scope,
    channel: channel,
    placement: placement,
    personalChat: personalChat,
    initialMessageId: messageId,
    initialThreadRootId: threadRootId,
    focusComposer: focusComposer,
    targetsAwaitWindow: awaitsWindow,
    // A member's thread is the page itself, so one Back leaves it. A
    // non-member's thread opens over the channel, which keeps Join.
    initialThreadRouteBehavior: channel.isMember
        ? InitialThreadRouteBehavior.inPlace
        : InitialThreadRouteBehavior.push,
  );
}

/// Opens [target] as one page: its thread when it is a thread reply, else the
/// channel at its message. Every entry point opens a conversation here:
///
/// - A plain open, with no message or thread, of a pane's selected chat keeps
///   it, opened at a message or not. Pass [returnToChat] for a pin, which also
///   closes the pages over it unless one holds work. A thread shown in place of
///   its channel is not the chat, so the open returns to the channel.
/// - A plain open elsewhere keeps a page already showing the channel's
///   timeline where the open would land. A thread shown in place of its
///   channel never counts.
/// - Anything else opens a new page. In a pane it takes the selection, and a
///   targeted open, at a message or thread, opens again even when selected.
///
/// [selectionId] names the pane selection; it defaults to the message, else the
/// channel. Pass [usePane] false for a route that belongs on the navigator
/// stack, such as a link inside a conversation. [routeBuilder] makes a pushed
/// route, an ordinary page route by default. Pass [replacing] from a stand-in
/// for this conversation, such as its Unreads page, so the conversation takes
/// its place rather than returning to it. Pass [navigator] to open on a
/// navigator that outlives [context], which then only needs to be above it.
Future<void> openConversation(
  BuildContext context,
  ConversationTarget target, {
  String? selectionId,
  VoidCallback? onOpened,
  bool usePane = true,
  bool allowCoveringPaneRecording = false,
  bool replacing = false,
  bool returnToChat = false,
  NavigatorState? navigator,
  PageRoute<void> Function(WidgetBuilder builder)? routeBuilder,
}) async {
  final id = selectionId ?? target.messageId ?? target.channel.id;
  // A quiet directory response can replace the tapped row before the
  // navigator builds its first frame. Track the id from the tap onward.
  final container = ProviderScope.containerOf(context, listen: false);
  final authorities = container.read(membershipAuthorityStoreProvider);
  final channel = target.channel;
  final firstOpen = !authorities.tracks(channel.id);
  authorities.acceptChannel(channel);
  if (firstOpen &&
      authorities.tracks(channel.id) &&
      container.exists(channelsProvider) &&
      container.read(channelsProvider).asData != null) {
    final listed = container
        .read(channelsProvider.notifier)
        .channelById(channel.id);
    if (listed != null) authorities.acceptChannel(listed);
  }
  Widget builder(BuildContext _) => target.buildPage(authorities);
  // A lookup, not a dependency: the caller doesn't rebuild with the pane.
  final pane = usePane && navigator == null
      ? context.getInheritedWidgetOfExactType<ConversationPaneScope>()?.notifier
      : null;
  final stack = pane != null
      ? pane.detailNavigator
      : navigator ?? Navigator.of(context);
  final plain = !replacing && !target.isAnchored;
  final routes = plain ? container.read(openChannelRoutesProvider) : null;
  // The selected page may be this channel's thread, shown in place of it.
  final threadInPlace =
      routes != null &&
      pane != null &&
      pane.selectedId == id &&
      routes.showsThreadInPlace(target.channel.id, pane.selectionKey);
  if (plain && pane != null && pane.selectedId == id && !threadInPlace) {
    if (returnToChat) {
      openPinnedConversation(context, id, builder);
    } else if (!pane.reveal()) {
      return;
    }
    onOpened?.call();
    return;
  }
  if (routes != null && stack != null) {
    final shown = routes.latest(target.channel.id, shownOn: stack);
    if (shown != null) {
      if (pane != null && !pane.reveal()) return;
      // Selected by a message, as from a Home card, it is now selected by
      // the channel, so its row highlights and leaving it clears the pane.
      if (pane != null && shown.isSelectedPage(pane.selectionKey)) {
        pane.reselect(id);
      }
      onOpened?.call();
      return;
    }
  }
  if (pane != null) {
    if (pane.open(id, builder, reopen: !plain || threadInPlace)) {
      onOpened?.call();
    }
    return;
  }
  // A page over the conversation hides it, ending a voice note it holds.
  if (!replacing &&
      !mayCoverConversation(
        context,
        navigator: stack,
        includeNested: !allowCoveringPaneRecording,
      )) {
    return;
  }
  final route =
      routeBuilder?.call(builder) ?? MaterialPageRoute<void>(builder: builder);
  final closed = replacing ? stack!.pushReplacement(route) : stack!.push(route);
  onOpened?.call();
  await closed;
}
