part of '../catch_up_page.dart';

double _cardMessageAvatarSize(BuildContext context) => math.min(
  64.0,
  2 * Grid.twelve +
      MediaQuery.textScalerOf(context).scale(messageBodyTextStyle.fontSize!) *
          messageBodyTextStyle.height!,
);

// iOS can toggle Reduce Motion without changing MediaQuery.disableAnimations.
class _PreviewMotionObserver extends WidgetsBindingObserver {
  _PreviewMotionObserver(this.onChanged);
  final VoidCallback onChanged;

  @override
  void didChangeAccessibilityFeatures() => onChanged();
}

bool _usePreviewReducedMotion(BuildContext context) {
  final dispatcher = View.of(context).platformDispatcher;
  final motion = useState(dispatcher.accessibilityFeatures.reduceMotion);
  useEffect(() {
    if (defaultTargetPlatform != TargetPlatform.iOS) return null;
    final observer = _PreviewMotionObserver(() {
      motion.value = dispatcher.accessibilityFeatures.reduceMotion;
    });
    WidgetsBinding.instance.addObserver(observer);
    return () => WidgetsBinding.instance.removeObserver(observer);
  }, [dispatcher]);
  return reduceMotionOf(context);
}

class _ExpandableHomeCard extends HookWidget {
  const _ExpandableHomeCard({
    super.key,
    required this.child,
    required this.color,
    this.foreground,
    required this.initiallyExpanded,
    this.onExpansionChanged,
  });
  final Color color;
  final Color? foreground;
  final bool initiallyExpanded;
  final ValueChanged<bool>? onExpansionChanged;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final expanded = useState(initiallyExpanded);
    final overflows = useRef(false);
    final body = useFocusNode(
      canRequestFocus: false,
      skipTraversal: true,
      descendantsAreFocusable: expanded.value || !overflows.value,
    );
    // Keeps the layout, and the focus inside it, when reduced motion turns on
    // or off and the AnimatedSize around it comes or goes.
    final layoutKey = useMemoized(GlobalKey.new);
    final reduced = _usePreviewReducedMotion(context);
    final spring = useSpringController();
    final magnetic = expressiveAndroid;
    useEffect(() {
      if (magnetic && (!spring.isAnimating || reduced)) {
        spring.value = expanded.value ? 1 : 0;
      }
      return null;
    }, [spring, reduced, magnetic]);
    final progress = useAnimation(spring);
    final label = Text(
      _PreviewButton.label(expanded.value),
      textAlign: TextAlign.center,
    );
    final limit =
        4 *
        MediaQuery.textScalerOf(context).scale(chatBodyTextStyle.fontSize!) *
        chatBodyTextStyle.height!;
    final themeLabel =
        TextButtonTheme.of(context).style?.textStyle?.resolve(const {}) ??
        Theme.of(context).textTheme.labelLarge!;
    // For measurement only: Text applies Bold Text and the spacing overrides
    // to the button's label itself, so the render object resolves them here
    // to measure the same label. The button keeps the theme style, which
    // Material would otherwise animate when Bold Text changes.
    final labelStyle = themeLabel.merge(
      TextStyle(
        fontWeight: MediaQuery.boldTextOf(context) ? FontWeight.bold : null,
        height: MediaQuery.maybeLineHeightScaleFactorOverrideOf(context),
        letterSpacing: MediaQuery.maybeLetterSpacingOverrideOf(context),
        wordSpacing: MediaQuery.maybeWordSpacingOverrideOf(context),
      ),
    );
    final layout = KeyedSubtree(
      key: layoutKey,
      child: _PreviewLayout(
        limit: limit,
        expanded: expanded.value,
        progress: magnetic && !reduced
            ? progress
            : expanded.value
            ? 1
            : 0,
        fadeColor: color,
        labelStyle: labelStyle,
        textScaler: MediaQuery.textScalerOf(context),
        onOverflowChanged: (value) {
          if (!context.mounted) return;
          overflows.value = value;
          body.descendantsAreFocusable = expanded.value || !value;
        },
        // The clip hides controls from sight but not from focus traversal, so a
        // collapsed preview takes its message out of traversal and its button
        // is the way in. Collapsing also moves focus off a control it hides.
        body: Focus.withExternalFocusNode(
          focusNode: body,
          includeSemantics: false,
          child: child,
        ),
        // Built during layout, and only once the body is known to overflow.
        button: LayoutBuilder(
          builder: (_, constraints) => constraints.maxHeight == 0
              ? const SizedBox.shrink()
              : TextButton(
                  onPressed: () {
                    expanded.value = !expanded.value;
                    if (magnetic) {
                      animateExpansion(
                        spring,
                        expanded: expanded.value,
                        reducedMotion: reduced,
                      );
                    }
                    onExpansionChanged?.call(expanded.value);
                    if (!expanded.value) {
                      WidgetsBinding.instance.addPostFrameCallback((_) {
                        if (context.mounted) {
                          Scrollable.ensureVisible(
                            context,
                            alignmentPolicy: ScrollPositionAlignmentPolicy
                                .keepVisibleAtStart,
                          );
                        }
                      });
                    }
                  },
                  style: TextButton.styleFrom(
                    foregroundColor: foreground,
                    textStyle: themeLabel,
                    minimumSize: _PreviewButton.minimum,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    visualDensity: VisualDensity.standard,
                    padding: _PreviewButton.padding,
                  ),
                  child: _PreviewButton.arrowWidth(constraints.maxWidth) == 0
                      ? label
                      : Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(child: label),
                            const SizedBox(width: 4),
                            Transform.rotate(
                              key: const ValueKey('home-expand-arrow'),
                              angle: math.pi * progress,
                              child: const Icon(
                                BuzzIcons.chevronDown,
                                size: 16,
                              ),
                            ),
                          ],
                        ),
                ),
        ),
      ),
    );
    // A zero-duration AnimatedSize still resizes from inside its own layout,
    // which asserts in debug, so reduced motion skips it entirely.
    if (reduced || magnetic) return layout;
    return AnimatedSize(
      duration: const Duration(milliseconds: 240),
      curve: Curves.easeOutCubic,
      alignment: Alignment.topCenter,
      child: layout,
    );
  }
}

