part of '../channel_detail_page.dart';

double _scaledTextHeight(BuildContext context, TextStyle style) {
  return MediaQuery.textScalerOf(context).scale(style.fontSize ?? 0) *
      (style.height ?? 1);
}

double _twoLineAppBarTitleContentHeight(BuildContext context) {
  final titleStyle = context.textTheme.titleSmall;
  final subtitleStyle = context.textTheme.bodySmall;
  if (titleStyle == null || subtitleStyle == null) return 40;
  return max(
    40,
    _scaledTextHeight(context, titleStyle) +
        _scaledTextHeight(context, subtitleStyle),
  );
}

class _ConversationAppBarTitle extends StatelessWidget {
  const _ConversationAppBarTitle({
    required this.channel,
    required this.isChat,
    required this.label,
    required this.subtitle,
    required this.presence,
    required this.onTap,
    this.avatars = const [],
  });

  final Channel channel;
  final bool isChat;
  final List<IosNavigationAction> avatars;
  final String label;
  final String subtitle;
  final String? presence;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final prefix = channel.isDm ? 'dm' : 'channel';
    if (usesPhoneConversationHeader(context) && avatars.isNotEmpty) {
      return PhoneConversationHeader(
        isChat: isChat,
        avatars: avatars,
        label: label,
        prefix: prefix,
        onTap: onTap,
        semanticLabel: !channel.isDm && channel.visibility == 'private'
            ? '$label, Private channel'
            : label,
        badge: channel.isEphemeral
            ? _HeaderEphemeralBadge(channel: channel)
            : null,
      );
    }
    final liftedAnimatedPortrait =
        defaultTargetPlatform == TargetPlatform.iOS &&
        avatars.length == 1 &&
        DmHeaderPortrait.playsAnimation(
          avatars.first.imageUrl,
          avatars.first.avatarIsAgent,
        );
    final compactCapsule =
        defaultTargetPlatform == TargetPlatform.android && avatars.isNotEmpty;
    if (compactCapsule) {
      return Semantics(
        button: true,
        child: Align(
          alignment: Alignment.centerLeft,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: conversationTitleMaxWidth(
                MediaQuery.sizeOf(context).width,
              ),
            ),
            child: NavigationButtonSurface(
              capsule: true,
              child: Tooltip(
                message: 'Open conversation details',
                child: InkWell(
                  key: ValueKey('$prefix-header-settings-trigger'),
                  onTap: onTap,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 48),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(6, 4, 14, 4),
                      child: Row(
                        key: ValueKey('$prefix-header-text-stack'),
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          ExcludeSemantics(
                            child: SizedBox.square(
                              key: const ValueKey('dm-header-avatar'),
                              dimension: 36,
                              child: FittedBox(
                                child: DmHeaderCluster(
                                  count: avatars.length,
                                  builder: (i, size) => Transform.scale(
                                    scale: avatars[i].avatarIsAgent ? 0.9 : 1,
                                    child: DmHeaderPortrait(
                                      imageUrl: avatars[i].imageUrl,
                                      size: size,
                                      standalone: avatars.length == 1,
                                      isAgent: avatars[i].avatarIsAgent,
                                      initial: avatars[i].avatarInitial ?? '?',
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Flexible(
                            child: Text(
                              label,
                              semanticsLabel:
                                  !channel.isDm &&
                                      channel.visibility == 'private'
                                  ? '$label, Private channel'
                                  : null,
                              key: ValueKey('$prefix-header-name'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: context.textTheme.titleSmall?.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          if (channel.isEphemeral) ...[
                            const SizedBox(width: Grid.quarter),
                            _HeaderEphemeralBadge(channel: channel),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }
    final title = Semantics(
      button: true,
      child: Tooltip(
        message: 'Open conversation details',
        child: InkWell(
          key: ValueKey('$prefix-header-settings-trigger'),
          borderRadius: BorderRadius.circular(Radii.md),
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48),
            child: Column(
              key: ValueKey('$prefix-header-text-stack'),
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (defaultTargetPlatform != TargetPlatform.android &&
                        !channel.isDm &&
                        channel.visibility == 'private') ...[
                      Icon(
                        BuzzIcons.lock,
                        size: 14,
                        color: context.colors.onSurfaceVariant,
                        semanticLabel: 'Private conversation',
                      ),
                      const SizedBox(width: Grid.quarter),
                    ],
                    Flexible(
                      child: Text(
                        label,
                        key: ValueKey('$prefix-header-name'),
                        textAlign: TextAlign.center,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    if (channel.isEphemeral) ...[
                      const SizedBox(width: Grid.quarter),
                      _HeaderEphemeralBadge(channel: channel),
                    ],
                  ],
                ),
                if (subtitle.isNotEmpty)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (presence != null) ...[
                        ExcludeSemantics(
                          child: Container(
                            key: const ValueKey('dm-header-presence-dot'),
                            width: 6,
                            height: 6,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: switch (presence) {
                                'online' => context.appColors.success,
                                'away' => context.appColors.warning,
                                _ => context.colors.outline,
                              },
                            ),
                          ),
                        ),
                        const SizedBox(width: Grid.quarter),
                      ],
                      Flexible(
                        child: Text(
                          subtitle,
                          key: ValueKey(
                            channel.isDm
                                ? 'dm-header-presence'
                                : 'channel-header-member-count',
                          ),
                          textAlign: TextAlign.center,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: context.textTheme.bodySmall?.copyWith(
                            color: context.colors.onSurface.withValues(
                              alpha: 0.65,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    if (avatars.isEmpty) {
      return ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: conversationTitleMaxWidth(MediaQuery.sizeOf(context).width),
        ),
        child: title,
      );
    }
    return SizedBox(
      width: double.infinity,
      height: 56 + max(48, _twoLineAppBarTitleContentHeight(context)),
      child: Stack(
        alignment: Alignment.topCenter,
        children: [
          Positioned(
            top: liftedAnimatedPortrait ? 42 : 56,
            left: 0,
            right: 0,
            child: Center(
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: conversationTitleMaxWidth(
                    MediaQuery.sizeOf(context).width,
                  ),
                ),
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  excludeFromSemantics: true,
                  onTap: onTap,
                  child: NavigationButtonSurface(
                    capsule: true,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: Grid.sm),
                      child: title,
                    ),
                  ),
                ),
              ),
            ),
          ),
          Transform.translate(
            offset: Offset(0, liftedAnimatedPortrait ? -4 : 0),
            child: ExcludeSemantics(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onTap,
                child: DmHeaderCluster(
                  key: const ValueKey('dm-header-avatar'),
                  count: avatars.length,
                  builder: (i, size) => DmHeaderPortrait(
                    imageUrl: avatars[i].imageUrl,
                    size: size,
                    standalone: avatars.length == 1,
                    isAgent: avatars[i].avatarIsAgent,
                    initial: avatars[i].avatarInitial ?? '?',
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// The toolbar already contributes 8 dp below the title. Keep the extra
// 4 dp below the chat name so it sits directly under the portraits.
double _channelHeaderBottom(BuildContext context) =>
    usesPhoneConversationHeader(context)
    ? Grid.half
    : conversationNavigationBottomPadding(context);

FrostedAppBar _useChannelAppBar(
  BuildContext context,
  WidgetRef ref, {
  required Channel resolvedChannel,
  required bool isChat,
  required bool stableStreamChrome,
  required ValueListenable<bool> messageActionBackdropActive,
  required ({String label, List<IosNavigationAction> avatars}) dmHeader,
  required double appBarTitleContentHeight,
  required bool refreshing,
  required List<NostrEvent>? huddleEvents,
  required String? voiceAgent,
  required Future<void> Function() openChannelDetails,
}) {
  final openDetailsAction = useRef(openChannelDetails);
  openDetailsAction.value = openChannelDetails;
  final openLatestChannelDetails = useCallback(
    () => openDetailsAction.value(),
    [openDetailsAction],
  );
  // Ticks in the native header alone, so a countdown does not rebuild the
  // conversation.
  final retentionLabel = useEphemeralTooltipLabel(resolvedChannel);

  final androidHeader = Theme.of(context).platform == TargetPlatform.android;
  final headerBottom = _channelHeaderBottom(context);
  final headerInsets = duoContentInsetsOf(context);
  final implyLeading = ConversationPaneScope.showsBackOf(context);
  final headerTitleMaxWidth = conversationTitleMaxWidth(
    MediaQuery.sizeOf(context).width,
  );
  final centerTitle =
      defaultTargetPlatform != TargetPlatform.android ||
      usesPhoneConversationHeader(context);
  final headerIconColor = context.colors.primary;
  final openDetails = stableStreamChrome
      ? openLatestChannelDetails
      : openChannelDetails;
  FrostedAppBar buildHeader() => FrostedAppBar(
    horizontalInset: androidHeader ? Grid.gutter : Grid.xxs,
    bottomHeight: headerBottom,
    nativePaneSoftEdge: true,
    nativeTitleInsets: headerInsets,
    alignWithStatusRegion: true,
    automaticallyImplyLeading: implyLeading,
    hapticOnBack: androidHeader,
    alwaysFrosted: true,
    nativeViewSuppressed: messageActionBackdropActive,
    nativeTitle: dmHeader.label,
    nativeSubtitle: '',
    nativeEphemeralLabel: retentionLabel,
    nativeTitleAvatars: dmHeader.avatars,
    nativeTitleMaxWidth: headerTitleMaxWidth,
    // Loaded content stays readable while it reconnects and catches up;
    // the title capsule shows that it is not current yet.
    nativeTitleRefreshing: refreshing,
    onNativeTitlePressed: openDetails,
    nativeActions: [
      if (huddleEvents != null)
        _huddleNavigationAction(
          context,
          ref,
          resolvedChannel,
          huddleEvents,
          voiceAgent: voiceAgent,
        ),
    ],
    iconColor: headerIconColor,
    titleContentHeight: appBarTitleContentHeight,
    titleStyle: channelTitleTextStyle,
    centerTitle: centerTitle,
    title: _ConversationAppBarTitle(
      isChat: isChat,
      channel: resolvedChannel,
      avatars: dmHeader.avatars,
      label: dmHeader.label,
      subtitle: '',
      presence: null,
      onTap: () {
        if (androidHeader) unawaited(HapticFeedback.selectionClick());
        unawaited(openDetails());
      },
    ),
    actions: [
      if (huddleEvents != null)
        _HuddleButton(
          voiceAgent: voiceAgent,
          channel: resolvedChannel,
          events: huddleEvents,
        ),
    ],
  );
  final stableHeader =
      useMemoized(() => stableStreamChrome ? buildHeader() : null, [
        stableStreamChrome,
        androidHeader,
        headerBottom,
        headerInsets,
        implyLeading,
        messageActionBackdropActive,
        dmHeader.label,
        isChat,
        resolvedChannel.visibility,
        if (stableStreamChrome)
          for (final avatar in dmHeader.avatars)
            (
              avatar.label,
              avatar.avatarIdentity,
              avatar.avatarInitial,
              avatar.imageUrl,
              avatar.avatarIsAgent,
            ),
        resolvedChannel.ttlSeconds,
        resolvedChannel.ttlDeadline,
        headerTitleMaxWidth,
        refreshing,
        centerTitle,
        headerIconColor,
        appBarTitleContentHeight,
      ]);
  return stableHeader ?? buildHeader();
}

Widget? _useStickyDateOverlay(
  BuildContext context, {
  required bool visible,
  required bool stableStreamChrome,
  required double appBarTitleContentHeight,
  required ValueNotifier<StickyDateHeaderState> stickyDateHeaderState,
  required DateHeaderScrollActivity dateScrollActivity,
}) {
  final foregroundTop = visible
      ? _conversationHeaderHeight(
              context,
              titleContentHeight: appBarTitleContentHeight,
            ) +
            Grid.twelve
      : null;
  Widget? buildForeground() => foregroundTop == null
      ? null
      : Stack(
          children: [
            Positioned(
              left: 0,
              right: 0,
              top: foregroundTop,
              child: StickyDateHeader(
                key: const ValueKey('channel-sticky-date-header'),
                state: stickyDateHeaderState,
                scrollVisible: dateScrollActivity,
              ),
            ),
          ],
        );
  final stableForeground = useMemoized(
    () => stableStreamChrome ? buildForeground() : null,
    [
      stableStreamChrome,
      foregroundTop,
      stickyDateHeaderState,
      dateScrollActivity,
    ],
  );

  return stableForeground ?? buildForeground();
}
