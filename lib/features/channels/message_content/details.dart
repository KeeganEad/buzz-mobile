part of '../message_content.dart';

bool isDetailsMessage(List<List<String>> tags) => tags.any(
  (tag) => tag.length >= 2 && tag.first == 'audience' && tag[1] == 'details',
);

const _briefLines = 4;
final _detailsSpring = SpringDescription.withDampingRatio(
  mass: 1,
  stiffness: 380,
  ratio: .8,
);
final _longBlankRun = RegExp(r'\n(?:[ \t\r]*\n){16}');
final _leadingHeading = RegExp(r'^#{1,6}[ \t]+[^\n]+\n\s*');

/// Only a deliberate expansion should move the viewport with the row.
class DetailsExpansion extends Notification {
  VoidCallback? onSettled;
  double _growth = 0;
  bool _active = true;
  double consumeGrowth() {
    final delta = _growth;
    _growth = 0;
    return _active ? delta : 0;
  }
}

class _DetailsBody extends HookWidget {
  const _DetailsBody({
    super.key,
    required this.id,
    required this.ink,
    required this.content,
    required this.initiallyOpen,
    required this.style,
    required this.builder,
  });

  final String id;
  final Color ink;
  final String content;
  final bool initiallyOpen;
  final TextStyle style;
  final Widget Function(String, {required bool last}) builder;

  @override
  Widget build(BuildContext context) {
    final storage = PageStorage.maybeOf(context);
    final key = ('message-details', id);
    final choice = useState<bool?>(
      storage?.readState(context, identifier: key) as bool?,
    );
    final opened = useRef(initiallyOpen);
    opened.value |= initiallyOpen;
    final expanded = choice.value ?? opened.value;
    final clippedBrief = useState<_Brief?>(null);
    // Use Markdown's block boundaries so blank lines inside code, lists and
    // math stay in the same block. A heading sits above the four-line limit.
    final parts = useMemoized(() {
      final source = content.trim();
      // Reference links and footnotes have document scope. Keep their
      // definitions and uses in the same Markdown parser.
      // The stream splitter looks ahead from each blank line. Bound that
      // work without rewriting whitespace inside code or list items.
      if (_longBlankRun.hasMatch(source) ||
          !MarkdownDefinitions.collect(source).isEmpty) {
        return (
          heading: null as String?,
          opening: source,
          peek: null as String?,
          tail: '',
        );
      }
      final heading = _leadingHeading.firstMatch(source);
      final blocks = splitStreamSegments(source.substring(heading?.end ?? 0));
      // Leave a trailing gallery intact and defer loading it until opened.
      final next = blocks.elementAtOrNull(1);
      final peek = next != null && !next.trimLeft().startsWith('![')
          ? next
          : null;
      return (
        heading: heading?.group(0)?.trimRight(),
        opening: blocks.firstOrNull ?? '',
        peek: peek,
        tail: blocks.skip(peek == null ? 1 : 2).join('\n\n'),
      );
    }, [content]);
    final more = parts.peek != null || parts.tail.isNotEmpty;
    final painter = TextPainter(
      text: TextSpan(text: 'M', style: style),
      textScaler: MediaQuery.textScalerOf(context),
      textDirection: Directionality.of(context),
    );
    final line = painter.preferredLineHeight;
    final gap = blockGap(context, GptMarkdownConfig(style: style));
    painter.dispose();
    void report(_Brief? value) {
      if (context.mounted && clippedBrief.value != value) {
        clippedBrief.value = value;
      }
    }

    final reduced = reduceMotionOf(context);
    // An unbounded controller lets both ends of the spring settle naturally.
    final vsync = useSingleTickerProvider();
    final spring = useMemoized(
      () => AnimationController.unbounded(vsync: vsync),
    );
    useEffect(() => spring.dispose, [spring]);
    // Start at the saved position, including when the sender profile resolves
    // after the first frame. Only a tap should start motion.
    useEffect(() {
      if (reduced || !spring.isAnimating) spring.value = expanded ? 1 : 0;
      return null;
    }, [expanded, reduced]);

    final anchor = useRef<DetailsExpansion?>(null);
    void toggle() {
      final next = !expanded;
      anchor.value?._active = false;
      final expansion = anchor.value = next ? DetailsExpansion() : null;
      expansion?.dispatch(context);
      void release() {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (expansion == null) return;
          expansion._active = false;
          expansion.onSettled?.call();
          expansion.onSettled = null;
        });
      }