enum _PreviewSlot { body, button }

/// The expansion control's fixed geometry, shared by the button and by the
/// layout's dry and intrinsic sizing.
abstract final class _PreviewButton {
  static const padding = EdgeInsets.symmetric(horizontal: 16, vertical: 8);
  static String label(bool expanded) => expanded ? 'Show less' : 'See more';
  static double arrowWidth(double width) =>
      expressiveAndroid && width >= 100 ? 20 : 0;
  static const minimum = Size(48, 48);
}

/// Shows [body] clipped to [limit] with a fade and a button row below it,
/// deciding whether the body overflows during layout so the size is right on
/// the first frame. [button] gets zero constraints unless the body overflows,
/// so a [LayoutBuilder] there builds the control only when it is needed. Dry
/// layout and intrinsics measure the button from its label instead.
class _PreviewLayout
    extends SlottedMultiChildRenderObjectWidget<_PreviewSlot, RenderBox> {
  const _PreviewLayout({
    required this.limit,
    required this.progress,
    required this.expanded,
    required this.fadeColor,
    required this.labelStyle,
    required this.textScaler,
    required this.onOverflowChanged,
    required this.body,
    required this.button,
  });
  final double limit, progress;
  final bool expanded;
  final Color fadeColor;
  final TextStyle labelStyle;
  final TextScaler textScaler;
  final ValueChanged<bool> onOverflowChanged;
  final Widget body, button;

  @override
  Iterable<_PreviewSlot> get slots => _PreviewSlot.values;

  @override
  Widget childForSlot(_PreviewSlot slot) => switch (slot) {
    _PreviewSlot.body => body,
    _PreviewSlot.button => button,
  };

  @override
  _RenderPreview createRenderObject(BuildContext context) => _RenderPreview(
    limit,
    progress,
    expanded,
    fadeColor,
    labelStyle,
    textScaler,
    Directionality.of(context),
    onOverflowChanged,
  );

  @override
  void updateRenderObject(BuildContext context, _RenderPreview renderObject) {
    renderObject
      ..limit = limit
      ..progress = progress
      ..expanded = expanded
      ..fadeColor = fadeColor
      ..labelStyle = labelStyle
      ..textScaler = textScaler
      ..textDirection = Directionality.of(context)
      ..onOverflowChanged = onOverflowChanged;
  }
}

