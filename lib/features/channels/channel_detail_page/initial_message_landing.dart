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
/// the message above the composer; the oldest message, with no older row,
/// asks for a spot far past the oldest end, where the list stops with it at
/// the top. When every message already fits on screen, nothing moves. Pages and
/// live posts move the target's [index], so it is re-placed until [anchor] is
/// released. [onPlaced] runs with each placement.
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
  required bool headerYielded,
}) {
  // A landscape keyboard can hide the header, leaving only the status bar.
  final statusBar = MediaQuery.viewPaddingOf(context).top;
  double top() => headerYielded ? statusBar : headerHeight();
  final landed = useState<Object?>(null);
  final clamps = useRef(false);
  final physics = useMemoized(() => _LandingPhysics(clamps));
  // The oldest row's top is below the header, so nothing is out of view.
  bool fitsOnScreen(double height) {
    final laidOut = positions.itemPositions.value;
    final oldest = laidOut.where((p) => p.index == itemCount - 1).firstOrNull;
    return laidOut.any((p) => p.index == 0) &&
        oldest != null &&
        oldest.itemTrailingEdge * height <= height - headerHeight() + 0.5;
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
        if (height > 0 && !fitsOnScreen(height)) {
          clamps.value = true;
          WidgetsBinding.instance.addPostFrameCallback(
            (_) => clamps.value = false,
          );
          if (index + 1 < itemCount) {
            controller.jumpTo(
              index: index + 1,
              alignment: (height - top() - _landingTopMargin) / height,
            );
          } else {
            // Far past the oldest end, so the list stops with it at the top
            // however tall it is.
            controller.jumpTo(index: index, alignment: -100);
          }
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
  const _LandingPhysics(this.clamps, {super.parent});

  final ObjectRef<bool> clamps;

  @override
  _LandingPhysics applyTo(ScrollPhysics? ancestor) =>
      _LandingPhysics(clamps, parent: buildParent(ancestor));

  @override
  double adjustPositionForNewDimensions({
    required ScrollMetrics oldPosition,
    required ScrollMetrics newPosition,
    required bool isScrolling,
    required double velocity,
  }) {
    // The list's jump can start a spring from the old layout's range, so
    // clamp even while it runs.
    if (clamps.value) {
      return newPosition.pixels.clamp(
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
