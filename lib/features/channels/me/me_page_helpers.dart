part of 'me_page.dart';

class _MeRetry extends StatelessWidget {
  final VoidCallback onRetry;
  const _MeRetry({required this.onRetry});
  @override
  Widget build(BuildContext context) => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Text('Couldn’t load your chats and workspaces.'),
        TextButton(onPressed: onRetry, child: const Text('Try again')),
      ],
    ),
  );
}

/// Opens the list-row action popover and clears the matching pane when requested.
Future<bool?> openConversationListDetails(
  BuildContext context,
  Channel channel,
  String? viewer, {
  required bool personal,
  bool isUnread = false,
  String? sectionId,
  ConversationMenuSession? nativeSession,
}) async {
  final pane = ConversationPaneScope.maybeOf(context);
  final result = await showConversationPopover(
    anchorContext: context,
    channel: channel,
    viewer: viewer,
    personal: personal,
    isUnread: isUnread,
    sectionId: sectionId,
    nativeSession: nativeSession,
  );
  if (result == true && context.mounted && pane?.selectedId == channel.id) {
    pane!.clear();
  }
  return result;
}

/// A Solo chat row. It opens as a personal chat in whichever sidebar
/// section the chat is filed.
class SoloChatTile extends ConsumerWidget {
  const SoloChatTile({super.key, required this.channel, this.onTap});
  final VoidCallback? onTap;
  final Channel channel;