class _RenderPreview extends RenderBox
    with SlottedContainerRenderObjectMixin<_PreviewSlot, RenderBox> {
  _RenderPreview(
    this._limit,
    this._progress,
    this._expanded,
    this._fadeColor,
    this._labelStyle,
    this._textScaler,
    this._textDirection,
    this.onOverflowChanged,
  );

  /// Told after the frame whenever layout finds the body newly overflowing
  /// or fitting, since widgets can't rebuild during layout.
  ValueChanged<bool> onOverflowChanged;
  // Null until the first layout, which always reports: the card's state
  // can outlive a render object.
  bool? _reportedOverflow;

  double _progress;
  set progress(double value) {
    if (_progress == value) return;
    _progress = value;
    markNeedsLayout();
  }

  double _visibleHeight(double height) =>
      limit + (height - limit) * math.max(0.0, _progress);
  double get _clipHeight => _visibleHeight(_body.size.height);

  double get limit => _limit;
  double _limit;
  set limit(double value) {
    if (value == _limit) return;
    _limit = value;
    markNeedsLayout();
  }

  bool get expanded => _expanded;
  bool _expanded;
  set expanded(bool value) {
    if (value == _expanded) return;
    _expanded = value;
    markNeedsLayout();
  }

  Color get fadeColor => _fadeColor;
  Color _fadeColor;
  set fadeColor(Color value) {
    if (value == _fadeColor) return;
    _fadeColor = value;
    markNeedsPaint();
  }

  TextStyle get labelStyle => _labelStyle;
  TextStyle _labelStyle;
  set labelStyle(TextStyle value) {
    if (value == _labelStyle) return;
    _labelStyle = value;
    markNeedsLayout();
  }

  TextScaler get textScaler => _textScaler;
  TextScaler _textScaler;
  set textScaler(TextScaler value) {
    if (value == _textScaler) return;
    _textScaler = value;
    markNeedsLayout();
  }

  TextDirection get textDirection => _textDirection;
  TextDirection _textDirection;
  set textDirection(TextDirection value) {
    if (value == _textDirection) return;
    _textDirection = value;
    markNeedsLayout();
  }

  /// The size the expansion button takes within [maxWidth], measured without
  /// building it: its label, wrapped to the width left inside its padding,
  /// plus that padding and its minimum size.
  Size _buttonSize(double maxWidth) {
    final arrow = _PreviewButton.arrowWidth(maxWidth);
    final label =
        TextPainter(
          text: TextSpan(
            text: _PreviewButton.label(_expanded),
            style: labelStyle,
          ),
          textAlign: TextAlign.center,
          textDirection: textDirection,
          textScaler: textScaler,
        )..layout(
          maxWidth: math.max(
            0,
            maxWidth - arrow - _PreviewButton.padding.horizontal,
          ),
        );
    const minimum = _PreviewButton.minimum;
    final size = Size(
      math.min(
        maxWidth,
        math.max(
          minimum.width,
          label.width + arrow + _PreviewButton.padding.horizontal,
        ),
      ),
      math.max(minimum.height, label.height + _PreviewButton.padding.vertical),
    );
    label.dispose();
    return size;
  }

  Size _overflowingSize(Size body, Size button) => Size(
    math.max(body.width, button.width),
    _visibleHeight(body.height) + button.height,
  );

  RenderBox get _body => childForSlot(_PreviewSlot.body)!;
  RenderBox get _button => childForSlot(_PreviewSlot.button)!;

  bool _overflows = false;
  bool get _clipped => _overflows && _progress < 1;
  final _clip = LayerHandle<ClipRectLayer>();

  BoxConstraints _bodyConstraints(BoxConstraints constraints) => BoxConstraints(
    minWidth: constraints.minWidth,
    maxWidth: constraints.maxWidth,
  );

  BoxConstraints _buttonConstraints(BoxConstraints constraints) =>
      BoxConstraints(maxWidth: constraints.maxWidth);

  @override
  Size computeDryLayout(covariant BoxConstraints constraints) {
    final body = _body.getDryLayout(_bodyConstraints(constraints));
    if (body.height <= limit) return constraints.constrain(body);
    return constraints.constrain(
      _overflowingSize(body, _buttonSize(constraints.maxWidth)),
    );
  }

  @override
  void performLayout() {
    final body = _body
      ..layout(_bodyConstraints(constraints), parentUsesSize: true);
    _overflows = body.size.height > limit;
    if (_overflows != _reportedOverflow) {
      final overflows = _overflows;
      _reportedOverflow = overflows;
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => onOverflowChanged(overflows),
      );
    }
    if (!_overflows) {
      _button.layout(const BoxConstraints.tightFor(width: 0, height: 0));
      size = constraints.constrain(body.size);
      return;
    }
    _button.layout(_buttonConstraints(constraints), parentUsesSize: true);
    assert(() {
      final measured = _buttonSize(constraints.maxWidth);
      final built = _button.size;
      if ((measured.width - built.width).abs() > .01 ||
          (measured.height - built.height).abs() > .01) {
        throw FlutterError(
          'The Inbox preview measured its button at $measured, but it laid '
          'out at $built. Keep _buttonSize in step with the button style.',
        );
      }
      return true;
    }());
    final top = _clipHeight;
    size = constraints.constrain(_overflowingSize(body.size, _button.size));
    (_button.parentData! as BoxParentData).offset = Offset(
      (size.width - _button.size.width) / 2,
      top,
    );
  }

  double _intrinsicWidth(double body) =>
      _body.getMaxIntrinsicHeight(body) > limit
      ? math.max(body, _buttonSize(double.infinity).width)
      : body;

  double _intrinsicHeight(double width, double body) => body > limit
      ? _overflowingSize(Size(0, body), _buttonSize(width)).height
      : body;

  @override
  double computeMinIntrinsicWidth(double height) => math.min(
    _intrinsicWidth(_body.getMinIntrinsicWidth(height)),
    computeMaxIntrinsicWidth(height),
  );

  @override
  double computeMaxIntrinsicWidth(double height) =>
      _intrinsicWidth(_body.getMaxIntrinsicWidth(height));

  @override
  double computeMinIntrinsicHeight(double width) =>
      _intrinsicHeight(width, _body.getMinIntrinsicHeight(width));

  @override
  double computeMaxIntrinsicHeight(double width) =>
      _intrinsicHeight(width, _body.getMaxIntrinsicHeight(width));

  @override
  double? computeDistanceToActualBaseline(TextBaseline baseline) =>
      _body.getDistanceToActualBaseline(baseline);

  @override
  void paint(PaintingContext context, Offset offset) {
    if (_clipped) {
      _clip.layer = context.pushClipRect(
        needsCompositing,
        offset,
        Offset.zero & Size(size.width, _clipHeight),
        (context, offset) => context.paintChild(_body, offset),
        oldLayer: _clip.layer,
      );
      // Shrink the fade with the hidden text. The Android spring can dip
      // a fraction of a pixel below full height after its first overshoot.
      final hidden = _body.size.height - _clipHeight;
      if (hidden >= 1) {
        final height = math.min(limit / 4, hidden);
        final fade = Rect.fromLTWH(
          offset.dx,
          offset.dy + _clipHeight - height,
          size.width,
          height,
        );
        context.canvas.drawRect(
          fade,
          Paint()
            ..shader = LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [fadeColor.withValues(alpha: 0), fadeColor],
            ).createShader(fade),
        );
      }
    } else {
      _clip.layer = null;
      context.paintChild(_body, offset);
    }
    if (_overflows) {
      context.paintChild(
        _button,
        offset + (_button.parentData! as BoxParentData).offset,
      );
    }
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    if (_overflows) {
      final hit = result.addWithPaintOffset(
        offset: (_button.parentData! as BoxParentData).offset,
        position: position,
        hitTest: (result, position) =>
            _button.hitTest(result, position: position),
      );
      if (hit) return true;
      if (_clipped && position.dy >= _clipHeight) return false;
    }
    return _body.hitTest(result, position: position);
  }

  // Keeps the clipped part of the body, such as a link below the fourth line,
  // out of the semantics tree until the preview expands.
  @override
  Rect? describeApproximatePaintClip(RenderObject child) =>
      child == _body && _clipped
      ? Offset.zero & Size(size.width, _clipHeight)
      : null;

  @override
  void visitChildrenForSemantics(RenderObjectVisitor visitor) {
    visitor(_body);
    if (_overflows) visitor(_button);
  }

  @override
  void dispose() {
    _clip.layer = null;
    super.dispose();
  }
}

