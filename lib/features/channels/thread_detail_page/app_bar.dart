part of '../thread_detail_page.dart';

FrostedAppBar _threadAppBar(
  BuildContext context,
  WidgetRef ref,
  Channel? channel,
  String? currentPubkey, {
  required String rootId,
}) {
  final phone = usesPhoneConversationHeader(context);
  final stacked = phone || ConversationRailBackScope.enabledOf(context);
  final portraits =
      stacked ||
      AndroidFoldable.compactOf(context) ||
      (defaultTargetPlatform == TargetPlatform.android &&
          ConversationPaneScope.maybeOf(context) != null &&
          usesConversationPanes(
            context,
            windowSize: ProfileWorkspace.windowSizeOf(context),
          ));
  final channelDisplayName = channel == null
      ? ''
      : !portraits && channel.isDm
      ? ref.watch(
          identityNameSourcesProvider.select(
            (names) => resolveDmChannelDisplayLabel(
              channel,
              currentPubkey: currentPubkey,
              names: names,
            ),
          ),
        )
      : channel.name;
  // A thread that is the selected page of a split view has no Back: it
  // would only empty the pane.
  final implyLeading = ConversationPaneScope.showsBackOf(context);
  final usesNativeIosGlassBackButton =
      implyLeading &&
      Navigator.canPop(context) &&
      Theme.of(context).platform == TargetPlatform.iOS;

  // The title is the way into the conversation; native iOS and Flutter chrome
  // share this one action. Over its own channel it returns there, keeping any
  // work in the thread; elsewhere it opens the channel at the thread's root
  // unless covering the thread would lose a recording.
  void openConversationFromTitle(Channel channel) {
    final route = ModalRoute.of(context);
    if (route is ThreadPageRoute &&
        (route.channelTimeline?.isActive ?? false)) {
      if (!routeHoldsWork(route)) Navigator.of(context).pop();
      return;
    }
    unawaited(
      openConversation(
        context,
        // Opening a DM reads through its newest loaded message. Show it.
        ConversationTarget(
          channel: channel,
          messageId: channel.isDm ? null : rootId,
        ),
        usePane: false,
        routeBuilder: ConversationRailBackScope.enabledOf(context)
            ? (builder) => ConversationPageRoute<void>(builder: builder)
            : null,
      ),
    );
  }

  final onTitlePressed = channel == null
      ? null
      : () => openConversationFromTitle(channel);
  // Names the conversation the title opens, as Unreads does; the visible
  // subtitle alone would leave a screen reader saying only "Thread".
  final titleLabel = channelDisplayName.isEmpty
      ? null
      : 'Thread, open $channelDisplayName';

  // Own roster and profile subscriptions in the title. Reply and typing
  // updates rebuild the page without rebuilding an unchanged header.
  final portraitTitle = useMemoized(
    () => portraits && channel != null && onTitlePressed != null
        ? HookConsumer(
            builder: (context, ref, _) {
              final header = useConversationHeader(
                ref,
                channel,
                currentPubkey,
                personalChat: channel.isSolo,
              );
              if (!stacked) {
                return ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: conversationTitleMaxWidth(
                      MediaQuery.sizeOf(context).width,
                    ),
                  ),
                  child: _ThreadHeaderTitle(
                    portrait: conversationHeaderPortrait(header.avatars),
                    subtitle: header.label,
                    label: header.label.isEmpty
                        ? 'Thread'
                        : 'Thread, open ${header.label}',
                    onTap: onTitlePressed,
                  ),
                );
              }
              return PhoneConversationHeader(
                avatars: header.avatars,
                label: 'Thread',
                prefix: 'thread',
                subtitle: header.label,
                onTap: onTitlePressed,
                semanticLabel: header.label.isEmpty
                    ? 'Thread'
                    : 'Thread, open ${header.label}',
              );
            },
          )
        : null,
    [portraits, stacked, channel, currentPubkey, rootId],
  );
  return FrostedAppBar(
    horizontalInset: Theme.of(context).platform == TargetPlatform.android
        ? Grid.gutter
        : Grid.xxs,
    bottomHeight: conversationNavigationBottomPadding(context, detail: true),
    nativePaneSoftEdge: true,
    alignWithStatusRegion: true,
    stackedFoldTitle: ConversationRailBackScope.enabledOf(context),
    automaticallyImplyLeading: implyLeading,
    alwaysFrosted: true,
    nativeViewSuppressed: messageActionBackdropActive,
    nativeTitle: 'Thread',
    stackedTitle: stacked && portraitTitle != null,
    nativeSubtitle: channelDisplayName,
    onNativeTitlePressed: onTitlePressed,
    nativeTitleAccessibilityLabel: titleLabel,
    leading: usesNativeIosGlassBackButton
        ? IosGlassNavigationButton(
            key: const ValueKey('thread-ios-glass-back'),
            icon: IosGlassNavigationIcon.back,
            semanticLabel: 'Back',
            onPressed: () => Navigator.of(context).maybePop(),
            width: iosGlassChannelHeaderLeadingWidth,
            buttonCenterX: iosGlassChannelHeaderButtonCenterX,
            nativeViewSuppressed: messageActionBackdropActive,
          )
        : null,
    iconColor: context.colors.primary,
    // "Thread" over the conversation it belongs to, centered and apart from
    // Back, matching the native iOS header. Back returns to wherever the
    // thread was opened from; the title is the way into the conversation.
    centerTitle: portraitTitle == null || stacked,
    titleContentHeight: stacked ? phoneThreadHeaderHeight : 0,
    title:
        portraitTitle ??
        ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: conversationTitleMaxWidth(
              MediaQuery.sizeOf(context).width,
            ),
          ),
          child: _ThreadHeaderTitle(
            portrait: null,
            subtitle: channelDisplayName,
            label: titleLabel,
            onTap: onTitlePressed,
          ),
        ),
  );
}

