part of '../catch_up_page.dart';

class _UnreadThreadExchange extends HookConsumerWidget {
  const _UnreadThreadExchange({
    required this.replies,
    required this.expansion,
    required this.item,
    required this.cachedPreview,
    required this.avatar,
    required this.openThread,
    required this.openReply,
    required this.reactionBubble,
  });
  final List<NostrEvent> replies;
  final Map<String, String> expansion;
  final CatchUpEntry item;
  final bool cachedPreview;
  final ValueChanged<String> openThread;
  final ValueChanged<NostrEvent> openReply;
  final Widget Function(String author, {required double size}) avatar;
  final _BubbleBuilder reactionBubble;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cached = _HomeVisibility.cachedOf(context);
    final avatarSize = _cardMessageAvatarSize(context);
    final openerAvatar = useMemoized(GlobalKey.new);
    final nextAvatar = useMemoized(GlobalKey.new);
    final nextBubble = useMemoized(GlobalKey.new);
    final nextByline = useMemoized(GlobalKey.new);
    final countRow = useMemoized(GlobalKey.new);
    final me = ref.watch(myPubkeyProvider);
    final palette = ChatColors.of(context);
    Color bubbleFill(String author) =>
        author == me ? palette.outgoing : _homeMessageSurface(context);
    Widget message(
      NostrEvent event, {
      bool opener = false,
      bool grouped = false,
      bool continues = false,
      Key? avatarKey,
      Key? bubbleKey,
      Widget Function(Widget?)? layout,
    }) {
      final author = event.pubkey;
      final at = event.createdAt;
      final own = author == me;
      final fill = bubbleFill(author);
      final ink = own ? palette.foreground : context.colors.onSurface;
      return reactionBubble(
        item.channel.id,
        event,
        (bottomInset, effective) => Container(
          padding: EdgeInsets.fromLTRB(
            messageBubbleHorizontalInset,
            Grid.twelve,
            messageBubbleHorizontalInset,
            Grid.twelve + bottomInset,
          ),
          decoration: BoxDecoration(
            color: fill,
            borderRadius: _messageBubbleCorners,
          ),
          child: _CardMessage(
            effective.content,
            channelId: item.channel.id,
            tags: effective.tags,
            marksUnnotified: !effective.edited,
            own: own,
            ink: ink,
            messageId: event.id,
            expansion: expansion,
          ),
        ),
        layout: opener
            ? (bubble) {
                final aligned = bubble == null
                    ? null
                    : Align(
                        alignment: own
                            ? Alignment.centerRight
                            : Alignment.centerLeft,
                        child: bubble,
                      );
                return layout?.call(aligned) ??
                    aligned ??
                    const SizedBox.shrink();
              }
            : null,
        avatarGutter: avatarSize + Grid.xxs,
        wrapMessage: (bubble) => Row(
          mainAxisSize: opener ? MainAxisSize.min : MainAxisSize.max,
          textDirection: own ? TextDirection.rtl : TextDirection.ltr,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            SizedBox.square(
              dimension: avatarSize,
              key: avatarKey,
              child: continues ? null : avatar(author, size: avatarSize),
            ),
            const SizedBox(width: Grid.xxs),
            Flexible(
              child: Column(
                crossAxisAlignment: own
                    ? CrossAxisAlignment.end
                    : CrossAxisAlignment.start,
                children: [
                  if (!grouped)
                    _CardByline(
                      author: author,
                      at: at,
                      metaKey: bubbleKey == null ? null : nextByline,
                    ),
                  if (bubbleKey == null)
                    bubble
                  else
                    Stack(
                      children: [
                        // Measure the bubble without reparenting its message on tab switches.
                        Positioned.fill(child: SizedBox(key: bubbleKey)),
                        bubble,
                      ],
                    ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    // Keep the first run inside the painter so its visible avatar remains
    // the endpoint as individual messages expand and collapse.
    var lastInRun = 0;
    while (lastInRun + 1 < replies.length &&
        _continuesPreview(replies, lastInRun + 1)) {
      lastInRun++;
    }
    // Each reply after the first contributes a spacer and a message.
    final runLength = 2 * lastInRun + 1;
    final replyWidgets = <Widget>[
      for (final (index, reply) in replies.indexed) ...[
        if (index > 0)
          SizedBox(
            height: _continuesPreview(replies, index)
                ? Grid.quarter / 2
                : Grid.twelve,
          ),
        GestureDetector(
          key: ValueKey(('unread-reply', reply.id)),
          behavior: HitTestBehavior.opaque,
          onTap: () => openReply(reply),
          child: message(
            reply,
            grouped: _continuesPreview(replies, index),
            continues: _continuesPreview(replies, index + 1),
            avatarKey: index == lastInRun ? nextAvatar : null,
            bubbleKey: index == 0 ? nextBubble : null,
          ),
        ),
      ],
    ];
    final target = (channelId: item.channel.id, messageId: item.replyRootId);
    return _VisibleHomeValue<
      ({NostrEvent? parent, bool loading, bool deleted})
    >(
      key: ValueKey(target),
      initial: (parent: null, loading: false, deleted: false),
      requireCurrentRoute: true,
      read: (ref) {
        if (cached) return (parent: null, loading: true, deleted: false);
        final deleted = ref.watch(catchUpParentDeletedProvider(target));
        if (cachedPreview || deleted) {
          return (
            parent: deleted
                ? null
                : ref.watch(channelThreadPreviewParentProvider(target)),
            loading: false,
            deleted: deleted,
          );
        }
        final parent = ref.watch(catchUpParentProvider(target));
        return (
          parent: parent.value,
          loading: parent.isLoading,
          deleted: false,
        );
      },
      builder: (state) {
        final opener = state.deleted
            ? null
            : state.parent ??
                  (item.section == 'Mentions' &&
                          item.messageId == item.replyRootId
                      ? _recapEvent(item)
                      : null);
        if (opener != null) {
          ref.read(userCacheProvider.notifier).requestLinked([opener.pubkey]);
        }
        Widget exchange(Widget? bubble) {
          final placeholder = bubble == null;
          return _UnreadReplyCount(
            item: item,
            visibleReplies: replies.length,
            openerWidget:
                bubble ??
                Align(
                  alignment: Alignment.centerLeft,
                  child: Container(
                    key: openerAvatar,
                    padding: const EdgeInsets.symmetric(
                      horizontal: messageBubbleHorizontalInset,
                      vertical: Grid.twelve,
                    ),
                    decoration: BoxDecoration(
                      color: context.colors.surface,
                      borderRadius: _messageBubbleCorners,
                    ),
                    child: Text(
                      state.deleted
                          ? 'Original message was deleted.'
                          : state.loading
                          ? 'Loading original message…'
                          : 'Original message unavailable.',
                      style: messageBodyTextStyle.copyWith(
                        color: context.colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
            openerAvatar: openerAvatar,
            next: Column(children: replyWidgets.take(runLength).toList()),
            cachedPreview: cachedPreview,
            countRow: countRow,
            nextAvatar: nextAvatar,
            nextBubble: nextBubble,
            nextByline: nextByline,
            opener: opener,
            own: !placeholder && opener?.pubkey == me,
            onPressed: () => openThread(item.replyRootId),
          );
        }

        return Column(
          children: [
            if (opener != null)
              message(
                opener,
                opener: true,
                avatarKey: openerAvatar,
                layout: replies.isEmpty ? null : exchange,
              )
            else if (replies.isNotEmpty)
              exchange(null),
            ...replyWidgets.skip(runLength),
          ],
        );
      },
    );
  }
}

class _ThreadLoopPainter extends CustomPainter {
  const _ThreadLoopPainter(
    this.color,
    this.own,
    this.openerAvatar,
    this.countRow,
    this.nextAvatar,
    this.nextBubble,
    this.nextByline,
  );
  final GlobalKey openerAvatar;
  final GlobalKey countRow;
  final GlobalKey nextAvatar;
  final GlobalKey nextBubble;
  final GlobalKey nextByline;
  final Color color;
  final bool own;

  @override
  void paint(Canvas canvas, Size size) {
    RenderBox? anchor(GlobalKey key) {
      final box = key.currentContext?.findRenderObject();
      return box is RenderBox && box.attached && box.hasSize ? box : null;
    }

    final row = anchor(countRow);
    final avatar = anchor(nextAvatar);
    final upper = anchor(openerAvatar);
    if (row == null || avatar == null || upper == null) return;
    final painter = countRow.currentContext!
        .findAncestorRenderObjectOfType<RenderCustomPaint>();
    if (painter == null || !painter.attached || !painter.hasSize) return;
    final rowTop = row.localToGlobal(Offset.zero, ancestor: painter).dy;
    final upperEdge = upper.localToGlobal(
      Offset(0, upper.size.height),
      ancestor: painter,
    );
    final lowerEdge = avatar.localToGlobal(Offset.zero, ancestor: painter);
    final bubble = anchor(nextBubble);
    if (bubble == null) return;
    final bubbleTop = bubble.localToGlobal(Offset.zero, ancestor: painter);
    final start = upperEdge.dy;
    final opposite = (upperEdge.dx - lowerEdge.dx).abs() >= 1;
    final stemX = upperEdge.dx + avatar.size.width / 2;
    const strokeWidth = 2.5;
    var end = opposite ? bubbleTop.dy : lowerEdge.dy;
    final byline = anchor(nextByline);
    if (opposite && byline != null) {
      final origin = byline.localToGlobal(Offset.zero, ancestor: painter);
      if (stemX + strokeWidth / 2 >= origin.dx &&
          stemX - strokeWidth / 2 <= origin.dx + byline.size.width) {
        end = origin.dy;
      }
    }
    canvas.save();
    if (own) {
      canvas.translate(size.width, 0);
      canvas.scale(-1, 1);
    }
    canvas.translate((own ? size.width - stemX : stemX) - 4, 0);
    final inset = math.min(8 + strokeWidth / 2, (end - start) / 5);
    final radius = math.min(12.0, (end - start - 2 * inset) / 2);
    final loopCenter = rowTop + row.size.height / 2;
    final path = Path()
      ..moveTo(4, start + inset)
      ..lineTo(4, loopCenter - radius)
      ..cubicTo(
        4,
        loopCenter - radius / 6,
        8,
        loopCenter + radius / 2,
        15,
        loopCenter + radius / 2,
      )
      ..cubicTo(
        24,
        loopCenter + radius / 2,
        24,
        loopCenter - radius / 2,
        15,
        loopCenter - radius / 2,
      )
      ..cubicTo(
        8,
        loopCenter - radius / 2,
        4,
        loopCenter + radius / 6,
        4,
        loopCenter + radius,
      )
      ..lineTo(4, end - inset);
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeWidth = strokeWidth,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_ThreadLoopPainter old) => true;
}

class _UnreadReplyCount extends HookWidget {
  const _UnreadReplyCount({
    required this.item,
    required this.cachedPreview,
    required this.opener,
    required this.own,
    required this.onPressed,
    required this.visibleReplies,
    required this.openerWidget,
    required this.openerAvatar,
    required this.next,
    required this.countRow,
    required this.nextAvatar,
    required this.nextBubble,
    required this.nextByline,
  });
  final CatchUpEntry item;
  final bool cachedPreview;
  final NostrEvent? opener;
  final bool own;
  final VoidCallback onPressed;
  final int visibleReplies;
  final Widget openerWidget;
  final Widget next;
  final GlobalKey openerAvatar;
  final GlobalKey countRow;
  final GlobalKey nextAvatar;
  final GlobalKey nextBubble;
  final GlobalKey nextByline;

  @override
  Widget build(BuildContext context) {
    final cached = _HomeVisibility.cachedOf(context);
    final lastConfirmedHidden = useRef<int?>(null);
    return _VisibleHomeValue<AsyncValue<ThreadSummary?>?>(
      initial: null,
      requireCurrentRoute: true,
      // Channel windows serve stream messages only, so forum openers skip the
      // lookup and use the generic thread link. A card that already omits
      // unread replies uses it too, so busy threads don't query the relay on
      // every live reply.
      read: (ref) {
        if (cached) return null;
        final opener = this.opener;
        if (opener == null) {
          final watchCached = ref.watch(watchCachedThreadSummaryProvider);
          return AsyncData(watchCached(ref, item.channel.id, item.replyRootId));
        }
        if (item.channelMessages.length > visibleReplies ||
            opener.id != item.replyRootId ||
            !EventKind.channelWindowPageKinds.contains(opener.kind)) {
          return null;
        }
        final provider = homeThreadSummaryProvider((
          channelId: item.channel.id,
          messageId: opener.id,
          createdAt: opener.createdAt,
          newestReply: item.channelMessages.last.id,
        ));
        if (cachedPreview && !ref.exists(provider)) return null;
        return ref.watch(provider);
      },
      builder: (lookup) {
        if (lookup?.isLoading != true) {
          final summary = lookup?.value;
          lastConfirmedHidden.value =
              summary != null &&
                  !summary.isCountPending &&
                  !summary.isLowerBound &&
                  summary.replyCount >= item.channelMessages.length
              ? summary.replyCount - visibleReplies
              : null;
        }
        final hidden = lastConfirmedHidden.value;
        if (hidden == 0) {
          return Column(
            children: [
              openerWidget,
              const SizedBox(height: Grid.twelve),
              next,
            ],
          );
        }
        final label = hidden == null
            ? 'See all replies'
            : '$hidden more ${hidden == 1 ? 'reply' : 'replies'}';
        return CustomPaint(
          painter: _ThreadLoopPainter(
            Color.lerp(
              _homeMessageSurface(context),
              context.colors.onSurface,
              0.08,
            )!,
            own,
            openerAvatar,
            countRow,
            nextAvatar,
            nextBubble,
            nextByline,
          ),
          child: Column(
            children: [
              openerWidget,
              Padding(
                key: countRow,
                padding: EdgeInsets.symmetric(
                  horizontal:
                      _cardMessageAvatarSize(context) +
                      Grid.xxs +
                      messageBubbleHorizontalInset,
                ),
                child: Align(
                  alignment: own ? Alignment.centerRight : Alignment.centerLeft,
                  child: TextButton(
                    onPressed: onPressed,
                    style: TextButton.styleFrom(
                      minimumSize: const Size(44, 44),
                      padding: EdgeInsets.zero,
                      alignment: own
                          ? Alignment.centerRight
                          : Alignment.centerLeft,
                    ),
                    child: Text(label),
                  ),
                ),
              ),
              next,
            ],
          ),
        );
      },
    );
  }
}

class _PreviewAuthors extends StatelessWidget {
  const _PreviewAuthors({
    required this.authors,
    required this.cardColor,
    required this.size,
    required this.avatar,
  });
  final List<String> authors;
  final double size;
  final Color cardColor;
  final Widget Function(String author, {required double size}) avatar;
  @override
  Widget build(BuildContext context) {
    final count = authors.length;
    // Fit a regular polygon into the existing square, with equal overlaps.
    const overlap = Grid.quarter;
    final start = count.isEven ? -3 * math.pi / 4 : -math.pi / 2;
    final points = [
      for (var i = 0; i < count; i++)
        Offset.fromDirection(start + 2 * math.pi * i / count),
    ];
    final bounds = Rect.fromLTRB(
      points.map((p) => p.dx).reduce(math.min),
      points.map((p) => p.dy).reduce(math.min),
      points.map((p) => p.dx).reduce(math.max),
      points.map((p) => p.dy).reduce(math.max),
    );
    // Neighboring centers are one chord apart. Add the overlap to that
    // chord to get the face diameter, fitting the longest axis exactly.
    final radius =
        (size - overlap) / (bounds.longestSide + 2 * math.sin(math.pi / count));
    final diameter = size - radius * bounds.longestSide;
    final positions = [
      for (final point in points)
        (point - bounds.center) * radius +
            Offset((size - diameter) / 2, (size - diameter) / 2),
    ];
    return ExcludeSemantics(
      child: SizedBox.square(
        key: const ValueKey('inbox-dm-avatars'),
        dimension: size,
        child: Stack(
          children: [
            for (final (i, author) in authors.indexed)
              Positioned.fromRect(
                rect: positions[i] & Size.square(diameter),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: cardColor,
                    border: Border.all(
                      color: cardColor,
                      width: Grid.quarter,
                      strokeAlign: BorderSide.strokeAlignOutside,
                    ),
                  ),
                  child: avatar(author, size: diameter),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