class _CardMessage extends ConsumerWidget {
  const _CardMessage(
    this.text, {
    required this.channelId,
    required this.ink,
    this.tags = const [],
    this.own = false,
    this.marksUnnotified = false,
    required this.messageId,
    required this.expansion,
  });
  final String text, channelId, messageId;
  final Color ink;
  final List<List<String>> tags;
  final bool own;
  final Map<String, String> expansion;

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
    final body = Semantics(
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
          baseStyle: chatBodyTextStyle.copyWith(color: ink),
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
    return _ExpandableHomeCard(
      key: ValueKey((messageId, text)),
      initiallyExpanded: expansion[messageId] == text,
      onExpansionChanged: (expanded) {
        if (expanded) {
          expansion[messageId] = text;
        } else {
          expansion.remove(messageId);
        }
      },
      foreground: own ? ink : null,
      color: own
          ? ChatColors.of(context).outgoing
          : _homeMessageSurface(context),
      child: body,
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
    final reducePreviewMotion = _usePreviewReducedMotion(context);
    // Keep the bubble, with the expanded card in it, and the reactions, with
    // any sheet they opened, when the footer's size animation comes or goes
    // with a motion setting.
    final bubbleKey = useMemoized(GlobalKey.new);
    final reactionsKey = useMemoized(GlobalKey.new);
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
      animateSize: entrance == null && !reducePreviewMotion,
      overlap: Grid.xs * space,
      footer: KeyedSubtree(
        key: reactionsKey,
        child: reactions.isEmpty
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
      ),
      child: KeyedSubtree(
        key: bubbleKey,
        child: wrapMessage?.call(bubble) ?? bubble,
      ),
    );
    if (own || trailing == null) return footer;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [footer, trailing!],
    );
  }
}

