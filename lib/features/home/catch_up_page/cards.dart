part of '../catch_up_page.dart';

double _cardMessageAvatarSize(BuildContext context) => math.min(
  64.0,
  2 * Grid.twelve +
      MediaQuery.textScalerOf(context).scale(messageBodyTextStyle.fontSize!) *
          messageBodyTextStyle.height!,
);

class _ExpandableHomeCard extends HookWidget {
  const _ExpandableHomeCard({required this.child, required this.color});
  final Color color;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final expanded = useState(false);
    final overflows = useState(false);
    final limit = MediaQuery.sizeOf(context).height / 3;
    final spring = useSpringController();
    final progress = useAnimation(spring);
    final extent = useRef(0.0);
    final magnetic = expressiveAndroid;
    final reduced = magnetic
        ? reduceMotionOf(context)
        : MediaQuery.disableAnimationsOf(context);
    final label = Text(expanded.value ? 'Show less' : 'See more');
    final buttonSpace = magnetic
        ? 48.0 * math.max(0.0, progress)
        : expanded.value
        ? 48.0
        : 0.0;
    // Only constrain the reveal while moving. At rest an open card must
    // reflow freely when its pane narrows or more content arrives.
    final moving = magnetic && spring.isAnimating;
    final height = moving && overflows.value
        ? limit + math.max(0.0, extent.value - limit) * progress
        : expanded.value
        ? double.infinity
        : limit;
    final content = Stack(
      alignment: Alignment.bottomCenter,
      children: [
        NotificationListener<ScrollMetricsNotification>(
          onNotification: (event) {
            if (event.depth == 0 && !moving) {
              extent.value =
                  event.metrics.viewportDimension +
                  event.metrics.maxScrollExtent;
              if (expanded.value) return false;
              final clipped = event.metrics.maxScrollExtent > 0;
              if (clipped != overflows.value) overflows.value = clipped;
            }
            return false;
          },
          child: Padding(
            padding: EdgeInsets.only(
              bottom:
                  buttonSpace +
                  (moving && progress > 1
                      ? math.max(0.0, height - extent.value)
                      : 0),
            ),
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: math.max(0.0, height)),
              child: SingleChildScrollView(
                primary: false,
                physics: const NeverScrollableScrollPhysics(),
                child: child,
              ),
            ),
          ),
        ),
        if (overflows.value)
          Positioned(
            left: 0,
            right: 0,
            bottom: -8,
            height: expanded.value ? 56 : math.min(96.0, limit + buttonSpace),
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: expanded.value
                    ? null
                    : LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [color.withValues(alpha: 0), color, color],
                        stops: const [0, .65, 1],
                      ),
              ),
              child: TextButton(
                onPressed: () {
                  expanded.value = !expanded.value;
                  if (magnetic) {
                    animateExpansion(
                      spring,
                      expanded: expanded.value,
                      reducedMotion: reduced,
                    );
                  }
                  if (!expanded.value) {
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (context.mounted) {
                        Scrollable.ensureVisible(
                          context,
                          alignmentPolicy:
                              ScrollPositionAlignmentPolicy.keepVisibleAtStart,
                        );
                      }
                    });
                  }
                },
                style: TextButton.styleFrom(
                  alignment: Alignment.bottomCenter,
                  padding: const EdgeInsets.only(bottom: 16),
                ),
                child: !magnetic
                    ? label
                    : Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          label,
                          const SizedBox(width: 4),
                          Transform.rotate(
                            key: const ValueKey('home-expand-arrow'),
                            angle: math.pi * progress,
                            child: const Icon(BuzzIcons.chevronDown, size: 16),
                          ),
                        ],
                      ),
              ),
            ),
          ),
      ],
    );
    if (magnetic) return content;
    return AnimatedSize(
      duration: reduced ? Duration.zero : const Duration(milliseconds: 240),
      curve: Curves.easeOutCubic,
      alignment: Alignment.topCenter,
      child: content,
    );
  }
}

class _CardMessage extends ConsumerWidget {
  const _CardMessage(
    this.text, {
    required this.channelId,
    required this.style,
    this.tags = const [],
    this.own = false,
    this.marksUnnotified = false,
  });
  final String text, channelId;
  final TextStyle style;
  final List<List<String>> tags;
  final bool own;

