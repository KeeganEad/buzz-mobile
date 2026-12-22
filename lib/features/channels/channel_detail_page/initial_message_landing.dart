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
/// the message above the composer. The list keeps a slot before the oldest
/// message even when no loader is showing, so the anchor cannot disappear.
/// Pages and live posts move the target's
/// [index], so it is re-placed until [anchor] is released. [onPlaced] runs
/// with each placement.
_Landing _useInitialMessageLanding(
  BuildContext context, {
  required Object? target,
  required String? messageId,
  required int? index,
  required bool opensThread,
  required ItemScrollController controller,
  required ObjectRef<bool> didJump,
  required ObjectRef<int?> anchor,
  required ObjectRef<int> placement,
  required VoidCallback onPlaced,
  required double Function() headerHeight,
  required bool headerYielded,
}) {
  // A landscape keyboard can hide the header, leaving only the status bar.
  final statusBar = MediaQuery.viewPaddingOf(context).top;
  double top() => headerYielded ? statusBar : headerHeight();
  double landingOffset() => top() + _landingTopMargin;
  final landed = useState<Object?>(null);
  final offset = useRef<double? Function()>(() => null)
    ..value = () => anchor.value == null ? null : landingOffset();
  final physics = useMemoized(() => _LandingPhysics(offset));
  useEffect(() {
    final placed = anchor.value;
    if (opensThread ||
        index == null ||
        (didJump.value && (placed == null || placed == index))) {
      return null;
    }
    final generation = ++placement.value;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (generation != placement.value ||
          !context.mounted ||
          !controller.isAttached ||
          (didJump.value && anchor.value == null)) {
        return;
      }
      didJump.value = true;
      // In the reversed list, alignment 1 puts the older row's bottom at
      // the viewport top. Scroll pixels then measure the target's top directly.
      // The jump synchronously sends scroll updates. Arm the resize
      // correction only after those updates have been delivered.
      controller.jumpTo(
        index: index + 1,
        alignment: 1,
        pixelOffset: landingOffset(),
      );
      anchor.value = index;
      onPlaced();
      landed.value = target;
    });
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

/// Keep the target below the header from the first layout until a scroll.
/// Clamping against the current extents also follows a growing composer.
class _LandingPhysics extends ScrollPhysics {
  const _LandingPhysics(this.offset, {super.parent});

  final ObjectRef<double? Function()> offset;

  @override
  _LandingPhysics applyTo(ScrollPhysics? ancestor) =>
      _LandingPhysics(offset, parent: buildParent(ancestor));

  @override
  double adjustPositionForNewDimensions({
    required ScrollMetrics oldPosition,
    required ScrollMetrics newPosition,
    required bool isScrolling,
    required double velocity,
  }) {
    final pixels = offset.value();
    if (pixels != null) {
      return pixels.clamp(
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