// Compare adjacent visible messages within one conversation. The first
// preview always owns its byline, even if earlier messages were hidden.
bool _continuesPreview(List<NostrEvent> events, int index) {
  if (index == 0 || index >= events.length) return false;
  final previous = events[index - 1], current = events[index];
  final gap = current.createdAt - previous.createdAt;
  if (previous.pubkey != current.pubkey || gap < 0 || gap > 300) return false;
  bool separate(NostrEvent event) =>
      event.kind != EventKind.streamMessage ||
      isBroadcastReply(event.tags) ||
      event.tags.any(
        (tag) =>
            tag.isNotEmpty &&
            const {
              'relayed_from',
              'buzz:workflow',
              'thread_title',
              'imeta',
            }.contains(tag.first),
      );
  if (separate(previous) || separate(current)) return false;
  return isSameDay(previous.createdAt, current.createdAt);
}

class _ChannelRecap extends StatelessWidget {
  const _ChannelRecap({
    this.sender,
    this.mentionAuthor,
    required this.messages,
    required this.expansion,
    required this.showSenderAvatars,
    required this.reactionBubble,
    this.exchange,
    required this.source,
    required this.item,
    required this.avatar,
    required this.footer,
    required this.openEarlier,
  });
  final Widget? sender, exchange;
  final String? mentionAuthor;
  final List<NostrEvent> messages;
  final Map<String, String> expansion;
  final bool showSenderAvatars;
  final _BubbleBuilder reactionBubble;
  final String? source;
  final CatchUpEntry item;
  final Widget Function(String author, {required double size}) avatar;
  final Widget? footer;
  final VoidCallback? openEarlier;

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