  /// Passed to [MessageContent.marksUnnotified]: only a card showing the
  /// original message, not a folded edit, can tell whom it notified.
  final bool marksUnnotified;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final keys = mentionedPubkeysFromTags(tags);
    requestLinkedProfiles(ref, keys);
    final profiles = keys.isEmpty
        ? const <String, UserProfile>{}
        : {
            for (final key in keys)
              key: ?ref.watch(userCacheProvider.select((p) => p[key])),
          };
    final agents = keys.isEmpty
        ? const <String>{}
        : agentPubkeysWithProfileOwners(
            knownAgentPubkeys: ref.watch(
              agentMentionPubkeysProvider(channelId),
            ),
            profileOwnedAgentPubkeys: keys.where(
              (key) => profiles[key]?.ownerPubkey != null,
            ),
          );
    final actions = context
        .findAncestorWidgetOfExactType<_ReactionBubble>()
        ?.onActions;
    return Semantics(
      container: true,
      customSemanticsActions: actions == null
          ? null
          : {const CustomSemanticsAction(label: 'Message actions'): actions},
      child: IdentityLinkChannel(
        neutralMentionChips: !own,
        channelId: channelId,
        child: MessageContent(
          content: text,
          tags: tags,
          marksUnnotified: marksUnnotified,
          baseStyle: style,
          ownMessage: own,
          externalBubble: own,
          mentionNames: keys.isEmpty
              ? const {}
              : mentionNamesWithDirectoryLabels(
                  mentionPubkeys: keys,
                  profileMentionNames: {
                    for (final key in keys) key: ?profiles[key]?.displayName,
                  },
                  directoryDisplayNames: ref.watch(
                    agentDirectoryDisplayNamesProvider,
                  ),
                  agentMentionPubkeys: agents,
                ),
          mentionLabels: watchChannelIdentityLabels(ref, channelId, keys),
          agentMentionPubkeys: agents,
          onMentionTap: (key) => showUserProfileSheet(
            context,
            key,
            names: channelIdentityNamesProvider(channelId),
          ),
        ),
      ),
    );
  }
}

NostrEvent _recapEvent(CatchUpEntry item) => NostrEvent(
  kind: item.messageKind,
  id: item.messageId,
  pubkey: item.author,
  createdAt: item.at,
  content: item.message,
  tags: item.tags,
  sig: '',
);
TimelineMessage _originalMessage(NostrEvent e) {
  final thread = parseThreadReference(e.tags);
  return TimelineMessage(
    rootId: thread.rootId,
    parentId: thread.parentId,
    mentionPubkeys: mentionedPubkeysFromTags(e.tags).toList(),
    id: e.id,
    pubkey: e.pubkey,
    createdAt: e.createdAt,
    content: e.content,
    tags: e.tags,
  );
}

typedef _ReactionEntrance = ({
  String id,
  String emoji,
  List<TimelineReaction> previous,
  Object token,
});
const _messageBubbleCorners = BorderRadius.all(Radius.circular(Grid.sm));

typedef _BubbleBuilder =
    Widget Function(
      String channelId,
      NostrEvent event,
      Widget Function(double, TimelineMessage) child, {
      Widget Function(Widget)? wrapMessage,
      Widget Function(Widget?)? layout,
      Widget? trailing,
      double avatarGutter,
    });

class _ReactionBubble extends HookConsumerWidget {
  final Color strokeColor;
  final Widget Function(Widget)? wrapMessage;
  final Widget? trailing;
  final double avatarGutter;