      if (reduced) {
        release();
      } else {
        spring
            .animateWith(
              SpringSimulation(
                _detailsSpring,
                spring.value,
                next ? 1 : 0,
                spring.velocity,
                snapToEnd: true,
              ),
            )
            .whenCompleteOrCancel(release);
      }
      choice.value = next;
      storage?.writeState(context, next, identifier: key);
    }

    // Keep the opening and the next real Markdown block mounted at the same
    // width. Only the mask moves. Later blocks can stay lazy while folded.
    final heading = parts.heading == null
        ? null
        : builder(parts.heading!, last: false);
    final brief = expanded ? null : clippedBrief.value;
    final opening = Stack(
      alignment: Alignment.topLeft,
      children: [
        ExcludeFocus(
          excluding: brief != null,
          child: ExcludeSemantics(
            excluding: brief != null,
            child: builder(parts.opening, last: !more),
          ),
        ),
        if (brief != null) ...[
          Positioned.fill(child: Semantics(container: true, label: brief.text)),
          for (final action in brief.actions)
            Positioned.fromRect(
              rect: action.rect,
              child: _BriefActionTarget(action),
            ),
        ],
      ],
    );
    final peek = parts.peek == null
        ? null
        : builder(parts.peek!, last: parts.tail.isEmpty);
    final tail = parts.tail.isEmpty ? null : builder(parts.tail, last: true);
    // Keep the same Markdown render objects when adding/removing the fade.
    final bodyKey = useMemoized(GlobalKey.new);
    return AnimatedBuilder(
      animation: spring,
      builder: (context, _) {
        final progress = spring.value;
        final edgeOpacity = progress.clamp(0.0, 1.0);
        final body = KeyedSubtree(
          key: bodyKey,
          child: ClipRect(
            key: const ValueKey('message-text-bubble-0'),
            child: _DetailsHeight(
              expansion: anchor.value,
              progress: progress,
              line: line,
              gap: gap,
              report: report,
              source: parts.opening,
              previewLine: peek != null,
              children: [
                opening,
                if (peek != null)
                  ExcludeFocus(
                    excluding: !expanded,
                    child: ExcludeSemantics(
                      excluding: !expanded,
                      child: IgnorePointer(ignoring: !expanded, child: peek),
                    ),
                  ),
                if (tail != null && (expanded || spring.isAnimating))
                  ExcludeFocus(
                    excluding: !expanded,
                    child: ExcludeSemantics(excluding: !expanded, child: tail),
                  ),
              ],
            ),
          ),
        );
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (heading != null)
              Padding(
                padding: EdgeInsets.only(bottom: gap),
                child: heading,
              ),
            KeyedSubtree(
              key: const ValueKey('details-fade'),
              child: peek != null && (!expanded || spring.isAnimating)
                  ? ShaderMask(
                      blendMode: BlendMode.dstIn,
                      shaderCallback: (rect) => LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        stops: [1 - line / math.max(line, rect.height), 1],
                        colors: [
                          Colors.black,
                          Colors.black.withValues(alpha: edgeOpacity),
                        ],
                      ).createShader(rect),
                      child: body,
                    )
                  : body,
            ),
            if (more || clippedBrief.value != null)
              MergeSemantics(
                child: Semantics(
                  expanded: expanded,
                  child: SizedBox(
                    width: double.infinity,
                    child: TextButton(
                      style: TextButton.styleFrom(
                        foregroundColor: ink,
                        alignment: Alignment.bottomCenter,
                        padding: const EdgeInsets.only(
                          bottom: Grid.xs - messageBubbleVerticalInset,
                        ),
                      ),
                      onPressed: toggle,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Text(expanded ? 'Show less' : 'Show more'),
                          ),
                          const SizedBox(width: Grid.half),
                          Transform.rotate(
                            key: const ValueKey('details-expand-arrow'),
                            angle: math.pi * spring.value,
                            child: const Icon(
                              BuzzIcons.chevronDown,
                              size: Grid.xs,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

// The blocks always lay out at full size. The parent ClipRect sees only
// the spring's visible height, including overshoot in either direction.
class _DetailsHeight extends MultiChildRenderObjectWidget {
  const _DetailsHeight({
    required this.expansion,
    required this.progress,
    required this.line,
    required this.gap,
    required this.report,
    required this.source,
    required this.previewLine,
    required super.children,
  });
  final DetailsExpansion? expansion;
  final double progress;
  final double line;
  final double gap;
  final ValueChanged<_Brief?> report;
  final String source;
  final bool previewLine;

  @override
  _RenderDetailsHeight createRenderObject(BuildContext context) =>
      _RenderDetailsHeight(this, Directionality.of(context));

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderDetailsHeight renderObject,
  ) {
    renderObject
      ..textDirection = Directionality.of(context)
      ..configuration = this;
  }
}

class _RenderDetailsHeight extends RenderFlex {
  _RenderDetailsHeight(this._configuration, TextDirection direction)
    : super(
        direction: Axis.vertical,
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        textDirection: direction,
        spacing: _configuration.gap,
      );

  _DetailsHeight _configuration;
  set configuration(_DetailsHeight value) {
    spacing = value.gap;
    if (value.source != _configuration.source ||
        value.previewLine != _configuration.previewLine ||
        value.progress != _configuration.progress ||
        value.line != _configuration.line) {
      markNeedsLayout();
    }
    _configuration = value;
  }

  RenderBox? _lastOpening;
  Size? _lastSize;
  double? _lastLine;
  String? _lastSource;

  // A clipped paragraph normally contributes its entire semantics label.
  // Read the actual line boundaries, including wrapping at the current scale.
  _Brief _visibleBrief(double limit) {
    final labels = <String>[];
    final actions = <_BriefAction>[];
    final clip = Offset.zero & Size(size.width, limit);

    void visit(RenderObject node, [VoidCallback? tap]) {
      if (node is RenderBox && !node.hasSize) return;
      if (node is RenderExcludeSemantics && node.excluding) {
        return;
      }
      if (node is RenderSemanticsAnnotations && node.properties.label != null) {
        final rect =
            (node.localToGlobal(Offset.zero, ancestor: this) & node.size)
                .intersect(clip);
        if (rect.isEmpty) return;
        final label = node.properties.label!;
        final activate = node.properties.onTap ?? tap;
        if (activate == null) {
          labels.add(label);
        } else {
          actions.add((rect: rect, label: label, tap: activate, link: true));
        }
        return;
      }
      if (node is RenderMetaData && node.metaData is _CodeCopy) {
        final rect =
            (node.localToGlobal(Offset.zero, ancestor: this) & node.size)
                .intersect(clip);
        if (!rect.isEmpty) {
          actions.add((
            rect: rect,
            label: 'Copy code',
            tap: (node.metaData as _CodeCopy).copy,
            link: false,
          ));
        }
        return;
      }
      if (node is RenderSemanticsGestureHandler) tap = node.onTap ?? tap;
      if (node is! RenderParagraph) {
        node.visitChildren((child) => visit(child, tap));
        return;
      }
      final origin = node.localToGlobal(Offset.zero, ancestor: this);
      if (origin.dy >= limit) return;
      final text = node.text.toPlainText(includeSemanticsLabels: false);
      final y = limit - origin.dy - 1;
      final end = node.size.height <= y + 2
          ? text.length
          : math
                .max(
                  node.getPositionForOffset(Offset(0, y)).offset,
                  node.getPositionForOffset(Offset(node.size.width, y)).offset,
                )
                .clamp(0, text.length);
      final widgets = <RenderObject>[];
      node.visitChildren(widgets.add);
      var widgetIndex = 0;
      var offset = 0;
      node.text.visitChildren((span) {
        if (offset >= end) return false;
        if (span is PlaceholderSpan) {
          if (widgetIndex < widgets.length) visit(widgets[widgetIndex++], tap);
          offset++;
          return true;
        }
        if (span is! TextSpan || span.text == null) return true;
        final start = offset;
        offset = math.min(end, start + span.text!.length);
        final label = text.substring(start, offset);
        final recognizer = span.recognizer;
        final activate = recognizer is TapGestureRecognizer
            ? recognizer.onTap
            : tap;
        if (activate == null) {
          labels.add(label);
        } else {
          final boxes = node.getBoxesForSelection(
            TextSelection(baseOffset: start, extentOffset: offset),
          );
          if (boxes.isNotEmpty) {
            final rect = boxes
                .map((box) => box.toRect())
                .reduce((a, b) => a.expandToInclude(b))
                .shift(origin)
                .intersect(clip);
            if (!rect.isEmpty) {
              actions.add((
                rect: rect,
                label: label,
                tap: activate,
                link: true,
              ));
            }
          }
        }
        return true;
      });
    }

    // Inspect the original Markdown only, never the accessible targets
    // layered above it. Ignore the outer exclusion used while folded.
    final original =
        (firstChild! as RenderStack).firstChild! as RenderExcludeSemantics;
    visit(original.child!);
    return (text: labels.join('\n').trim(), actions: actions);
  }

  @override
  void performLayout() {
    final oldHeight = hasSize ? size.height : null;
    super.performLayout();
    final line = _configuration.line;
    final limit = line * _briefLines;
    final first = firstChild!.size.height;
    final exceeds = first > limit + 1;
    if (_lastOpening != firstChild ||
        _lastSize != firstChild!.size ||
        _lastLine != line ||
        _lastSource != _configuration.source) {
      _lastOpening = firstChild;
      _lastSize = firstChild!.size;
      _lastLine = line;
      _lastSource = _configuration.source;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (attached && firstChild != null) {
          _configuration.report(exceeds ? _visibleBrief(limit) : null);
        }
      });
    }
    if (childCount == 1 && !exceeds) return;
    // Never skip the middle of a long opening paragraph to show the next
    // block. Fade the line that physically follows the fourth instead.
    final brief = exceeds ? limit : first;
    final closed = _configuration.previewLine
        ? math.min(size.height, brief + (exceeds ? 0 : spacing) + line)
        : brief;
    final visible = closed + (size.height - closed) * _configuration.progress;
    size = constraints.constrain(Size(size.width, math.max(0, visible)));
    final expansion = _configuration.expansion;
    if (oldHeight != null && expansion != null && expansion._active) {
      expansion._growth += size.height - oldHeight;
    }
  }
}

typedef _Brief = ({String text, List<_BriefAction> actions});
typedef _BriefAction = ({String label, Rect rect, VoidCallback tap, bool link});

class _CodeCopy {
  const _CodeCopy(this.copy);
  final VoidCallback copy;
}

// Only keyboard and assistive input use this target. Pointer gestures keep
// going to the original Markdown underneath, including long presses.
class _BriefActionTarget extends HookWidget {
  const _BriefActionTarget(this.action);
  final _BriefAction action;
  @override
  Widget build(BuildContext context) {
    final highlight = useState(false);
    return Semantics(
      container: true,
      label: action.label,
      link: action.link,
      button: !action.link,
      onTap: action.tap,
      child: FocusableActionDetector(
        onShowFocusHighlight: (value) => highlight.value = value,
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              action.tap();
              return null;
            },
          ),
        },
        child: IgnorePointer(
          child: DecoratedBox(
            decoration: BoxDecoration(
              border: highlight.value
                  ? Border.all(color: context.colors.primary)
                  : null,
            ),
          ),
        ),
      ),
    );
  }
}