    final author = mentionAuthor;
    const cue = ' mentioned you in';
    final title = author == null
        ? source
        : source == null
        ? '$author mentioned you'
        : '$author$cue';
    final twoLineMention = author != null && source != null;
    final titleStyle = typography.copyWith(fontWeight: FontWeight.w500);
    // At larger text sizes the prefix alone can fill the available lines,
    // hiding the DM name or the fact that this was a mention.
    final titleSize = titleStyle.fontSize!;
    final enlarged =
        MediaQuery.textScalerOf(context).scale(titleSize) > titleSize;
    Widget heading(String text, int lines) => Text(
      text,
      style: titleStyle,
      maxLines: enlarged ? null : lines,
      overflow: enlarged ? TextOverflow.visible : TextOverflow.ellipsis,
    );
    final avatarSize = _cardMessageAvatarSize(context);

    final multipleAuthors = messages.map((e) => e.pubkey).toSet().length > 1;
    Widget bubble(
      NostrEvent event, {
      bool grouped = false,
      bool continues = false,
    }) => reactionBubble(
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
        child: _CardMessage(
          message.content,
          messageId: event.id,
          expansion: expansion,
          channelId: item.channel.id,
          tags: message.tags,
          // Home folds an edit in without an edited marker.
          marksUnnotified: !message.edited,
          ink: ink,
        ),
      ),
      avatarGutter: showSenderAvatars ? avatarSize + Grid.xxs : 0,
      wrapMessage: showSenderAvatars
          ? (content) => Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                if (continues)
                  SizedBox(width: avatarSize)
                else
                  ExcludeSemantics(
                    child: avatar(event.pubkey, size: avatarSize),
                  ),
                const SizedBox(width: Grid.xxs),
                Flexible(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (!grouped)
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
        if (sender != null || title != null) ...[
          Row(
            children: [
              ?sender,
              if (sender != null && title != null)
                SizedBox(
                  width: showSenderAvatars
                      ? Grid.xxs + messageBubbleHorizontalInset
                      : Grid.twelve,
                ),
              if (title != null)
                Flexible(
                  child: Semantics(
                    headingLevel: 3,
                    container: true,
                    child: sender == null
                        ? Text(title, style: titleStyle)
                        : item.section == 'DMs'
                        ? _DmHeading(
                            item: item,
                            style: titleStyle.copyWith(height: 1.2),
                            enlarged: enlarged,
                          )
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              if (twoLineMention && !enlarged)
                                Semantics(
                                  label: title,
                                  excludeSemantics: true,
                                  child: LayoutBuilder(
                                    builder: (context, constraints) => Row(
                                      children: [
                                        Flexible(child: heading(author, 1)),
                                        ConstrainedBox(
                                          constraints: BoxConstraints(
                                            maxWidth: constraints.maxWidth,
                                          ),
                                          child: heading(cue, 1),
                                        ),
                                      ],
                                    ),
                                  ),
                                )
                              else
                                heading(title, 2),
                              if (twoLineMention) heading(source!, 1),
                            ],
                          ),
                  ),
                ),
            ],
          ),
          SizedBox(height: (sender == null ? Grid.xs : Grid.twelve) + Grid.xxs),
        ],
        if (openEarlier != null)
          Padding(
            padding: EdgeInsets.only(
              left:
                  (showSenderAvatars ? avatarSize + Grid.xxs : 0) +
                  messageBubbleHorizontalInset,
            ),
            child: TextButton(
              onPressed: openEarlier,
              style: TextButton.styleFrom(
                minimumSize: const Size(44, 44),
                padding: EdgeInsets.zero,
                alignment: Alignment.centerLeft,
              ),
              child: const Text('See all messages'),
            ),
          ),
        if (exchange != null)
          exchange!
        else if (sender == null)
          _CardMessage(
            item.message,
            messageId: item.messageId,
            expansion: expansion,
            channelId: item.channel.id,
            tags: item.tags,
            ink: ink,
          )
        else if (item.channelMessages.isNotEmpty)
          for (final (index, event) in messages.indexed) ...[
            if (index > 0)
              SizedBox(
                height: _continuesPreview(messages, index)
                    ? Grid.quarter / 2
                    : Grid.twelve,
              ),
            if (multipleAuthors &&
                !showSenderAvatars &&
                !_continuesPreview(messages, index))
              _CardByline(author: event.pubkey, at: event.createdAt),
            bubble(
              event,
              grouped: _continuesPreview(messages, index),
              continues: _continuesPreview(messages, index + 1),
            ),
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