  const _ReactionBubble({
    required this.strokeColor,
    required this.live,
    required this.wrapMessage,
    required this.avatarGutter,
    this.trailing,
    required this.channelId,
    required this.message,
    required this.onReact,
    required this.selected,
    required this.entrance,
    required this.onActions,
    required this.onLanded,
    required this.child,
  });
  final List<TimelineReaction> live;
  final String channelId;
  final TimelineMessage message;
  final VoidCallback onReact;
  final bool selected;
  final _ReactionEntrance? entrance;
  final VoidCallback onActions;
  final ValueChanged<_ReactionEntrance> onLanded;
  final Widget Function(double) child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final reactions = live.isEmpty && entrance != null
        ? entrance!.previous
        : live;
    final own = message.pubkey == ref.watch(myPubkeyProvider);
    final container = ProviderScope.containerOf(context, listen: false);
    final motion = useAnimationController(
      duration: const Duration(milliseconds: 400),
      initialValue: 1,
    );
    final reduced = MediaQuery.disableAnimationsOf(context);
    final ready =
        !selected &&
        reactions.any(
          (r) => r.emoji == entrance?.emoji && r.reactedByCurrentUser,
        );
    useEffect(() {
      if (entrance == null || reduced) {
        motion.value = 1;
      } else if (!ready) {
        motion.value = 0;
      } else {
        final current = entrance!;
        motion.forward(from: 0).then((_) {
          if (context.mounted) onLanded(current);
        });
      }
      return null;
    }, [entrance, ready, reduced]);
    final progress = useAnimation(motion);
    final space = reactions.isEmpty
        ? 0.0
        : entrance?.previous.isEmpty == true
        ? ReactionRow.entranceLayoutCurve.transform(progress)
        : 1.0;
    final bubble = Align(
      widthFactor: 1,
      alignment: own ? Alignment.centerRight : Alignment.centerLeft,
      child: GestureDetector(
        excludeFromSemantics: true,
        onLongPress: onActions,
        child: DecoratedBox(
          position: DecorationPosition.foreground,
          decoration: BoxDecoration(
            borderRadius: _messageBubbleCorners,
            color: selected
                ? context.colors.onSurface.withValues(alpha: .10)
                : Colors.transparent,
          ),
          child: child(Grid.xs * space),
        ),
      ),
    );
    final footer = MessageFooterLayout(
      trailing: own ? trailing : null,
      footerEndPadding: own ? avatarGutter + Grid.xxs : 0,
      animateSize: entrance == null,
      overlap: Grid.xs * space,
      footer: reactions.isEmpty
          ? const SizedBox.shrink()
          : Align(
              heightFactor: space,
              alignment: own ? Alignment.topRight : Alignment.topLeft,
              widthFactor: 1,
              child: Padding(
                padding: EdgeInsets.only(
                  left: own ? 0 : avatarGutter + Grid.xxs,
                  right: own ? avatarGutter + Grid.xxs : 0,
                ),
                child: ReactionRow(
                  combined: true,
                  combinedBottomSpacing: trailing != null ? 0 : Grid.xxs,
                  enteringEmoji: entrance?.emoji,
                  strokeColor: strokeColor,
                  enteringCapsule: entrance?.previous.isEmpty ?? false,
                  entranceProgress: progress,
                  messageId: message.id,
                  channelId: channelId,
                  reactions: reactions,
                  showAddButton: true,
                  onAddReaction: onReact,
                  onToggle: (emoji) => toggleReaction(
                    context,
                    container,
                    channelId,
                    TimelineMessage(
                      id: message.id,
                      pubkey: message.pubkey,
                      createdAt: message.createdAt,
                      content: message.content,
                      reactions: reactions,
                    ),
                    emoji,
                  ),
                ),
              ),
            ),
      child: wrapMessage?.call(bubble) ?? bubble,
    );
    if (own || trailing == null) return footer;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [footer, trailing!],
    );
  }
}

class _ChannelRecap extends StatelessWidget {
  const _ChannelRecap({
    this.sender,
    this.senderTitle,
    required this.messages,
    required this.showSenderAvatars,
    required this.reactionBubble,
    this.exchange,
    required this.source,
    required this.item,
    required this.avatar,
    required this.footer,
  });
  final Widget? sender, exchange;
  final String? senderTitle;
  final List<NostrEvent> messages;
  final bool showSenderAvatars;
  final _BubbleBuilder reactionBubble;
  final String? source;
  final CatchUpEntry item;
  final Widget Function(String author, {required double size}) avatar;
  final Widget? footer;