/// The thread header's title. Once a conversation loads it is a button that
/// reads "Thread, open" and the name; the name beneath it is visual only.
class _ThreadHeaderTitle extends StatelessWidget {
  const _ThreadHeaderTitle({
    required this.portrait,
    required this.subtitle,
    required this.label,
    required this.onTap,
  });

  final Widget? portrait;
  final String subtitle;

  /// What a screen reader says for the button, naming the conversation it
  /// opens. Null leaves just "Thread".
  final String? label;

  /// Opens the thread's conversation. Without a loaded conversation the
  /// heading stays static rather than reading as a disabled button.
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final titleStyle = context.textTheme.titleSmall?.copyWith(
      color: context.colors.onSurface,
      fontWeight: FontWeight.w600,
    );
    final subtitleStyle = context.textTheme.bodySmall?.copyWith(
      color: context.colors.onSurfaceVariant,
    );
    final textAlign = portrait == null ? TextAlign.center : TextAlign.start;
    final heading = Padding(
      padding: const EdgeInsets.symmetric(horizontal: Grid.xxs),
      // At large text sizes a header can't fit both lines; the title stays
      // and the second line steps aside.
      child: LayoutBuilder(
        builder: (context, constraints) {
          final scaler = MediaQuery.textScalerOf(context);
          double lineHeight(TextStyle? style) =>
              scaler.scale(style?.fontSize ?? 14) * (style?.height ?? 1.2);
          // A little slack covers a fallback glyph, such as an emoji,
          // standing taller than the font's own line.
          final showSubtitle =
              subtitle.isNotEmpty &&
              lineHeight(titleStyle) + lineHeight(subtitleStyle) + Grid.half <=
                  constraints.maxHeight;
          return Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: portrait == null
                ? CrossAxisAlignment.center
                : CrossAxisAlignment.start,
            children: [
              Text(
                'Thread',
                key: const ValueKey('thread-app-bar-title'),
                textAlign: textAlign,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: titleStyle,
              ),
              if (showSubtitle)
                ExcludeSemantics(
                  child: Text(
                    subtitle,
                    key: const ValueKey('thread-app-bar-channel'),
                    textAlign: textAlign,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: subtitleStyle,
                  ),
                ),
            ],
          );
        },
      ),
    );
    final tap = onTap;
    if (tap == null) return heading;
    final avatar = portrait;
    final button = Semantics(
      button: true,
      label: label ?? 'Thread',
      excludeSemantics: true,
      onTap: tap,
      child: InkWell(
        key: const ValueKey('thread-app-bar-title-button'),
        borderRadius: BorderRadius.circular(Radii.md),
        onTap: tap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: avatar == null
              ? heading
              : Padding(
                  padding: const EdgeInsets.fromLTRB(6, 4, 10, 4),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      avatar,
                      const SizedBox(width: 4),
                      Flexible(child: heading),
                    ],
                  ),
                ),
        ),
      ),
    );
    return avatar == null
        ? button
        : Align(
            alignment: Alignment.centerLeft,
            child: NavigationButtonSurface(capsule: true, child: button),
          );
  }
}

double _threadHeaderHeight(BuildContext context) => frostedAppBarHeight(
  context,
  titleContentHeight:
      usesPhoneConversationHeader(context) ||
          ConversationRailBackScope.enabledOf(context)
      ? phoneThreadHeaderHeight
      : 0,
  bottomHeight: conversationNavigationBottomPadding(context, detail: true),
  alignWithStatusRegion: true,
  stackedFoldTitle: ConversationRailBackScope.enabledOf(context),
);