  static void showActions(
    BuildContext context,
    Channel channel,
    String? viewer,
  ) => showChannelDetailsSheet(
    context: context,
    channel: channel,
    currentPubkey: viewer,
    personalChat: true,
  );

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final viewer = ref.watch(myPubkeyProvider);
    final legacyChannels = ref.watch(
      meGroupsProvider.select((g) => g.value?.channels ?? const <String>[]),
    );
    final messages = MessagesSectionOptions.active(context);
    // A mention or reply to you reads as the row's own unread state, wherever
    // the Solo chat is listed, and a tap opens it.
    final target = messages
        ? ref.watch(
            messagesActivityTargetsProvider.select((t) => t[channel.id]),
          )
        : null;
    final unread = ref.watch(
      meUnreadChannelIdsProvider.select((ids) => ids.contains(channel.id)),
    );
    final muted = ref.watch(
      channelMutesProvider.select(
        (m) => m.store.channels[channel.id]?.muted == true,
      ),
    );
    final markedUnread = ref.watch(
      forcedUnreadChannelIdsProvider.select((ids) => ids.contains(channel.id)),
    );
    final state = messagesRowUnread(
      channel,
      unread: unread,
      rowUnread: unread,
      attention: false,
      muted: muted,
      markedUnread: markedUnread,
      confirmedMuted: false,
      target: target,
      solo: true,
    );
    final canMarkRead = state.needsYou;
    final openTarget = MessagesSectionOptions.openTargetOf(context);
    final pane = ConversationPaneScope.maybeOf(context);
    final selected = pane?.selectedId == channel.id;
    return IosConversationMenuRow(
      onMenu: (session) => openConversationListDetails(
        context,
        channel,
        viewer,
        personal: channel.isPersonalChat(viewer, legacyChannels),
        isUnread: canMarkRead,
        nativeSession: session,
      ),
      child: _swipeToRead(
        context,
        ref,
        isUnread: canMarkRead,
        child: markMessagesRow(
          context,
          Stack(
            children: [
              if (selected)
                Positioned.fill(
                  left: MessagesSectionOptions.leadingInset(context) - Grid.xxs,
                  right: Grid.gutter - Grid.xxs,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: context.colors.primaryContainer,
                      borderRadius: BorderRadius.circular(Radii.container),
                    ),
                  ),
                ),
              Semantics(
                selected: selected,
                value: target != null ? 'Needs your attention' : null,
                child: _MeChatRow(
                  channelId: channel.id,
                  name: channel.name,
                  isUnread: state.bold,
                  unreadCount: state.count,
                  onLongPress: () => openConversationListDetails(
                    context,
                    channel,
                    viewer,
                    personal: channel.isPersonalChat(viewer, legacyChannels),
                    isUnread: canMarkRead,
                  ),
                  onTap:
                      onTap ??
                      (target != null && openTarget != null
                          ? () => openTarget(channel)
                          : null) ??
                      () => openConversation(
                        context,
                        ConversationTarget(
                          channel: channel,
                          personalChat: channel.isPersonalChat(
                            viewer,
                            legacyChannels,
                          ),
                        ),
                      ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// In Messages, Solo rows share the conversation rows' swipe to toggle
  /// read state. The surface fill keeps the action hidden until it slides.
  Widget _swipeToRead(
    BuildContext context,
    WidgetRef ref, {
    required bool isUnread,
    required Widget child,
  }) {
    if (!MessagesSectionOptions.active(context)) return child;
    return SwipeReadAction(
      contentPadding: _MeChatRow.contentPadding(context),
      isRead: !isUnread,
      onMarkRead: () =>
          toggleChannelReadState(context, ref, channel.id, isUnread: true),
      onMarkUnread: () =>
          toggleChannelReadState(context, ref, channel.id, isUnread: false),
      child: ColoredBox(color: context.colors.surface, child: child),
    );
  }
}

class _MeChatRow extends ConsumerWidget {
  const _MeChatRow({
    required this.channelId,
    required this.name,
    required this.onTap,
    required this.onLongPress,
    required this.isUnread,
    this.unreadCount = 0,
  });
  final String channelId;
  final String name;
  final bool isUnread;
  final int unreadCount;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  static EdgeInsets contentPadding(BuildContext context) => EdgeInsets.fromLTRB(
    MessagesSectionOptions.leadingInset(context),
    Grid.inventoryRowInset,
    0,
    Grid.inventoryRowInset,
  );

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final color = channelNavigationForeground(context, unread: isUnread);
    final messages = MessagesSectionOptions.active(context);
    final working = ref.watch(meWorkingAgentsProvider(channelId));
    final status = working.isEmpty ? '' : ', ${working.join(', ')} working';
    return Semantics(
      label:
          '${isUnread ? '$name, unread' : name}$status${unreadCount > 1 ? ', $unreadCount unread updates' : ''}',
      onTap: onTap,
      onLongPress: onLongPress,
      excludeSemantics: true,
      button: true,
      child: InkWell(
        borderRadius: BorderRadius.circular(Radii.container),
        onTap: onTap,
        onLongPress: usesIosConversationMenu ? null : onLongPress,
        child: Padding(
          padding: contentPadding(context),
          child: Row(
            children: [
              SizedBox(
                width: Grid.inventoryIconSize,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: ConversationRowIcon(
                    glyph: BuzzIcons.messageCircle,
                    size: Grid.inventoryIconSize,
                    color: messages && isUnread
                        ? color
                        : navigationRowIconForeground(context),
                    emphasized: messages && isUnread,
                  ),
                ),
              ),
              const SizedBox(width: Grid.inventoryLabelGap),
              Expanded(
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: navigationChatTitleTextStyle.copyWith(
                    color: color,
                    leadingDistribution: TextLeadingDistribution.even,
                    fontWeight: isUnread ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
              ),
              ConstrainedBox(
                constraints: const BoxConstraints(
                  minWidth: Grid.inventoryAccessoryWidth,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    if (unreadCount > 1 && working.isNotEmpty)
                      SoloWorkingDots(color: color),
                    InventoryStatusSlot(
                      child: unreadCount > 1
                          ? UnreadCountBadge(count: unreadCount)
                          : working.isNotEmpty
                          ? SoloWorkingDots(color: color)
                          : const SizedBox.shrink(),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// Reconnects replace the transport service while an editor may still be open.
// Retain the reviewed account/community boundary but use its current connection.
MeSync _currentMeSync(WidgetRef ref, MeSync reviewed) {
  final current = ref.read(meSyncProvider);
  if (current.community != reviewed.community ||
      current.pubkey != reviewed.pubkey) {
    throw StateError('Your account or community changed. Open Solo again.');
  }
  return current;
}

class _MeSectionEmpty extends StatelessWidget {
  const _MeSectionEmpty(this.label);
  final String label;

  @override
  // Line up with the section heading and match the other sections' empty
  // labels.
  Widget build(BuildContext context) => Padding(
    padding: EdgeInsets.only(
      left: MessagesSectionOptions.leadingInset(context),
      right: Grid.gutter,
      top: Grid.half,
      bottom: Grid.half,
    ),
    child: Align(
      alignment: Alignment.centerLeft,
      child: Text(
        label,
        style: contentListBodyTextStyle.copyWith(
          color: context.colors.onSurfaceVariant.withValues(alpha: 0.65),
        ),
      ),
    ),
  );
}
