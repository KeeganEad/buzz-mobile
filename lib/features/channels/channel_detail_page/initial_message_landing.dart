part of '../channel_detail_page.dart';

/// Space kept between the header and a landed-on message's top.
const _landingTopMargin = Grid.xs;

/// Whether the page has jumped to its initial message, the index it last
/// placed it at (releasing also ends a pending jump), and a count that
/// supersedes pending placements. A new [messageTarget] resets all three.
({ObjectRef<bool> didJump, ObjectRef<int?> anchor, ObjectRef<int> placement})
_useInitialMessageRefs(Object? messageTarget) {
  final didJump = useRef(false);
  final anchor = useRef<int?>(null);
  final placement = useRef(0);
  useEffect(() {
    didJump.value = false;
    anchor.value = null;
    placement.value++;
    return null;
  }, [messageTarget]);
  return (didJump: didJump, anchor: anchor, placement: placement);
}

/// Lands the page on its initial message, with its top just under the
/// header, in one jump. Returns the message to highlight for a moment once it
/// is there.
///
/// The jump puts the next older row's bottom edge under the header, so it
/// needs no measuring. Near the newest end the list stops at its end, leaving
/// the message above the composer. Older than the oldest of the [itemCount]
/// messages, a linked page always keeps the list's end slot (empty when no
/// older history is loading or offered), so the row the list holds on to
/// never goes away. When every message already fits between the header and
/// the composer, nothing moves. Pages and live posts move the target's
/// [index], so it is re-placed until [anchor] is released. [onPlaced] runs
/// with each placement.
_Landing _useInitialMessageLanding(
  BuildContext context, {
  required Object? target,
  required String? messageId,
  required int? index,
  required int itemCount,
  required bool opensThread,
  required ItemScrollController controller,
  required ItemPositionsListener positions,
  required ObjectRef<bool> didJump,
  required ObjectRef<int?> anchor,
  required ObjectRef<int> placement,
  required VoidCallback onPlaced,
  required double Function() viewportHeight,
  required double Function() headerHeight,
  required double Function() bottomInset,
  required bool headerYielded,
}) {
  // A landscape keyboard can hide the header, leaving only the status bar.
  final statusBar = MediaQuery.viewPaddingOf(context).top;
  double top() => headerYielded ? statusBar : headerHeight();
  final landed = useState<Object?>(null);
  final clamps = useRef(false);
  final topFraction = useRef<double?>(null);
  final resizeOffset = useRef<double? Function(double)>((_) => null)
    ..value = (height) {
      final fraction = topFraction.value;
      if (anchor.value == null || fraction == null) return null;
      // The reversed list holds the older row at its original fraction of
      // the viewport. Positive scroll pixels move the target down.
      return top() + _landingTopMargin - fraction * height;
    };
  final physics = useMemoized(() => _LandingPhysics(clamps, resizeOffset));
  // The oldest row's top is below the header, so nothing is out of view.
  bool fitsOnScreen(double height) {
    final laidOut = positions.itemPositions.value;
    final oldest = laidOut.where((p) => p.index == itemCount - 1).firstOrNull;
    final newest = laidOut.where((p) => p.index == 0).firstOrNull;
    return newest != null &&
        oldest != null &&
        (oldest.itemTrailingEdge - newest.itemLeadingEdge) * height <=
            height - top() - bottomInset() + 0.5;
  }

  useEffect(() {
    final placed = anchor.value;
    if (opensThread ||
        index == null ||
        (didJump.value && (placed == null || placed == index))) {
      return null;
    }
    final generation = ++placement.value;
    // The list publishes this frame's positions in a post-frame callback
    // added after this one, so read them once those callbacks are done.
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => scheduleMicrotask(() {
        if (generation != placement.value ||
            !context.mounted ||
            !controller.isAttached ||
            (didJump.value && anchor.value == null)) {
          return;
        }
        didJump.value = true;
        anchor.value = index;
        final height = viewportHeight();
        topFraction.value = null;
        if (height > 0 && !fitsOnScreen(height)) {
          clamps.value = true;
          WidgetsBinding.instance.addPostFrameCallback(
            (_) => clamps.value = false,
          );
          final fraction = (top() + _landingTopMargin) / height;
          topFraction.value = fraction;
          controller.jumpTo(index: index + 1, alignment: 1 - fraction);
        }
        onPlaced();
        landed.value = target;
      }),
    );
    return null;
  }, [target, index]);
  final highlight = useLandingHighlight(
    context,
    messageId,
    ready: landed.value == target,
  );
  return (
    highlightedMessageId: highlight.messageId,
    tint: highlight.tint,
    physics: physics,
  );
}

/// The message to tint, its tint, and the timeline's scroll physics.
typedef _Landing = ({
  String? highlightedMessageId,
  Animation<Decoration> tint,
  ScrollPhysics physics,
});

/// Stops the landing's jump at the list's ends in the jump's own layout, so
/// a message near either end never springs back into place. [clamps] is set
/// for that one frame.
class _LandingPhysics extends ScrollPhysics {
  const _LandingPhysics(this.clamps, this.resizeOffset, {super.parent});

  final ObjectRef<bool> clamps;
  final ObjectRef<double? Function(double)> resizeOffset;

  @override
  _LandingPhysics applyTo(ScrollPhysics? ancestor) =>
      _LandingPhysics(clamps, resizeOffset, parent: buildParent(ancestor));

  @override
  double adjustPositionForNewDimensions({
    required ScrollMetrics oldPosition,
    required ScrollMetrics newPosition,
    required bool isScrolling,
    required double velocity,
  }) {
    // The list's jump can start a spring from the old layout's range, so
    // clamp even while it runs.
    final offset = clamps.value
        ? newPosition.pixels
        : oldPosition.viewportDimension != newPosition.viewportDimension
        ? resizeOffset.value(newPosition.viewportDimension)
        : null;
    if (offset != null) {
      return offset.clamp(
        newPosition.minScrollExtent,
        newPosition.maxScrollExtent,
      );
    }
    return super.adjustPositionForNewDimensions(
      oldPosition: oldPosition,
      newPosition: newPosition,
      isScrolling: isScrolling,
      velocity: velocity,
    );
  }
}