  @override
  Widget build(BuildContext context) {
    final ink = context.colors.onSurface;
    final typography = Theme.of(context).textTheme.bodyMedium!.copyWith(
      fontFamily: 'Inter',
      fontSize: 16,
      height: 1.5,
      letterSpacing: messageBodyTextStyle.letterSpacing,
      color: ink,
    );

    final titleStyle = typography.copyWith(fontWeight: FontWeight.w600);
    final avatarSize = _cardMessageAvatarSize(context);
    final multipleAuthors = messages.map((e) => e.pubkey).toSet().length > 1;
    Widget bubble(NostrEvent event) => reactionBubble(
      item.channel.id,
      event,
      (bottomInset, message) => Container(
        padding: EdgeInsets.fromLTRB(
          Grid.xs,
          Grid.twelve,
          Grid.xs,
          Grid.twelve + bottomInset,
        ),
        decoration: BoxDecoration(
          color: _homeMessageSurface(context),
          borderRadius: _messageBubbleCorners,
        ),
        child: _ExpandableHomeCard(
          color: _homeMessageSurface(context),
          child: _CardMessage(
            message.content,
            channelId: item.channel.id,
            tags: message.tags,
            // Home folds an edit in without an edited marker.
            marksUnnotified: !message.edited,
            style: messageBodyTextStyle.copyWith(color: ink),
          ),
        ),
      ),
      avatarGutter: showSenderAvatars ? avatarSize + Grid.xxs : 0,
      wrapMessage: showSenderAvatars
          ? (content) => Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                ExcludeSemantics(child: avatar(event.pubkey, size: avatarSize)),
                const SizedBox(width: Grid.xxs),
                Flexible(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _CardByline(author: event.pubkey, at: event.createdAt),
                      content,
                    ],
                  ),
                ),
              ],
            )
          : null,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (source != null || senderTitle != null) ...[
          Semantics(
            headingLevel: 3,
            container: true,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(senderTitle ?? source!, style: titleStyle),
                if (source != null && senderTitle != null)
                  Text(source!, style: titleStyle),
              ],
            ),
          ),
          const SizedBox(height: Grid.xs),
        ],
        if (sender != null) ...[sender!, const SizedBox(height: Grid.twelve)],
        if (source != null || sender != null || senderTitle != null)
          const SizedBox(height: Grid.xxs),
        if (exchange != null)
          exchange!
        else if (sender == null)
          _CardMessage(
            item.message,
            channelId: item.channel.id,
            tags: item.tags,
            style: typography,
          )
        else if (item.channelMessages.isNotEmpty)
          for (final (index, event) in messages.indexed) ...[
            if (index > 0) const SizedBox(height: Grid.twelve),
            if (multipleAuthors && !showSenderAvatars)
              _CardByline(author: event.pubkey, at: event.createdAt),
            bubble(event),
          ]
        else
          bubble(_recapEvent(item)),
        if (footer != null) ...[const SizedBox(height: Grid.sm), footer!],
      ],
    );
  }
}

class _CardByline extends ConsumerWidget {
  const _CardByline({required this.author, required this.at, this.metaKey});
  final Key? metaKey;
  final String author;
  final int at;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final own = author == ref.watch(myPubkeyProvider);
    final profile = ref.watch(userCacheProvider.select((p) => p[author]));
    return Padding(
      padding: EdgeInsets.only(
        left: own ? 0 : messageBubbleHorizontalInset,
        right: own ? messageBubbleHorizontalInset : 0,
        bottom: Grid.quarter,
      ),
      child: MessageAuthorMeta(
        key: metaKey,
        mainAxisSize: MainAxisSize.min,
        timestampGap: Grid.half,
        displayName: own ? 'You' : profile?.label ?? shortPubkey(author),
        username: own ? null : messageUsernameLabel(profile),
        timestamp: formatMessageTime(at),
        nameColor: context.tertiaryTextColor,
        metadataColor: context.tertiaryTextColor,
        nameStyle: messageBylineTextStyle.copyWith(fontWeight: FontWeight.w500),
        metadataStyle: messageBylineTextStyle,
        timestampStyle: messageBylineTextStyle,
      ),
    );
  }
}

ButtonStyle _secondaryActionStyle(BuildContext context) => TextButton.styleFrom(
  shape: const StadiumBorder(),
  backgroundColor: context.colors.surface,
  foregroundColor: context.colors.onSurface,
);

class _SecondaryButton extends StatelessWidget {
  const _SecondaryButton({required this.label, required this.onPressed});
  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => ConstrainedBox(
    constraints: const BoxConstraints(minHeight: 48),
    child: TextButton(
      style: _secondaryActionStyle(context),
      onPressed: onPressed,
      child: Text(label),
    ),
  );
}

class _ReplyFooter extends StatelessWidget {
  const _ReplyFooter({required this.onReply, required this.onReact});
  final VoidCallback onReply;
  final VoidCallback onReact;
  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: _SecondaryButton(label: 'Reply', onPressed: onReply),
        ),
        const SizedBox(width: Grid.xxs),
        _ReactButton(onReact: onReact),
      ],
    );
  }
}

class _ReactButton extends StatelessWidget {
  const _ReactButton({required this.onReact});
  final VoidCallback onReact;
  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: 48,
    child: IconButton(
      tooltip: 'React with emoji',
      onPressed: onReact,
      style: _secondaryActionStyle(context),
      icon: const Icon(BuzzIcons.smile),
    ),
  );
}
